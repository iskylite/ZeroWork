//! Exclusive worker-owned stream. Only Handle crosses to the controller.
const std = @import("std");
const Session = @import("pty_protocol.zig").Session;
const now = @import("../platform/realtime.zig").monotonicNs;
const Atomic = std.atomic.Value;

pub const Handle = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    upload: bool,
    local_path: []const u8,
    remote_path: []const u8,
    input_revision: u64,
    output_sequence: u64,
    refs: Atomic(usize) = .init(1),
    cancel_requested: Atomic(bool) = .init(false),
    armed: Atomic(bool) = .init(false),
    done: Atomic(bool) = .init(false),
    transferred: Atomic(u64) = .init(0),
    total: Atomic(u64) = .init(0),
    cancelled: bool = false,
    failure: ?[]const u8 = null,
    target: [8192]u8 = undefined,
    target_len: Atomic(usize) = .init(0),

    pub fn create(a: std.mem.Allocator, io: std.Io, upload: bool, local_path: []const u8, remote_path: []const u8, input_revision: u64, output_sequence: u64) !*Handle {
        const h = try a.create(Handle);
        errdefer a.destroy(h);
        const local = try a.dupe(u8, local_path);
        errdefer a.free(local);
        h.* = .{ .allocator = a, .io = io, .upload = upload, .local_path = local, .remote_path = try a.dupe(u8, remote_path), .input_revision = input_revision, .output_sequence = output_sequence };
        return h;
    }
    pub fn retain(self: *Handle) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }
    pub fn release(self: *Handle) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        const a = self.allocator;
        a.free(self.local_path);
        a.free(self.remote_path);
        a.destroy(self);
    }
    pub fn cancel(self: *Handle) void {
        self.cancel_requested.store(true, .release);
    }
    pub fn finish(self: *Handle, failure: ?[]const u8, cancelled: bool) void {
        self.failure = failure;
        self.cancelled = cancelled;
        self.done.store(true, .release);
    }
    pub fn update(self: *Handle, transferred: u64, total: u64) void {
        self.total.store(total, .release);
        self.transferred.store(transferred, .release);
    }
    pub const Status = struct { done: bool, cancelled: bool, failure: ?[]const u8, transferred: u64, total: u64 };
    pub fn status(self: *const Handle) Status {
        const done = self.done.load(.acquire);
        return .{ .done = done, .cancelled = done and self.cancelled, .failure = if (done) self.failure else null, .transferred = self.transferred.load(.acquire), .total = self.total.load(.acquire) };
    }
    fn publishTarget(self: *Handle, target: []const u8) void {
        if (self.target_len.load(.monotonic) != 0 or target.len == 0 or target.len > self.target.len) return;
        @memcpy(self.target[0..target.len], target);
        self.target_len.store(target.len, .release);
    }
    pub fn copyTarget(self: *const Handle, buf: []u8) ?[]const u8 {
        const n = self.target_len.load(.acquire);
        if (n == 0 or n > buf.len) return null;
        @memcpy(buf[0..n], self.target[0..n]);
        return buf[0..n];
    }
};
pub const Channel = struct {
    busy: Atomic(bool) = .init(false),
    mutex: std.atomic.Mutex = .unlocked,
    handle: ?*Handle = null,
    session: ?*Session = null,
    last_activity: i128 = 0,
    started: i128 = 0,
    cancelling: bool = false,
    offered: usize = 0,

    fn lock(self: *Channel) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }
    pub fn active(self: *const Channel) bool {
        return self.busy.load(.acquire);
    }
    pub fn start(self: *Channel, h: *Handle) !void {
        if (!self.mutex.tryLock()) return error.WorkerBusy;
        defer self.mutex.unlock();
        if (self.handle != null) return error.TerminalBusy;
        h.retain();
        self.handle = h;
        self.cancelling = false;
        self.offered = 0;
        self.started = now();
        self.last_activity = self.started;
        self.busy.store(true, .release);
    }
    fn close(self: *Channel, failure: ?[]const u8, cancelled: bool) void {
        const h = self.handle orelse return;
        if (self.session) |s| {
            s.deinit();
            h.allocator.destroy(s);
            self.session = null;
        }
        h.finish(failure, cancelled);
        h.release();
        self.handle = null;
        self.busy.store(false, .release);
    }
    pub fn abort(self: *Channel) void {
        self.lock();
        defer self.mutex.unlock();
        self.close("ConnectionLost", false);
    }
    pub fn deinit(self: *Channel) void {
        self.abort();
    }
    fn publish(self: *Channel, s: *Session) void {
        const h = self.handle.?;
        h.update(s.transferred, s.total);
        h.publishTarget(s.target);
        if (s.done) self.close(s.failure, s.cancelled);
    }
    fn begin(self: *Channel, h: *Handle) !*Session {
        const s = try h.allocator.create(Session);
        errdefer h.allocator.destroy(s);
        s.* = try Session.init(h.allocator, h.io, h.upload, h.local_path, h.remote_path);
        self.session = s;
        return s;
    }
    pub fn peek(self: *Channel, buf: []u8) usize {
        self.lock();
        defer self.mutex.unlock();
        const h = self.handle orelse return 0;
        const cancel = h.cancel_requested.load(.acquire);
        if (cancel and self.session == null) {
            self.close(null, true);
            return 0;
        }
        if (!h.armed.load(.acquire)) return 0;
        const s = self.session orelse self.begin(h) catch |err| {
            self.close(@errorName(err), false);
            return 0;
        };
        const time = now();
        if ((!s.ready and time - self.started > 8 * std.time.ns_per_s) or time - self.last_activity > 22 * std.time.ns_per_s) {
            self.close(if (s.ready) "TransferTimeout" else "HandshakeTimeout", false);
            return 0;
        }
        if (cancel and !self.cancelling and self.offered == 0) {
            self.cancelling = true;
            s.cancel();
            self.publish(s);
            if (self.session == null) return 0;
        }
        const bytes = s.output();
        const n = @min(bytes.len, buf.len);
        @memcpy(buf[0..n], bytes[0..n]);
        self.offered = n;
        return n;
    }
    pub fn sent(self: *Channel, n: usize) void {
        self.lock();
        defer self.mutex.unlock();
        const s = self.session orelse return;
        if (n == 0) return;
        if (n > self.offered) {
            self.close("InvalidWrite", false);
            return;
        }
        self.offered -= n;
        self.last_activity = now();
        s.sent(n);
        self.publish(s);
    }
    pub fn consume(self: *Channel, bytes: []const u8) []const u8 {
        self.lock();
        defer self.mutex.unlock();
        const s = self.session orelse {
            if (bytes.len != 0) self.close("TransferTargetChanged", false);
            return bytes;
        };
        const n = s.feed(bytes) catch |err| {
            self.close(@errorName(err), false);
            return "";
        };
        if (n != 0) self.last_activity = now();
        self.publish(s);
        return bytes[n..];
    }
};
