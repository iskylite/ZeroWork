//! Strict 127.0.0.1-only MCP Streamable HTTP transport (single endpoint /mcp).
//! Supports POST (JSON or SSE for long-running calls), GET (SSE notifications),
//! and DELETE (session termination). Rejects non-loopback Host/Origin and invalid tokens.
//! Intentionally provides NO stdio bridge and NO legacy /sse + /messages endpoints.
const std = @import("std");
const protocol = @import("protocol.zig");
const UnfairMutex = @import("../host/unfair_mutex.zig").UnfairMutex;

const max_header_bytes: usize = 16 * 1024;
const max_body_bytes: usize = 2 * 1024 * 1024;

pub const Status = enum {
    stopped,
    running,
    paused,
    port_conflict,
    failed,
};

pub const Options = struct {
    requested_port: u16 = 19680,
    dispatch: protocol.DispatchContext,
};

const HeaderMap = struct {
    host: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    authorization: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    accept: ?[]const u8 = null,
    transfer_encoding: ?[]const u8 = null,
    content_length: ?usize = null,
};

const ParsedRequest = struct {
    method: []const u8,
    path: []const u8,
    headers: HeaderMap,
    body: []u8,

    fn deinit(self: *ParsedRequest, allocator: std.mem.Allocator) void {
        allocator.free(self.body);
    }
};

