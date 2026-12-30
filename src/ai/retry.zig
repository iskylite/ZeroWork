const std = @import("std");
pub const Policy = struct {
    max_attempts: u8 = 3,
    delays_ms: [3]u32 = .{ 1000, 2000, 4000 },
    pub fn delay(self: Policy, attempt: u8) !u32 {
        if (attempt >= self.max_attempts) return error.Exhausted;
        return self.delays_ms[@min(attempt, self.delays_ms.len - 1)];
    }
    /// Add bounded 0..25% jitter to reduce synchronized retry storms across concurrent tasks.
    pub fn delayWithJitter(self: Policy, attempt: u8, entropy: u64) !u32 {
        const base = try self.delay(attempt);
        if (base < 100) return base;
        const span = base / 4;
        if (span == 0) return base;
        var x = entropy ^ (@as(u64, attempt) *% 0x9E3779B97F4A7C15);
        x ^= x >> 30;
        x *%= 0xBF58476D1CE4E5B9;
        x ^= x >> 27;
        return base +| @as(u32, @intCast(x % (span + 1)));
    }
};

/// Configuration/authentication failures and cancellation cannot be repaired
/// by repeating the same request. Unknown transport failures retain the
/// existing bounded retry behavior.
pub fn isRetryable(err: anyerror) bool {
    return switch (err) {
        error.ContextFixedOverhead, error.SharedTaskTimeout, error.TaskAlreadyFinished, error.TaskPersistenceFailed => false,
        error.Cancelled, error.Timeout, error.ProviderFailure, error.MissingApiKey, error.ResponseTooLarge, error.RequestTooLarge, error.InsecureEndpoint, error.StreamCallbackFailed, error.MissingEndpoint, error.MissingModel, error.InvalidContextWindow, error.MissingAuthEnvironment, error.InvalidAuth, error.ProviderDisabled, error.MissingProviderConfiguration, error.ProviderMissingDone, error.OutOfMemory, error.UnsupportedToolProtocol, error.InvalidToolDefinition, error.InvalidToolCall, error.InvalidToolMessage, error.ToolRequestTooLarge, error.InvalidUtf8, error.UnsupportedEffort, error.ProviderProtocolMismatch, error.InvalidToolArguments => false,
        else => true,
    };
}

pub const Clock = struct {
    pub fn now(_: @This()) i128 {
        return @import("../platform/realtime.zig").monotonicNs();
    }
    pub fn sleep(_: @This(), ns: u64) void {
        const duration: std.c.timespec = .{ .sec = 0, .nsec = @intCast(ns) };
        // Recompute both deadlines and check Stop after every wake, including
        // interrupted sleeps. Requested sleep time is not elapsed time.
        _ = std.c.nanosleep(&duration, null);
    }
};

/// Short waits keep Stop/close cancellation responsive during rate limiting.
pub fn wait(delay_ms: u32, token: ?*@import("provider.zig").CancelToken) !void {
    return waitWithTiming(delay_ms, token, null, Clock{});
}

/// The optional request deadline is absolute and shared by all attempts.
/// Nanosecond precision also keeps Retry-After from rounding down a wait.
pub fn waitWithTiming(delay_ms: u32, token: ?*@import("provider.zig").CancelToken, deadline_ns: ?i128, timing: anytype) !void {
    const until = timing.now() + @as(i128, delay_ms) * std.time.ns_per_ms;
    while (true) {
        if (token) |cancel| if (cancel.isCancelled()) return error.Cancelled;
        const now = timing.now();
        if (deadline_ns) |deadline| if (now >= deadline) return error.Timeout;
        if (now >= until) return;
        var remaining = until - now;
        if (deadline_ns) |deadline| {
            remaining = @min(remaining, deadline - now);
        }
        timing.sleep(@intCast(@min(remaining, 50 * std.time.ns_per_ms)));
    }
}
test "provider retry policy backs off and exhausts" {
    const p: Policy = .{};
    try std.testing.expectEqual(@as(u32, 1000), try p.delay(0));
    try std.testing.expectError(error.Exhausted, p.delay(3));
}

