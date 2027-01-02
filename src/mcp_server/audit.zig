//! Thread-safe redacted audit ring buffer for external MCP server calls.
const std = @import("std");
const UnfairMutex = @import("../host/unfair_mutex.zig").UnfairMutex;

pub const capacity: usize = 256;

pub const ApprovalOutcome = enum {
    not_needed,
    auto,
    approved,
    rejected,
    timeout,
    denied_readonly,
    paused,
};

pub const Status = enum {
    ok,
    err,
};

pub const Entry = struct {
    sequence: u64 = 0,
    timestamp_ms: i64 = 0,
    session_id: [64]u8 = @splat(0),
    session_id_len: usize = 0,
    client_name: [64]u8 = @splat(0),
    client_name_len: usize = 0,
    tool_name: [64]u8 = @splat(0),
    tool_name_len: usize = 0,
    target: [128]u8 = @splat(0),
    target_len: usize = 0,
    summary: [256]u8 = @splat(0),
    summary_len: usize = 0,
    approval: ApprovalOutcome = .not_needed,
    status: Status = .ok,
    duration_ms: u64 = 0,

    pub fn sessionId(self: *const Entry) []const u8 {
        return self.session_id[0..self.session_id_len];
    }
    pub fn clientName(self: *const Entry) []const u8 {
        return self.client_name[0..self.client_name_len];
    }
    pub fn toolName(self: *const Entry) []const u8 {
        return self.tool_name[0..self.tool_name_len];
    }
    pub fn targetSlice(self: *const Entry) []const u8 {
        return self.target[0..self.target_len];
    }
    pub fn summarySlice(self: *const Entry) []const u8 {
        return self.summary[0..self.summary_len];
    }
};

pub const RecordInput = struct {
    timestamp_ms: i64,
    session_id: []const u8,
    client_name: []const u8,
    tool_name: []const u8,
    target: []const u8,
    summary: []const u8,
    approval: ApprovalOutcome,
    status: Status,
    duration_ms: u64,
};

fn copyTrunc(dst: []u8, src: []const u8) usize {
    var len = @min(dst.len, src.len);
    while (len > 0 and len < src.len and (src[len] & 0xc0) == 0x80) len -= 1;
    @memcpy(dst[0..len], src[0..len]);
    return len;
}

pub fn isSensitiveKey(key: []const u8) bool {
    const needles = [_][]const u8{
        "password",
        "secret",
        "token",
        "private_key",
        "passphrase",
        "authorization",
        "api_key",
        "credential",
    };
    for (needles) |needle| {
        if (containsAsciiIgnoreCase(key, needle)) return true;
    }
    return false;
}

fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |i| {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

/// Redacts sensitive JSON object keys before audit recording or UI approval display.
pub fn redactArguments(allocator: std.mem.Allocator, raw_json: []const u8, max_bytes: usize) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch, raw_json, .{}) catch {
        const clipped = raw_json[0..@min(raw_json.len, max_bytes)];
        return allocator.dupe(u8, clipped);
    };
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try writeRedacted(&out.writer, parsed);
    const full = try out.toOwnedSlice();
    if (full.len <= max_bytes) return full;
    var cut = max_bytes;
    while (cut > 0 and (full[cut] & 0xc0) == 0x80) cut -= 1;
    const truncated = try allocator.dupe(u8, full[0..cut]);
    allocator.free(full);
    return truncated;
}

fn writeRedacted(writer: *std.Io.Writer, value: std.json.Value) !void {
    switch (value) {
        .object => |obj| {
            try writer.writeByte('{');
            var it = obj.iterator();
            var first = true;
            while (it.next()) |kv| {
                if (!first) try writer.writeByte(',');
                first = false;
                try std.json.Stringify.value(kv.key_ptr.*, .{}, writer);
                try writer.writeByte(':');
                if (isSensitiveKey(kv.key_ptr.*)) {
                    try writer.writeAll("\"[REDACTED]\"");
                } else {
                    try writeRedacted(writer, kv.value_ptr.*);
                }
            }
            try writer.writeByte('}');
        },
        .array => |arr| {
            try writer.writeByte('[');
            for (arr.items, 0..) |item, i| {
                if (i != 0) try writer.writeByte(',');
                try writeRedacted(writer, item);
            }
            try writer.writeByte(']');
        },
        else => try std.json.Stringify.value(value, .{}, writer),
    }
}

pub const Log = struct {
    mutex: UnfairMutex = .{},
    enabled: std.atomic.Value(bool) = .init(true),
    entries: [capacity]Entry = @splat(.{}),
    head: usize = 0,
    count: usize = 0,
    next_seq: u64 = 1,

    pub fn record(self: *Log, input: RecordInput) void {
        if (!self.enabled.load(.acquire)) return;
        self.mutex.lock();
        defer self.mutex.unlock();
        var entry: Entry = .{
            .sequence = self.next_seq,
            .timestamp_ms = input.timestamp_ms,
            .approval = input.approval,
            .status = input.status,
            .duration_ms = input.duration_ms,
        };
        self.next_seq += 1;
        entry.session_id_len = copyTrunc(&entry.session_id, input.session_id);
        entry.client_name_len = copyTrunc(&entry.client_name, input.client_name);
        entry.tool_name_len = copyTrunc(&entry.tool_name, input.tool_name);
        entry.target_len = copyTrunc(&entry.target, input.target);
        entry.summary_len = copyTrunc(&entry.summary, input.summary);
        self.entries[self.head] = entry;
        self.head = (self.head + 1) % capacity;
        if (self.count < capacity) self.count += 1;
    }

    pub fn clear(self: *Log) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.head = 0;
        self.count = 0;
    }

    /// Copies up to `out.len` most-recent entries, newest first.
    pub fn snapshot(self: *Log, out: []Entry) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        const take = @min(out.len, self.count);
        for (0..take) |i| {
            const idx = (self.head + capacity - 1 - i) % capacity;
            out[i] = self.entries[idx];
        }
        return take;
    }

    pub fn totalCount(self: *Log) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.count;
    }
};