pub const Server = struct {
    allocator: std.mem.Allocator,
    dispatch: protocol.DispatchContext,
    listen_fd: std.c.fd_t = -1,
    bound_port: u16 = 0,
    accept_thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    token_mutex: UnfairMutex = .{},
    bearer_token: [128]u8 = @splat(0),
    bearer_token_len: usize = 0,
    active_workers: std.atomic.Value(u32) = .init(0),
    status_val: std.atomic.Value(u8) = .init(@intFromEnum(Status.stopped)),

    pub fn init(allocator: std.mem.Allocator, dispatch: protocol.DispatchContext) Server {
        return .{
            .allocator = allocator,
            .dispatch = dispatch,
        };
    }

    pub fn setToken(self: *Server, token: []const u8) !void {
        if (token.len < 16 or token.len > self.bearer_token.len) return error.InvalidToken;
        self.token_mutex.lock();
        defer self.token_mutex.unlock();
        @memset(&self.bearer_token, 0);
        @memcpy(self.bearer_token[0..token.len], token);
        self.bearer_token_len = token.len;
    }

    pub fn verifyBearer(self: *Server, auth_header: ?[]const u8) bool {
        const hdr = auth_header orelse return false;
        const prefix = "Bearer ";
        if (hdr.len <= prefix.len or !std.ascii.eqlIgnoreCase(hdr[0..prefix.len], prefix)) return false;
        const supplied = std.mem.trim(u8, hdr[prefix.len..], " \t");
        self.token_mutex.lock();
        defer self.token_mutex.unlock();
        const expected = self.bearer_token[0..self.bearer_token_len];
        if (expected.len == 0 or supplied.len != expected.len) return false;
        var diff: u8 = 0;
        for (supplied, expected) |a, b| diff |= a ^ b;
        return diff == 0;
    }

    pub fn status(self: *const Server) Status {
        if (self.dispatch.sessions.paused.load(.acquire) and self.status_val.load(.acquire) == @intFromEnum(Status.running)) {
            return .paused;
        }
        return @enumFromInt(self.status_val.load(.acquire));
    }

    pub fn port(self: *const Server) u16 {
        return self.bound_port;
    }

    pub fn start(self: *Server, requested_port: u16) !u16 {
        if (self.accept_thread != null) return self.bound_port;

        const fd = std.c.socket(std.c.AF.INET, std.c.SOCK.STREAM, 0);
        if (fd < 0) {
            self.status_val.store(@intFromEnum(Status.failed), .release);
            return error.SocketFailed;
        }
        errdefer _ = std.c.close(fd);

        var reuse: c_int = 1;
        _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.REUSEADDR, &reuse, @sizeOf(c_int));

        // Hard-coded loopback 127.0.0.1 — never configurable to 0.0.0.0 or LAN.
        var addr: std.c.sockaddr.in = .{
            .port = std.mem.nativeToBig(u16, requested_port),
            .addr = std.mem.nativeToBig(u32, 0x7f000001),
        };
        if (std.c.bind(fd, @ptrCast(&addr), @sizeOf(@TypeOf(addr))) != 0) {
            self.status_val.store(@intFromEnum(Status.port_conflict), .release);
            return error.BindFailed;
        }
        if (std.c.listen(fd, 16) != 0) {
            self.status_val.store(@intFromEnum(Status.failed), .release);
            return error.ListenFailed;
        }
        var sock_len: std.c.socklen_t = @sizeOf(@TypeOf(addr));
        if (std.c.getsockname(fd, @ptrCast(&addr), &sock_len) != 0) {
            self.status_val.store(@intFromEnum(Status.failed), .release);
            return error.GetSockNameFailed;
        }

        self.listen_fd = fd;
        self.bound_port = std.mem.bigToNative(u16, addr.port);
        self.stopping.store(false, .release);
        self.status_val.store(@intFromEnum(Status.running), .release);
        self.accept_thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
        return self.bound_port;
    }

    pub fn stop(self: *Server) void {
        self.stopping.store(true, .release);
        _ = self.dispatch.sessions.generation.fetchAdd(1, .acq_rel);
        self.dispatch.approvals.cancelAll();
        if (self.listen_fd >= 0) {
            _ = std.c.shutdown(self.listen_fd, std.c.SHUT.RDWR);
            _ = std.c.close(self.listen_fd);
            self.listen_fd = -1;
        }
        if (self.accept_thread) |t| {
            t.join();
            self.accept_thread = null;
        }
        // Wait briefly for in-flight HTTP worker threads to drain cleanly.
        var attempts: usize = 0;
        while (self.active_workers.load(.acquire) != 0 and attempts < 200) : (attempts += 1) {
            var req: std.c.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
            _ = std.c.nanosleep(&req, null);
        }
        self.bound_port = 0;
        self.status_val.store(@intFromEnum(Status.stopped), .release);
    }

    fn acceptLoop(self: *Server) void {
        while (!self.stopping.load(.acquire)) {
            var peer: std.c.sockaddr.in = undefined;
            var peer_len: std.c.socklen_t = @sizeOf(@TypeOf(peer));
            const client_fd = std.c.accept(self.listen_fd, @ptrCast(&peer), &peer_len);
            if (client_fd < 0) {
                if (self.stopping.load(.acquire)) break;
                const e = std.c.errno(client_fd);
                if (e == .INTR) continue;
                if (e == .BADF or e == .INVAL) break;
                var req: std.c.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
                _ = std.c.nanosleep(&req, null);
                continue;
            }
            // Enforce loopback peer address as defense in depth.
            const peer_ip = std.mem.bigToNative(u32, peer.addr);
            if (peer_ip != 0x7f000001) {
                _ = std.c.close(client_fd);
                continue;
            }
            _ = self.active_workers.fetchAdd(1, .acq_rel);
            const t = std.Thread.spawn(.{}, handleConnection, .{ self, client_fd }) catch {
                _ = self.active_workers.fetchSub(1, .acq_rel);
                _ = std.c.close(client_fd);
                continue;
            };
            t.detach();
        }
    }

    fn handleConnection(self: *Server, fd: std.c.fd_t) void {
        defer {
            _ = std.c.close(fd);
            _ = self.active_workers.fetchSub(1, .acq_rel);
        }
        var header_buf: [max_header_bytes]u8 = undefined;
        var req = readRequest(self.allocator, fd, &header_buf) catch |err| {
            const status_code: u16 = if (err == error.BodyTooLarge) 413 else 400;
            sendPlain(fd, status_code, "Bad Request", "{\"error\":\"invalid_http_request\"}");
            return;
        };
        defer req.deinit(self.allocator);

        // DNS Rebinding & CSRF protection.
        if (!validLoopbackHost(req.headers.host, self.bound_port)) {
            sendPlain(fd, 403, "Forbidden", "{\"error\":\"invalid_host\"}");
            return;
        }
        if (req.headers.origin) |origin| {
            if (!validLoopbackOrigin(origin, self.bound_port)) {
                sendPlain(fd, 403, "Forbidden", "{\"error\":\"forbidden_origin\"}");
                return;
            }
        }

        // Strict single endpoint /mcp (no legacy /sse or /messages).
        if (!std.mem.eql(u8, req.path, "/mcp")) {
            sendPlain(fd, 404, "Not Found", "{\"error\":\"not_found\"}");
            return;
        }

        if (!self.verifyBearer(req.headers.authorization)) {
            sendPlain(fd, 401, "Unauthorized", "{\"error\":\"unauthorized\"}");
            return;
        }

        if (std.mem.eql(u8, req.method, "POST")) {
            self.handlePost(fd, &req);
        } else if (std.mem.eql(u8, req.method, "GET")) {
            self.handleGetSse(fd, &req);
        } else if (std.mem.eql(u8, req.method, "DELETE")) {
            self.handleDelete(fd, &req);
        } else {
            sendPlain(fd, 405, "Method Not Allowed", "{\"error\":\"method_not_allowed\"}");
        }
    }

    fn handlePost(self: *Server, fd: std.c.fd_t, req: *const ParsedRequest) void {
        const wants_sse = if (req.headers.accept) |acc| containsIgnoreCase(acc, "text/event-stream") else false;
        const is_long = wants_sse and protocol.isLongRunningCall(req.body);

        if (is_long) {
            const Ctx = struct {
                server: *Server,
                sid: ?[]const u8,
                body: []const u8,
                done: std.atomic.Value(bool) = .init(false),
                outcome: ?protocol.HttpOutcome = null,
            };
            var state: Ctx = .{
                .server = self,
                .sid = req.headers.session_id,
                .body = req.body,
            };
            const worker = std.Thread.spawn(.{}, struct {
                fn run(c: *Ctx) void {
                    c.outcome = protocol.handleRequest(c.server.dispatch, c.sid, c.body) catch .{
                        .status = 500,
                        .body = null,
                    };
                    c.done.store(true, .release);
                }
            }.run, .{&state}) catch {
                sendPlain(fd, 500, "Internal Server Error", "{\"error\":\"dispatch_failed\"}");
                return;
            };
            var head_buf: [256]u8 = undefined;
            const head = if (req.headers.session_id) |sid|
                std.fmt.bufPrint(&head_buf, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\nMcp-Session-Id: {s}\r\n\r\n", .{sid}) catch return
            else
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n";
            if (!writeAll(fd, head)) {
                worker.join();
                if (state.outcome) |*o| o.deinit(self.allocator);
                return;
            }
            var waited_ms: u32 = 0;
            while (!state.done.load(.acquire)) {
                if (self.stopping.load(.acquire)) break;
                var ts: std.c.timespec = .{ .sec = 0, .nsec = 100 * std.time.ns_per_ms };
                _ = std.c.nanosleep(&ts, null);
                waited_ms += 100;
                if (waited_ms >= 5000) {
                    waited_ms = 0;
                    if (!writeAll(fd, ": keepalive\n\n")) break;
                }
            }
            worker.join();
            if (state.outcome) |*outcome| {
                defer outcome.deinit(self.allocator);
                if (outcome.body) |payload| {
                    _ = writeAll(fd, "event: message\ndata: ");
                    _ = writeAll(fd, payload);
                    _ = writeAll(fd, "\n\n");
                }
            }
            return;
        }

        var outcome = protocol.handleRequest(self.dispatch, req.headers.session_id, req.body) catch {
            sendPlain(fd, 500, "Internal Server Error", "{\"error\":\"internal_error\"}");
            return;
        };
        defer outcome.deinit(self.allocator);

        var header_out: [512]u8 = undefined;
        const status_text = statusPhrase(outcome.status);
        const body_slice = outcome.body orelse "";
        const head = if (outcome.session_id) |sid|
            std.fmt.bufPrint(&header_out, "HTTP/1.1 {d} {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nMcp-Session-Id: {s}\r\nConnection: close\r\n\r\n", .{ outcome.status, status_text, body_slice.len, sid }) catch return
        else
            std.fmt.bufPrint(&header_out, "HTTP/1.1 {d} {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ outcome.status, status_text, body_slice.len }) catch return;
        _ = writeAll(fd, head);
        if (body_slice.len != 0) _ = writeAll(fd, body_slice);
    }

    fn handleGetSse(self: *Server, fd: std.c.fd_t, req: *const ParsedRequest) void {
        const sid = req.headers.session_id orelse {
            sendPlain(fd, 400, "Bad Request", "{\"error\":\"missing_session_id\"}");
            return;
        };
        const now_ms = nowWallMs();
        if (self.dispatch.sessions.find(sid, now_ms) == null) {
            sendPlain(fd, 404, "Not Found", "{\"error\":\"session_not_found\"}");
            return;
        }
        const expected_gen = self.dispatch.sessions.generation.load(.acquire);
        var head_buf: [256]u8 = undefined;
        const head = std.fmt.bufPrint(&head_buf, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\nMcp-Session-Id: {s}\r\n\r\n: connected\n\n", .{sid}) catch return;
        if (!writeAll(fd, head)) return;

        var idle_ms: u32 = 0;
        while (!self.stopping.load(.acquire) and self.dispatch.sessions.generation.load(.acquire) == expected_gen) {
            var ts: std.c.timespec = .{ .sec = 0, .nsec = 200 * std.time.ns_per_ms };
            _ = std.c.nanosleep(&ts, null);
            idle_ms += 200;
            if (self.dispatch.sessions.find(sid, nowWallMs()) == null) break;
            if (idle_ms >= 15000) {
                idle_ms = 0;
                if (!writeAll(fd, ": keepalive\n\n")) break;
            }
        }
    }

    fn handleDelete(self: *Server, fd: std.c.fd_t, req: *const ParsedRequest) void {
        const sid = req.headers.session_id orelse {
            sendPlain(fd, 400, "Bad Request", "{\"error\":\"missing_session_id\"}");
            return;
        };
        if (self.dispatch.sessions.remove(sid, self.allocator)) |owned| {
            defer self.allocator.free(owned);
            const cfg = self.dispatch.get_config(self.dispatch.config_context);
            if (cfg.session_retention == .close_on_disconnect and owned.len != 0) {
                if (self.dispatch.backend.reclaim_sessions) |reclaim| {
                    reclaim(self.dispatch.backend.context, owned);
                }
            }
            sendPlain(fd, 200, "OK", "{\"terminated\":true}");
        } else {
            sendPlain(fd, 404, "Not Found", "{\"error\":\"session_not_found\"}");
        }
    }
};

fn validLoopbackHost(host_opt: ?[]const u8, bound_port: u16) bool {
    const host = host_opt orelse return false;
    var buf1: [32]u8 = undefined;
    var buf2: [32]u8 = undefined;
    const h1 = std.fmt.bufPrint(&buf1, "127.0.0.1:{d}", .{bound_port}) catch return false;
    const h2 = std.fmt.bufPrint(&buf2, "localhost:{d}", .{bound_port}) catch return false;
    return std.ascii.eqlIgnoreCase(host, h1) or std.ascii.eqlIgnoreCase(host, h2);
}

fn validLoopbackOrigin(origin: []const u8, bound_port: u16) bool {
    var buf1: [48]u8 = undefined;
    var buf2: [48]u8 = undefined;
    const o1 = std.fmt.bufPrint(&buf1, "http://127.0.0.1:{d}", .{bound_port}) catch return false;
    const o2 = std.fmt.bufPrint(&buf2, "http://localhost:{d}", .{bound_port}) catch return false;
    return std.ascii.eqlIgnoreCase(origin, o1) or std.ascii.eqlIgnoreCase(origin, o2);
}

fn readRequest(allocator: std.mem.Allocator, fd: std.c.fd_t, header_buf: []u8) !ParsedRequest {
    var total: usize = 0;
    const header_end = blk: while (total < header_buf.len) {
        const n = std.c.recv(fd, header_buf.ptr + total, header_buf.len - total, 0);
        if (n <= 0) return error.ConnectionClosed;
        total += @intCast(n);
        if (std.mem.indexOf(u8, header_buf[0..total], "\r\n\r\n")) |idx| break :blk idx;
    } else return error.HeadersTooLarge;

    const head = header_buf[0..header_end];
    const body_start = header_end + 4;
    const initial_body = header_buf[body_start..total];

    var lines = std.mem.splitSequence(u8, head, "\r\n");
    const req_line = lines.next() orelse return error.InvalidRequestLine;
    var parts = std.mem.splitScalar(u8, req_line, ' ');
    const method = parts.next() orelse return error.InvalidRequestLine;
    const target = parts.next() orelse return error.InvalidRequestLine;
    const path = if (std.mem.indexOfScalar(u8, target, '?')) |q| target[0..q] else target;

    var headers: HeaderMap = .{};
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "host")) {
            headers.host = val;
        } else if (std.ascii.eqlIgnoreCase(name, "origin")) {
            headers.origin = val;
        } else if (std.ascii.eqlIgnoreCase(name, "authorization")) {
            headers.authorization = val;
        } else if (std.ascii.eqlIgnoreCase(name, "mcp-session-id")) {
            headers.session_id = val;
        } else if (std.ascii.eqlIgnoreCase(name, "accept")) {
            headers.accept = val;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            headers.transfer_encoding = val;
        } else if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            headers.content_length = std.fmt.parseInt(usize, val, 10) catch return error.InvalidContentLength;
        }
    }

    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(allocator);

    if (headers.transfer_encoding) |te| if (containsIgnoreCase(te, "chunked")) {
        const raw = try decodeChunked(allocator, fd, initial_body);
        return .{ .method = method, .path = path, .headers = headers, .body = raw };
    };

    const content_len = headers.content_length orelse 0;
    if (content_len > max_body_bytes) return error.BodyTooLarge;
    try body.ensureTotalCapacity(allocator, content_len);
    const take_initial = @min(initial_body.len, content_len);
    body.appendSliceAssumeCapacity(initial_body[0..take_initial]);
    var buf: [8192]u8 = undefined;
    while (body.items.len < content_len) {
        const want = @min(buf.len, content_len - body.items.len);
        const n = std.c.recv(fd, &buf, want, 0);
        if (n <= 0) return error.UnexpectedEof;
        try body.appendSlice(allocator, buf[0..@intCast(n)]);
    }
    return .{ .method = method, .path = path, .headers = headers, .body = try body.toOwnedSlice(allocator) };
}

