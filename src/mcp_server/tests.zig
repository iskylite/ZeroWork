//! Unit and real 127.0.0.1 loopback Streamable HTTP tests for the external MCP server.
const std = @import("std");
const server_mod = @import("server.zig");
const config = @import("../config/config.zig");

const StubBackend = struct {
    reclaimed: usize = 0,
    fn invoke(_: *anyopaque, call: server_mod.protocol.CallContext, a: std.mem.Allocator) !server_mod.protocol.ToolCallOutput {
        if (std.mem.eql(u8, call.spec.name, "bmc_ikvm.screenshot")) {
            const fake_png = "\x89PNG\r\n\x1a\nfake";
            return .{ .content_json = try server_mod.protocol.imageContentArray(a, "image/png", fake_png, "{\"observation_id\":1}") };
        }
        const payload = try std.json.Stringify.valueAlloc(a, .{ .ok = true, .tool = call.spec.name }, .{});
        defer a.free(payload);
        return .{ .content_json = try server_mod.protocol.textContentArray(a, payload) };
    }
    fn reclaim(raw: *anyopaque, handles: []const @import("../host/identity.zig").SessionHandle) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.reclaimed += handles.len;
    }
};

fn sendHttp(allocator: std.mem.Allocator, port: u16, raw_request: []const u8) ![]u8 {
    const fd = std.c.socket(std.c.AF.INET, std.c.SOCK.STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    defer _ = std.c.close(fd);
    var addr: std.c.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, port),
        .addr = std.mem.nativeToBig(u32, 0x7f000001),
    };
    if (std.c.connect(fd, @ptrCast(&addr), @sizeOf(@TypeOf(addr))) != 0) return error.ConnectFailed;
    var sent: usize = 0;
    while (sent < raw_request.len) {
        const n = std.c.send(fd, raw_request.ptr + sent, raw_request.len - sent, 0);
        if (n <= 0) return error.SendFailed;
        sent += @intCast(n);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = std.c.recv(fd, &buf, buf.len, 0);
        if (n <= 0) break;
        try out.appendSlice(allocator, buf[0..@intCast(n)]);
    }
    return out.toOwnedSlice(allocator);
}

fn extractHeader(response: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, response, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), name)) {
            return std.mem.trim(u8, line[colon + 1 ..], " \t");
        }
    }
    return null;
}

test "mcp_server CLI overrides accept supported flags and reject unsupported flags" {
    const ok = try server_mod.cli.Overrides.parseArgs(&.{ "ZeroWork", "--mcp-enable", "--mcp-port", "19777", "--mcp-readonly", "--mcp-discovery-file=/tmp/zw.json" });
    try std.testing.expectEqual(@as(?bool, true), ok.enable);
    try std.testing.expectEqual(@as(?u16, 19777), ok.port);
    try std.testing.expect(ok.readonly);
    try std.testing.expectEqualStrings("/tmp/zw.json", ok.discovery_file.?);

    const dis = try server_mod.cli.Overrides.parseArgs(&.{ "ZeroWork", "--mcp-disable" });
    try std.testing.expectEqual(@as(?bool, false), dis.enable);

    inline for (.{ "--mcp-stdio-bridge", "--mcp-host", "--mcp-sse", "--mcp-token" }) |bad| {
        try std.testing.expectError(error.UnsupportedMcpFlag, server_mod.cli.Overrides.parseArgs(&.{ "ZeroWork", bad }));
    }
}

test "mcp_server audit redacts sensitive keys and ring buffer preserves newest entries" {
    const a = std.testing.allocator;
    const redacted = try server_mod.audit.redactArguments(a, "{\"host\":\"10.0.0.1\",\"password\":\"s3cr3t\",\"nested\":{\"api_key\":\"k1\",\"token\":\"t1\"}}", 256);
    defer a.free(redacted);
    try std.testing.expect(std.mem.indexOf(u8, redacted, "s3cr3t") == null);
    try std.testing.expect(std.mem.indexOf(u8, redacted, "k1") == null);
    try std.testing.expect(std.mem.indexOf(u8, redacted, "t1") == null);
    try std.testing.expect(std.mem.indexOf(u8, redacted, "[REDACTED]") != null);

    var log: server_mod.audit.Log = .{};
    log.record(.{ .timestamp_ms = 1, .session_id = "s1", .client_name = "c1", .tool_name = "t1", .target = "h1", .summary = "{}", .approval = .auto, .status = .ok, .duration_ms = 3 });
    log.record(.{ .timestamp_ms = 2, .session_id = "s1", .client_name = "c1", .tool_name = "t2", .target = "h2", .summary = "{}", .approval = .approved, .status = .err, .duration_ms = 7 });
    var buf: [4]server_mod.audit.Entry = undefined;
    try std.testing.expectEqual(@as(usize, 2), log.snapshot(&buf));
    try std.testing.expectEqualStrings("t2", buf[0].toolName());
    try std.testing.expectEqualStrings("t1", buf[1].toolName());
    log.clear();
    try std.testing.expectEqual(@as(usize, 0), log.totalCount());
}

