//! Runtime verification probe for `ZeroWorkSandboxRunner`.
//! Only returns a helper path when `--probe` proves kernel App Sandbox and
//! outbound-network denial are both active.
const std = @import("std");

extern "c" fn _NSGetExecutablePath(buf: [*]u8, bufsize: *u32) c_int;

pub const ProbeResult = struct {
    sandboxed: bool = false,
    network_denied: bool = false,

    pub fn verified(self: ProbeResult) bool {
        return self.sandboxed and self.network_denied;
    }
};

pub fn parseProbeJson(bytes: []const u8) !ProbeResult {
    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidProbeResponse;
    var parsed = try std.json.parseFromSlice(struct {
        sandboxed: bool,
        network_denied: bool,
    }, std.heap.c_allocator, trimmed, .{});
    defer parsed.deinit();
    return .{
        .sandboxed = parsed.value.sandboxed,
        .network_denied = parsed.value.network_denied,
    };
}

fn currentExecutablePath(allocator: std.mem.Allocator) ?[]u8 {
    var size: u32 = 0;
    _ = _NSGetExecutablePath(@ptrCast(&size), &size);
    if (size == 0) return null;
    const buf = allocator.alloc(u8, size) catch return null;
    if (_NSGetExecutablePath(buf.ptr, &size) != 0) {
        allocator.free(buf);
        return null;
    }
    const path = std.mem.sliceTo(buf, 0);
    const out = allocator.dupe(u8, path) catch {
        allocator.free(buf);
        return null;
    };
    allocator.free(buf);
    return out;
}

fn candidateHelperPaths(allocator: std.mem.Allocator) ![]const []u8 {
    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |item| allocator.free(item);
        list.deinit(allocator);
    }
    if (currentExecutablePath(allocator)) |exe| {
        defer allocator.free(exe);
        if (std.fs.path.dirname(exe)) |dir| {
            try list.append(allocator, try std.fs.path.join(allocator, &.{ dir, "../Helpers/ZeroWorkSandboxRunner" }));
            try list.append(allocator, try std.fs.path.join(allocator, &.{ dir, "ZeroWorkSandboxRunner" }));
        }
    }
    return list.toOwnedSlice(allocator);
}

fn runProbe(allocator: std.mem.Allocator, helper_path: []const u8) bool {
    const result = std.process.run(allocator, std.Io.Threaded.global_single_threaded.io(), .{
        .argv = &.{ helper_path, "--probe" },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) return false;
    const parsed = parseProbeJson(result.stdout) catch return false;
    return parsed.verified();
}

pub fn resolveVerifiedHelper(allocator: std.mem.Allocator) ?[]u8 {
    const candidates = candidateHelperPaths(allocator) catch return null;
    defer {
        for (candidates) |item| allocator.free(item);
        allocator.free(candidates);
    }
    for (candidates) |candidate| {
        if (std.Io.Dir.accessAbsolute(std.Io.Threaded.global_single_threaded.io(), candidate, .{})) |_| {
            if (runProbe(allocator, candidate)) {
                return allocator.dupe(u8, candidate) catch null;
            }
        } else |_| {}
    }
    return null;
}

test "sandbox runner probe parser requires both sandboxed and network_denied" {
    const ok = try parseProbeJson("{\"sandboxed\":true,\"network_denied\":true}\n");
    try std.testing.expect(ok.verified());

    const no_sandbox = try parseProbeJson("{\"sandboxed\":false,\"network_denied\":true}");
    try std.testing.expect(!no_sandbox.verified());

    const net_open = try parseProbeJson("{\"sandboxed\":true,\"network_denied\":false}");
    try std.testing.expect(!net_open.verified());

    try std.testing.expectError(error.InvalidProbeResponse, parseProbeJson(""));
}