test "cancelled rate limit wait never sleeps or retries" {
    var token: @import("provider.zig").CancelToken = .{};
    token.cancel();
    try std.testing.expectError(error.Cancelled, wait(60_000, &token));
    try std.testing.expect(!isRetryable(error.Cancelled));
    try std.testing.expect(!isRetryable(error.ProviderFailure));
    try std.testing.expect(isRetryable(error.RequestRejected));
}

test "invalid tool wire requests never retry an unchanged payload" {
    for ([_]anyerror{ error.UnsupportedToolProtocol, error.InvalidToolDefinition, error.InvalidToolCall, error.InvalidToolMessage, error.RequestTooLarge, error.ToolRequestTooLarge, error.InvalidUtf8, error.UnsupportedEffort, error.ProviderProtocolMismatch, error.InvalidToolArguments }) |err| {
        try std.testing.expect(!isRetryable(err));
    }
    try std.testing.expect(isRetryable(error.RequestRejected));
}

const TestTiming = struct {
    ns: i128 = 0,
    advance_ns: u64,
    sleeps: usize = 0,
    last_sleep_ns: u64 = 0,
    stop: ?*@import("provider.zig").CancelToken = null,
    fn now(self: *@This()) i128 {
        return self.ns;
    }
    fn sleep(self: *@This(), ns: u64) void {
        self.sleeps += 1;
        self.last_sleep_ns = ns;
        self.ns += self.advance_ns;
        if (self.stop) |token| token.cancel();
    }
};
test "retry deadline delayed wakes count elapsed time instead of requested sleeps" {
    var timing: TestTiming = .{ .advance_ns = 125 * std.time.ns_per_ms };
    try waitWithTiming(200, null, null, &timing);
    try std.testing.expectEqual(@as(usize, 2), timing.sleeps);
    try std.testing.expectEqual(@as(i128, 250 * std.time.ns_per_ms), timing.ns);
}
test "retry deadline early interrupted wakes cannot retry before Retry-After" {
    var timing: TestTiming = .{ .advance_ns = 10 * std.time.ns_per_ms };
    try waitWithTiming(100, null, null, &timing);
    try std.testing.expectEqual(@as(i128, 100 * std.time.ns_per_ms), timing.ns);
    try std.testing.expectEqual(@as(usize, 10), timing.sleeps);
}
test "retry deadline wait checks total budget after an overslept wake" {
    var timing: TestTiming = .{ .advance_ns = 125 * std.time.ns_per_ms };
    try std.testing.expectError(error.Timeout, waitWithTiming(60, null, 70 * std.time.ns_per_ms, &timing));
    try std.testing.expectEqual(@as(usize, 1), timing.sleeps);
}
test "retry deadline Stop interrupts a long wait at the first wake" {
    var token: @import("provider.zig").CancelToken = .{};
    var timing: TestTiming = .{ .advance_ns = 1, .stop = &token };
    try std.testing.expectError(error.Cancelled, waitWithTiming(60_000, &token, 120_000 * std.time.ns_per_ms, &timing));
    try std.testing.expectEqual(@as(usize, 1), timing.sleeps);
    try std.testing.expectEqual(@as(u64, 50 * std.time.ns_per_ms), timing.last_sleep_ns);
}
test "retry deadline zero waits and Stop retain deadline priority without sleeping" {
    var timing: TestTiming = .{ .advance_ns = 0 };
    try waitWithTiming(0, null, null, &timing);
    try std.testing.expectError(error.Timeout, waitWithTiming(0, null, 0, &timing));
    var token: @import("provider.zig").CancelToken = .{};
    token.cancel();
    try std.testing.expectError(error.Cancelled, waitWithTiming(0, &token, 0, &timing));
    try std.testing.expectEqual(@as(usize, 0), timing.sleeps);
}
test "retry deadline submillisecond remaining wait is not rounded down" {
    var timing: TestTiming = .{ .advance_ns = std.time.ns_per_ms - 1 };
    try waitWithTiming(1, null, null, &timing);
    try std.testing.expectEqual(@as(usize, 2), timing.sleeps);
    try std.testing.expectEqual(@as(u64, 1), timing.last_sleep_ns);
}

test "local task failures cannot be repaired by repeating model requests" {
    for ([_]anyerror{ error.SharedTaskTimeout, error.TaskAlreadyFinished, error.TaskPersistenceFailed }) |err| try std.testing.expect(!isRetryable(err));
}