fn decodeChunked(allocator: std.mem.Allocator, fd: std.c.fd_t, initial: []const u8) ![]u8 {
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(allocator);
    try raw.appendSlice(allocator, initial);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var pos: usize = 0;
    var tmp: [4096]u8 = undefined;
    while (true) {
        while (std.mem.indexOfPos(u8, raw.items, pos, "\r\n") == null) {
            if (raw.items.len > max_body_bytes + 65536) return error.BodyTooLarge;
            const n = std.c.recv(fd, &tmp, tmp.len, 0);
            if (n <= 0) return error.UnexpectedEof;
            try raw.appendSlice(allocator, tmp[0..@intCast(n)]);
        }
        const line_end = std.mem.indexOfPos(u8, raw.items, pos, "\r\n").?;
        const size_line = raw.items[pos..line_end];
        const semi = std.mem.indexOfScalar(u8, size_line, ';') orelse size_line.len;
        const chunk_len = std.fmt.parseInt(usize, std.mem.trim(u8, size_line[0..semi], " \t"), 16) catch return error.InvalidChunkSize;
        pos = line_end + 2;
        if (chunk_len == 0) break;
        if (out.items.len + chunk_len > max_body_bytes) return error.BodyTooLarge;
        while (raw.items.len < pos + chunk_len + 2) {
            const n = std.c.recv(fd, &tmp, tmp.len, 0);
            if (n <= 0) return error.UnexpectedEof;
            try raw.appendSlice(allocator, tmp[0..@intCast(n)]);
        }
        try out.appendSlice(allocator, raw.items[pos .. pos + chunk_len]);
        pos += chunk_len + 2;
    }
    return out.toOwnedSlice(allocator);
}

fn writeAll(fd: std.c.fd_t, data: []const u8) bool {
    var sent: usize = 0;
    while (sent < data.len) {
        const n = std.c.send(fd, data.ptr + sent, data.len - sent, 0);
        if (n <= 0) return false;
        sent += @intCast(n);
    }
    return true;
}

fn sendPlain(fd: std.c.fd_t, code: u16, phrase: []const u8, body: []const u8) void {
    var buf: [256]u8 = undefined;
    const head = std.fmt.bufPrint(&buf, "HTTP/1.1 {d} {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ code, phrase, body.len }) catch return;
    _ = writeAll(fd, head);
    _ = writeAll(fd, body);
}

fn statusPhrase(code: u16) []const u8 {
    return switch (code) {
        200 => "OK",
        202 => "Accepted",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        413 => "Payload Too Large",
        429 => "Too Many Requests",
        500 => "Internal Server Error",
        503 => "Service Unavailable",
        else => "Error",
    };
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |i| {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

fn nowWallMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.REALTIME, &ts);
    return @as(i64, ts.sec) * std.time.ms_per_s + @divFloor(@as(i64, ts.nsec), std.time.ns_per_ms);
}
