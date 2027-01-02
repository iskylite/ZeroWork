//! Thread-safe approval queue bridging external MCP worker requests to the desktop UI.
const std = @import("std");
const UnfairMutex = @import("../host/unfair_mutex.zig").UnfairMutex;
const SignalEvent = @import("../host/signal_event.zig").SignalEvent;

pub const Decision = enum {
    pending,
    approved,
    rejected,
    timeout,
    cancelled,
};

pub const PendingView = struct {
    id: u64 = 0,
    pending_count: usize = 0,
    client_name: [64]u8 = @splat(0),
    client_name_len: usize = 0,
    tool_name: [64]u8 = @splat(0),
    tool_name_len: usize = 0,
    target: [128]u8 = @splat(0),
    target_len: usize = 0,
    summary: [512]u8 = @splat(0),
    summary_len: usize = 0,
    remaining_sec: u32 = 0,

    pub fn clientName(self: *const PendingView) []const u8 {
        return self.client_name[0..self.client_name_len];
    }
    pub fn toolName(self: *const PendingView) []const u8 {
        return self.tool_name[0..self.tool_name_len];
    }
    pub fn targetSlice(self: *const PendingView) []const u8 {
        return self.target[0..self.target_len];
    }
    pub fn summarySlice(self: *const PendingView) []const u8 {
        return self.summary[0..self.summary_len];
    }
};

const Waiter = struct {
    id: u64,
    client_name: [64]u8 = @splat(0),
    client_name_len: usize = 0,
    tool_name: [64]u8 = @splat(0),
    tool_name_len: usize = 0,
    target: [128]u8 = @splat(0),
    target_len: usize = 0,
    summary: [512]u8 = @splat(0),
    summary_len: usize = 0,
    deadline_ms: i64,
    decision: Decision = .pending,
    event: SignalEvent = .{},
};

fn copyTrunc(dst: []u8, src: []const u8) usize {
    var len = @min(dst.len, src.len);
    while (len > 0 and len < src.len and (src[len] & 0xc0) == 0x80) len -= 1;
    @memcpy(dst[0..len], src[0..len]);
    return len;
}

fn nowMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * std.time.ms_per_s + @divFloor(@as(i64, ts.nsec), std.time.ns_per_ms);
}

pub const Queue = struct {
    allocator: std.mem.Allocator,
    mutex: UnfairMutex = .{},
    next_id: u64 = 1,
    items: std.ArrayList(*Waiter) = .empty,
    on_changed: ?*const fn () void = null,

    pub fn init(allocator: std.mem.Allocator) Queue {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Queue) void {
        self.cancelAll();
        self.mutex.lock();
        defer self.mutex.unlock();
        self.items.deinit(self.allocator);
    }

    pub fn request(
        self: *Queue,
        client_name: []const u8,
        tool_name: []const u8,
        target: []const u8,
        summary: []const u8,
        timeout_sec: u32,
        generation: *std.atomic.Value(u64),
        expected_gen: u64,
    ) Decision {
        const waiter = self.allocator.create(Waiter) catch return .cancelled;
        waiter.* = .{
            .id = 0,
            .deadline_ms = nowMs() + @as(i64, timeout_sec) * 1000,
        };
        waiter.client_name_len = copyTrunc(&waiter.client_name, client_name);
        waiter.tool_name_len = copyTrunc(&waiter.tool_name, tool_name);
        waiter.target_len = copyTrunc(&waiter.target, target);
        waiter.summary_len = copyTrunc(&waiter.summary, summary);

        {
            self.mutex.lock();
            waiter.id = self.next_id;
            self.next_id += 1;
            self.items.append(self.allocator, waiter) catch {
                self.mutex.unlock();
                waiter.event.deinit();
                self.allocator.destroy(waiter);
                return .cancelled;
            };
            self.mutex.unlock();
        }
        if (self.on_changed) |wake| wake();

        defer {
            self.mutex.lock();
            for (self.items.items, 0..) |item, idx| {
                if (item == waiter) {
                    _ = self.items.orderedRemove(idx);
                    break;
                }
            }
            self.mutex.unlock();
            waiter.event.deinit();
            self.allocator.destroy(waiter);
            if (self.on_changed) |wake| wake();
        }

        while (true) {
            if (generation.load(.acquire) != expected_gen) return .cancelled;
            self.mutex.lock();
            const cur = waiter.decision;
            self.mutex.unlock();
            if (cur != .pending) return cur;

            const remaining = waiter.deadline_ms - nowMs();
            if (remaining <= 0) return .timeout;
            const step_ms: u32 = @intCast(@min(remaining, 250));
            _ = waiter.event.timedWaitMs(step_ms);
        }
    }

    pub fn decide(self: *Queue, id: u64, approve: bool) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.items.items) |item| {
            if (item.id == id and item.decision == .pending) {
                item.decision = if (approve) .approved else .rejected;
                item.event.set();
                return true;
            }
        }
        return false;
    }

    pub fn cancelAll(self: *Queue) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.items.items) |item| {
            if (item.decision == .pending) {
                item.decision = .cancelled;
                item.event.set();
            }
        }
    }

    pub fn pendingCount(self: *Queue) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        var n: usize = 0;
        for (self.items.items) |item| if (item.decision == .pending) {
            n += 1;
        };
        return n;
    }

    pub fn activeSnapshot(self: *Queue) ?PendingView {
        self.mutex.lock();
        defer self.mutex.unlock();
        var first: ?*Waiter = null;
        var count: usize = 0;
        for (self.items.items) |item| {
            if (item.decision == .pending) {
                if (first == null) first = item;
                count += 1;
            }
        }
        const item = first orelse return null;
        const rem_ms = @max(@as(i64, 0), item.deadline_ms - nowMs());
        return .{
            .id = item.id,
            .pending_count = count,
            .client_name = item.client_name,
            .client_name_len = item.client_name_len,
            .tool_name = item.tool_name,
            .tool_name_len = item.tool_name_len,
            .target = item.target,
            .target_len = item.target_len,
            .summary = item.summary,
            .summary_len = item.summary_len,
            .remaining_sec = @intCast(@divCeil(rem_ms, 1000)),
        };
    }
};
