//! Atomic 0600 discovery file publisher for the 127.0.0.1 Streamable HTTP MCP server.
//! Never writes bearer tokens or credentials into the discovery file.
const std = @import("std");

pub const protocol_version = "2025-03-26";

pub const Info = struct {
    endpoint: []const u8,
    port: u16,
    pid: i32,
    protocol_version: []const u8 = protocol_version,
    started_at_ms: i64,
};

pub fn writeAtomic(allocator: std.mem.Allocator, path: []const u8, port: u16, started_at_ms: i64) !void {
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
    const endpoint = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/mcp", .{port});
    defer allocator.free(endpoint);
    const info: Info = .{
        .endpoint = endpoint,
        .port = port,
        .pid = @intCast(std.c.getpid()),
        .protocol_version = protocol_version,
        .started_at_ms = started_at_ms,
    };
    const json = try std.json.Stringify.valueAlloc(allocator, info, .{});
    defer allocator.free(json);

    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp.{d}", .{ path, std.c.getpid() });
    defer allocator.free(tmp_path);
    const tmp_z = try allocator.dupeSentinel(u8, tmp_path, 0);
    defer allocator.free(tmp_z);
    const final_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(final_z);

    const flags: std.c.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true };
    const fd = std.c.open(tmp_z.ptr, flags, @as(std.c.mode_t, 0o600));
    if (fd < 0) return error.DiscoveryWriteFailed;
    errdefer {
        _ = std.c.close(fd);
        _ = std.c.unlink(tmp_z.ptr);
    }
    _ = std.c.fchmod(fd, 0o600);
    var written: usize = 0;
    while (written < json.len) {
        const n = std.c.write(fd, json.ptr + written, json.len - written);
        if (n <= 0) return error.DiscoveryWriteFailed;
        written += @intCast(n);
    }
    if (std.c.close(fd) != 0) {
        _ = std.c.unlink(tmp_z.ptr);
        return error.DiscoveryWriteFailed;
    }
    if (std.c.rename(tmp_z.ptr, final_z.ptr) != 0) {
        _ = std.c.unlink(tmp_z.ptr);
        return error.DiscoveryWriteFailed;
    }
}

pub fn remove(allocator: std.mem.Allocator, path: []const u8) void {
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return;
    const z = allocator.dupeSentinel(u8, path, 0) catch return;
    defer allocator.free(z);
    _ = std.c.unlink(z.ptr);
}

pub fn defaultPath(allocator: std.mem.Allocator, data_directory: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ data_directory, "mcp-server.json" });
}
