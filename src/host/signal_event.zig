//! Lightweight cross-thread event built on POSIX pthread mutex + condvar.
//! Replaces busy-spin / 5ms nanosleep polling loops across Zig 0.17 workers.
//! NOT async-signal-safe; do not call from POSIX signal handlers.
const std = @import("std");
const builtin = @import("builtin");

extern "c" fn pthread_cond_timedwait_relative_np(
    cond: *std.c.pthread_cond_t,
    mutex: *std.c.pthread_mutex_t,
    reltime: *const std.c.timespec,
) std.c.E;

pub const SignalEvent = struct {
    mutex: std.c.pthread_mutex_t = .{},
    cond: std.c.pthread_cond_t = .{},
    signaled: bool = false,

    pub fn deinit(self: *SignalEvent) void {
        _ = std.c.pthread_cond_destroy(&self.cond);
        _ = std.c.pthread_mutex_destroy(&self.mutex);
        self.* = undefined;
    }

    pub fn set(self: *SignalEvent) void {
        _ = std.c.pthread_mutex_lock(&self.mutex);
        self.signaled = true;
        _ = std.c.pthread_cond_broadcast(&self.cond);
        _ = std.c.pthread_mutex_unlock(&self.mutex);
    }

    pub fn reset(self: *SignalEvent) void {
        _ = std.c.pthread_mutex_lock(&self.mutex);
        self.signaled = false;
        _ = std.c.pthread_mutex_unlock(&self.mutex);
    }

    pub fn wait(self: *SignalEvent) void {
        _ = std.c.pthread_mutex_lock(&self.mutex);
        while (!self.signaled) {
            _ = std.c.pthread_cond_wait(&self.cond, &self.mutex);
        }
        _ = std.c.pthread_mutex_unlock(&self.mutex);
    }

    pub fn timedWaitMs(self: *SignalEvent, timeout_ms: u32) bool {
        _ = std.c.pthread_mutex_lock(&self.mutex);
        defer _ = std.c.pthread_mutex_unlock(&self.mutex);
        if (self.signaled) return true;
        if (comptime builtin.os.tag == .macos) {
            const deadline_ns = nowMonotonicNs() + @as(i128, timeout_ms) * std.time.ns_per_ms;
            while (!self.signaled) {
                const remaining_ns = deadline_ns - nowMonotonicNs();
                if (remaining_ns <= 0) break;
                const rel: std.c.timespec = .{
                    .sec = @intCast(@divFloor(remaining_ns, std.time.ns_per_s)),
                    .nsec = @intCast(@mod(remaining_ns, std.time.ns_per_s)),
                };
                const rc = pthread_cond_timedwait_relative_np(&self.cond, &self.mutex, &rel);
                if (rc != .SUCCESS and rc != .INTR) break;
            }
            return self.signaled;
        }
        var ts: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.REALTIME, &ts);
        const add_ns: i64 = @as(i64, timeout_ms) * std.time.ns_per_ms;
        const total_ns: i64 = @as(i64, ts.nsec) + add_ns;
        ts.sec += @intCast(@divFloor(total_ns, std.time.ns_per_s));
        ts.nsec = @intCast(@mod(total_ns, std.time.ns_per_s));
        while (!self.signaled) {
            const rc = std.c.pthread_cond_timedwait(&self.cond, &self.mutex, &ts);
            if (rc != .SUCCESS and rc != .INTR) break;
        }
        return self.signaled;
    }

    fn nowMonotonicNs() i128 {
        var ts: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.MONOTONIC, &ts);
        return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
    }
};

test "SignalEvent wait, reset, and monotonic timedWaitMs" {
    var ev: SignalEvent = .{};
    defer ev.deinit();
    try std.testing.expect(!ev.timedWaitMs(10));
    ev.set();
    try std.testing.expect(ev.timedWaitMs(10));
    ev.reset();
    try std.testing.expect(!ev.timedWaitMs(5));
}