test "mcp_server catalog excludes management and browser tools while exposing versioned notes and KVM" {
    // Included core domains
    try std.testing.expect(server_mod.protocol.findTool("host.list_hosts") != null);
    try std.testing.expect(server_mod.protocol.findTool("host.open_session") != null);
    try std.testing.expect(server_mod.protocol.findTool("run_command") != null);
    try std.testing.expect(server_mod.protocol.findTool("host.read_command_output") != null);
    try std.testing.expect(server_mod.protocol.findTool("host.run_in_terminal") != null);
    try std.testing.expect(server_mod.protocol.findTool("host.notes_list_versions") != null);
    try std.testing.expect(server_mod.protocol.findTool("host.notes_read_version") != null);
    try std.testing.expect(server_mod.protocol.findTool("host.notes_create_version") != null);
    try std.testing.expect(server_mod.protocol.findTool("host.notes_restore_version") != null);
    try std.testing.expect(server_mod.protocol.findTool("bmc_ikvm.screenshot") != null);
    try std.testing.expect(server_mod.protocol.findTool("bmc_ikvm.pointer") != null);
    try std.testing.expect(server_mod.protocol.findTool("bmc_ikvm.keyboard") != null);

    // Strictly excluded management and browser interaction tools
    try std.testing.expect(server_mod.protocol.findTool("host.create_host") == null);
    try std.testing.expect(server_mod.protocol.findTool("host.create_group") == null);
    try std.testing.expect(server_mod.protocol.findTool("host.rename_group") == null);
    try std.testing.expect(server_mod.protocol.findTool("host.notes_delete") == null);
    try std.testing.expect(server_mod.protocol.findTool("host.notes_delete_version") == null);
    try std.testing.expect(server_mod.protocol.findTool("bmc_ikvm.set_power") == null);
    try std.testing.expect(server_mod.protocol.findTool("bmc_ikvm.set_boot") == null);
    try std.testing.expect(server_mod.protocol.findTool("web.click") == null);

    const ro_cfg: config.McpServer = .{ .approval_mode = .readonly };
    try std.testing.expect(!server_mod.protocol.isToolEnabled(server_mod.protocol.findTool("run_command").?, ro_cfg));
    try std.testing.expect(!server_mod.protocol.isToolEnabled(server_mod.protocol.findTool("host.notes_update").?, ro_cfg));
    try std.testing.expect(server_mod.protocol.isToolEnabled(server_mod.protocol.findTool("host.notes_list_versions").?, ro_cfg));
}

