//! External MCP client session registry (Mcp-Session-Id isolation and ownership tracking).
const std = @import("std");
const identity = @import("../host/identity.zig");
const batch_output = @import("../ai/batch_output.zig");
const UnfairMutex = @import("../host/unfair_mutex.zig").UnfairMutex;

pub const Session = struct {
    id: [32]u8,
    conversation_id: identity.ConversationId,
    task_id: identity.TaskId,
    client_name: [64]u8 = @splat(0),
    client_name_len: usize = 0,
    client_version: [32]u8 = @splat(0),
    client_version_len: usize = 0,
    created_at_ms: i64,
    last_active_ms: i64,
    owned_sessions: std.ArrayList(identity.SessionHandle) = .empty,
    batch_store: batch_output.Store,
    allocator: std.mem.Allocator,

    pub fn clientName(self: *const Session) []const u8 {
        return self.client_name[0..self.client_name_len];
    }

    pub fn clientVersion(self: *const Session) []const u8 {
        return self.client_version[0..self.client_version_len];
    }

    pub fn ownsHandle(self: *const Session, handle: identity.SessionHandle) bool {
        for (self.owned_sessions.items) |item| {
            if (item.eql(handle)) return true;
        }
        return false;
    }

    pub fn addOwnedHandle(self: *Session, handle: identity.SessionHandle) !void {
        if (self.ownsHandle(handle)) return;
        try self.owned_sessions.append(self.allocator, handle);
    }

    pub fn removeOwnedHandle(self: *Session, handle: identity.SessionHandle) void {
        var i: usize = 0;
        while (i < self.owned_sessions.items.len) {
            if (self.owned_sessions.items[i].eql(handle)) {
                _ = self.owned_sessions.swapRemove(i);
            } else {
                i += 1;
            }
        }
    }

    pub fn deinit(self: *Session) void {
        self.owned_sessions.deinit(self.allocator);
        self.batch_store.deinit();
        self.allocator.destroy(self);
    }
};

fn copyTrunc(dst: []u8, src: []const u8) usize {
    var len = @min(dst.len, src.len);
    while (len > 0 and len < src.len and (src[len] & 0xc0) == 0x80) len -= 1;
    @memcpy(dst[0..len], src[0..len]);
    return len;
}

pub const Registry = struct {
    allocator: std.mem.Allocator,
    mutex: UnfairMutex = .{},
    sessions: std.ArrayList(*Session) = .empty,
    max_sessions: std.atomic.Value(u32) = .init(8),
    paused: std.atomic.Value(bool) = .init(false),
    generation: std.atomic.Value(u64) = .init(1),
    active_calls: std.atomic.Value(u32) = .init(0),

    pub fn init(allocator: std.mem.Allocator) Registry {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Registry) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.sessions.items) |s| s.deinit();
        self.sessions.deinit(self.allocator);
    }

    pub fn create(self: *Registry, client_name: []const u8, client_version: []const u8, now_ms: i64) !*Session {
        self.mutex.lock();
        defer self.mutex.unlock();
        const limit = self.max_sessions.load(.acquire);
        if (self.sessions.items.len >= limit) return error.SessionLimitReached;

        var raw: [16]u8 = undefined;
        std.c.arc4random_buf(&raw, raw.len);
        const hex = std.fmt.bytesToHex(raw, .lower);

        const s = try self.allocator.create(Session);
        errdefer self.allocator.destroy(s);
        s.* = .{
            .id = hex,
            .conversation_id = identity.ConversationId.generate(),
            .task_id = identity.TaskId.generate(),
            .created_at_ms = now_ms,
            .last_active_ms = now_ms,
            .batch_store = batch_output.Store.init(self.allocator),
            .allocator = self.allocator,
        };
        s.client_name_len = copyTrunc(&s.client_name, if (client_name.len == 0) "unknown-client" else client_name);
        s.client_version_len = copyTrunc(&s.client_version, client_version);
        try self.sessions.append(self.allocator, s);
        return s;
    }

    pub fn find(self: *Registry, id: []const u8, now_ms: i64) ?*Session {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.sessions.items) |s| {
            if (std.mem.eql(u8, &s.id, id)) {
                s.last_active_ms = now_ms;
                return s;
            }
        }
        return null;
    }

    pub fn ownsHandleAnywhere(self: *Registry, handle: identity.SessionHandle) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.sessions.items) |s| {
            if (s.ownsHandle(handle)) return true;
        }
        return false;
    }

    pub fn isOwnedBySession(self: *Registry, id: []const u8, handle: identity.SessionHandle) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.sessions.items) |s| {
            if (std.mem.eql(u8, &s.id, id)) return s.ownsHandle(handle);
        }
        return false;
    }

    pub fn recordOwnedHandle(self: *Registry, id: []const u8, handle: identity.SessionHandle) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.sessions.items) |s| {
            if (std.mem.eql(u8, &s.id, id)) {
                s.addOwnedHandle(handle) catch {};
                return;
            }
        }
    }

    pub fn removeOwnedHandle(self: *Registry, handle: identity.SessionHandle) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.sessions.items) |s| s.removeOwnedHandle(handle);
    }

    /// Removes session and returns its owned session handles for caller-managed reclaim.
    pub fn remove(self: *Registry, id: []const u8, allocator: std.mem.Allocator) ?[]identity.SessionHandle {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.sessions.items, 0..) |s, idx| {
            if (std.mem.eql(u8, &s.id, id)) {
                const owned = allocator.dupe(identity.SessionHandle, s.owned_sessions.items) catch allocator.alloc(identity.SessionHandle, 0) catch null;
                _ = self.sessions.orderedRemove(idx);
                s.deinit();
                return owned;
            }
        }
        return null;
    }

    /// Disconnects all sessions and bumps generation to interrupt active SSE streams & waits.
    pub fn disconnectAll(self: *Registry, allocator: std.mem.Allocator) ![]identity.SessionHandle {
        _ = self.generation.fetchAdd(1, .acq_rel);
        self.mutex.lock();
        defer self.mutex.unlock();
        var handles: std.ArrayList(identity.SessionHandle) = .empty;
        errdefer handles.deinit(allocator);
        for (self.sessions.items) |s| {
            try handles.appendSlice(allocator, s.owned_sessions.items);
            s.deinit();
        }
        self.sessions.clearRetainingCapacity();
        return handles.toOwnedSlice(allocator);
    }

    pub fn count(self: *Registry) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.sessions.items.len;
    }

    pub fn collectIdleSessions(self: *Registry, allocator: std.mem.Allocator, now_ms: i64, idle_minutes: u32) ![][32]u8 {
        const threshold_ms: i64 = @as(i64, idle_minutes) * 60 * 1000;
        self.mutex.lock();
        defer self.mutex.unlock();
        var out: std.ArrayList([32]u8) = .empty;
        errdefer out.deinit(allocator);
        for (self.sessions.items) |s| {
            if (now_ms - s.last_active_ms >= threshold_ms) {
                try out.append(allocator, s.id);
            }
        }
        return out.toOwnedSlice(allocator);
    }
};
