//! macOS kernel-backed unfair lock (`os_unfair_lock`).
//! Unlike `std.atomic.Mutex` spinlocks, contended callers sleep in the kernel
//! and benefit from priority inheritance on Apple Silicon P/E cores.
//! Callers MUST unlock on the same thread that acquired the lock.
const std = @import("std");

const OsUnfairLock = extern struct {
    _os_unfair_lock_opaque: u32 = 0,
};

extern "c" fn os_unfair_lock_lock(lock: *OsUnfairLock) void;
extern "c" fn os_unfair_lock_trylock(lock: *OsUnfairLock) bool;
extern "c" fn os_unfair_lock_unlock(lock: *OsUnfairLock) void;

pub const UnfairMutex = struct {
    inner: OsUnfairLock = .{},

    pub const unlocked: UnfairMutex = .{};

    pub inline fn lock(self: *UnfairMutex) void {
        os_unfair_lock_lock(&self.inner);
    }

    pub inline fn tryLock(self: *UnfairMutex) bool {
        return os_unfair_lock_trylock(&self.inner);
    }

    pub inline fn unlock(self: *UnfairMutex) void {
        os_unfair_lock_unlock(&self.inner);
    }
};

test "UnfairMutex supports nonblocking trylock and multi-thread exclusion" {
    const Context = struct {
        mutex: UnfairMutex = .unlocked,
        entered: std.atomic.Value(bool) = .init(false),
        acquired: std.atomic.Value(bool) = .init(false),
        value: usize = 0,

        fn work(self: *@This()) void {
            self.entered.store(true, .release);
            self.mutex.lock();
            defer self.mutex.unlock();
            self.value += 1;
            self.acquired.store(true, .release);
        }
    };

    var ctx: Context = .{};
    ctx.mutex.lock();
    try std.testing.expect(!ctx.mutex.tryLock());
    const thread = try std.Thread.spawn(.{}, Context.work, .{&ctx});
    while (!ctx.entered.load(.acquire)) std.atomic.spinLoopHint();
    try std.testing.expect(!ctx.acquired.load(.acquire));
    ctx.value = 41;
    ctx.mutex.unlock();
    thread.join();
    try std.testing.expectEqual(@as(usize, 42), ctx.value);
    try std.testing.expect(ctx.acquired.load(.acquire));
    try std.testing.expect(ctx.mutex.tryLock());
    ctx.mutex.unlock();
}