test "mcp_server loopback Streamable HTTP enforces Host, Origin, Bearer auth, /mcp only, Base64 images, and DELETE teardown" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(tmp_path);
    const disc_path = try server_mod.discovery.defaultPath(a, tmp_path);
    defer a.free(disc_path);

    var mgr = try server_mod.Manager.init(a);
    defer mgr.deinit();
    mgr.applyConfig(.{
        .enabled = true,
        .port = 0,
        .approval_mode = .auto,
        .session_retention = .close_on_disconnect,
    });
    try mgr.setDiscoveryPath(disc_path);

    const token = server_mod.generateToken();
    var stub: StubBackend = .{};
    const port = try mgr.start(.{
        .context = &stub,
        .invoke = StubBackend.invoke,
        .reclaim_sessions = StubBackend.reclaim,
    }, &token);
    try std.testing.expect(port != 0);

    // Discovery file must exist with mode 0600 and contain no bearer token.
    const disc_stat = try std.Io.Dir.cwd().statFile(std.testing.io, disc_path, .{});
    try std.testing.expectEqual(@as(u32, 0o600), @intFromEnum(disc_stat.permissions) & 0o777);
    const disc_bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, disc_path, a, .limited(4096));
    defer a.free(disc_bytes);
    try std.testing.expect(std.mem.indexOf(u8, disc_bytes, &token) == null);

    // 401 unauthorized
    const unauth_req = try std.fmt.allocPrint(a, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Length: 2\r\n\r\n{{}}", .{port});
    defer a.free(unauth_req);
    const unauth_res = try sendHttp(a, port, unauth_req);
    defer a.free(unauth_res);
    try std.testing.expect(std.mem.startsWith(u8, unauth_res, "HTTP/1.1 401 "));

    // 403 invalid Host (DNS rebinding guard)
    const bad_host_req = try std.fmt.allocPrint(a, "POST /mcp HTTP/1.1\r\nHost: evil.example:{d}\r\nAuthorization: Bearer {s}\r\nContent-Length: 2\r\n\r\n{{}}", .{ port, &token });
    defer a.free(bad_host_req);
    const bad_host_res = try sendHttp(a, port, bad_host_req);
    defer a.free(bad_host_res);
    try std.testing.expect(std.mem.startsWith(u8, bad_host_res, "HTTP/1.1 403 "));

    // 403 bad Origin (CSRF guard)
    const bad_origin_req = try std.fmt.allocPrint(a, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: http://evil.example\r\nAuthorization: Bearer {s}\r\nContent-Length: 2\r\n\r\n{{}}", .{ port, &token });
    defer a.free(bad_origin_req);
    const bad_origin_res = try sendHttp(a, port, bad_origin_req);
    defer a.free(bad_origin_res);
    try std.testing.expect(std.mem.startsWith(u8, bad_origin_res, "HTTP/1.1 403 "));

    // 404 legacy /sse rejected
    const sse_req = try std.fmt.allocPrint(a, "GET /sse HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n", .{ port, &token });
    defer a.free(sse_req);
    const sse_res = try sendHttp(a, port, sse_req);
    defer a.free(sse_res);
    try std.testing.expect(std.mem.startsWith(u8, sse_res, "HTTP/1.1 404 "));

    // Initialize session
    const init_body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"clientInfo\":{\"name\":\"test-client\",\"version\":\"1.0\"}}}";
    const init_req = try std.fmt.allocPrint(a, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ port, &token, init_body.len, init_body });
    defer a.free(init_req);
    const init_res = try sendHttp(a, port, init_req);
    defer a.free(init_res);
    try std.testing.expect(std.mem.startsWith(u8, init_res, "HTTP/1.1 200 "));
    const sid = extractHeader(init_res, "Mcp-Session-Id") orelse return error.MissingSessionId;

    // tools/list returns catalog without create_host
    const list_body = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}";
    const list_req = try std.fmt.allocPrint(a, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nMcp-Session-Id: {s}\r\nContent-Length: {d}\r\n\r\n{s}", .{ port, &token, sid, list_body.len, list_body });
    defer a.free(list_req);
    const list_res = try sendHttp(a, port, list_req);
    defer a.free(list_res);
    try std.testing.expect(std.mem.indexOf(u8, list_res, "host.list_hosts") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_res, "host.notes_restore_version") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_res, "host.create_host") == null);

    // tools/call for KVM screenshot returns standard MCP Base64 image block
    const shot_body = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"bmc_ikvm.screenshot\",\"arguments\":{\"session_ids\":[1]}}}";
    const shot_req = try std.fmt.allocPrint(a, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nMcp-Session-Id: {s}\r\nContent-Length: {d}\r\n\r\n{s}", .{ port, &token, sid, shot_body.len, shot_body });
    defer a.free(shot_req);
    const shot_res = try sendHttp(a, port, shot_req);
    defer a.free(shot_res);
    try std.testing.expect(std.mem.indexOf(u8, shot_res, "\"type\":\"image\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, shot_res, "\"mimeType\":\"image/png\"") != null);

    // Record an owned handle and verify DELETE /mcp reclaims it
    mgr.sessions.recordOwnedHandle(sid, .{ .session_id = @fromBackingInt(42), .generation = 1 });
    const del_req = try std.fmt.allocPrint(a, "DELETE /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nMcp-Session-Id: {s}\r\n\r\n", .{ port, &token, sid });
    defer a.free(del_req);
    const del_res = try sendHttp(a, port, del_req);
    defer a.free(del_res);
    try std.testing.expect(std.mem.startsWith(u8, del_res, "HTTP/1.1 200 "));
    try std.testing.expectEqual(@as(usize, 1), stub.reclaimed);

    // Stop removes discovery file
    mgr.stop();
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, disc_path, .{}));
}
