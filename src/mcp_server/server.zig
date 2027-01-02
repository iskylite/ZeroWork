//! Top-level facade for ZeroWork's external 127.0.0.1 Streamable HTTP MCP server.
const std = @import("std");
const config = @import("../config/config.zig");
const UnfairMutex = @import("../host/unfair_mutex.zig").UnfairMutex;

pub const discovery = @import("discovery.zig");
pub const audit = @import("audit.zig");
pub const cli = @import("cli.zig");
pub const approval = @import("approval.zig");
pub const session = @import("session.zig");
pub const protocol = @import("protocol.zig");
pub const http = @import("http.zig");

pub fn generateToken() [64]u8 {
    var raw: [32]u8 = undefined;
    std.c.arc4random_buf(&raw, raw.len);
    return std.fmt.bytesToHex(raw, .lower);
}

pub fn formatClientConfigJson(allocator: std.mem.Allocator, port: u16, token: []const u8) ![]u8 {
    const endpoint = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/mcp", .{port});
    defer allocator.free(endpoint);
    const auth = try std.fmt.allocPrint(allocator, "Bearer {s}", .{token});
    defer allocator.free(auth);
    return std.json.Stringify.valueAlloc(allocator, .{
        .mcpServers = .{
            .zerowork = .{
                .type = "streamable-http",
                .url = endpoint,
                .headers = .{
                    .Authorization = auth,
                },
            },
        },
    }, .{ .whitespace = .indent_2 });
}

fn nowWallMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.REALTIME, &ts);
    return @as(i64, ts.sec) * std.time.ms_per_s + @divFloor(@as(i64, ts.nsec), std.time.ns_per_ms);
}

pub const Manager = struct {
    allocator: std.mem.Allocator,
    cfg_mutex: UnfairMutex = .{},
    cfg: config.McpServer = .{},
    sessions: session.Registry,
    approvals: approval.Queue,
    audit_log: audit.Log = .{},
    http_server: ?http.Server = null,
    discovery_path: ?[]u8 = null,
    started_at_ms: i64 = 0,
    last_error: [128]u8 = @splat(0),
    last_error_len: usize = 0,
    cli_overrides: cli.Overrides = .{},

    pub fn init(allocator: std.mem.Allocator) !*Manager {
        const self = try allocator.create(Manager);
        self.* = .{
            .allocator = allocator,
            .sessions = session.Registry.init(allocator),
            .approvals = approval.Queue.init(allocator),
        };
        return self;
    }

    pub fn deinit(self: *Manager) void {
        self.stop();
        if (self.discovery_path) |p| self.allocator.free(p);
        self.approvals.deinit();
        self.sessions.deinit();
        self.allocator.destroy(self);
    }

    pub fn getConfig(raw: *anyopaque) config.McpServer {
        const self: *Manager = @ptrCast(@alignCast(raw));
        self.cfg_mutex.lock();
        defer self.cfg_mutex.unlock();
        var effective = self.cfg;
        if (self.cli_overrides.readonly) effective.approval_mode = .readonly;
        if (self.cli_overrides.port) |p| effective.port = p;
        return effective;
    }

    pub fn applyConfig(self: *Manager, next: config.McpServer) void {
        self.cfg_mutex.lock();
        self.cfg = next;
        self.cfg_mutex.unlock();
        self.sessions.max_sessions.store(next.max_concurrent_sessions, .release);
        self.audit_log.enabled.store(next.audit_log_enabled, .release);
    }

    pub fn setDiscoveryPath(self: *Manager, path: []const u8) !void {
        if (self.discovery_path) |old| self.allocator.free(old);
        self.discovery_path = try self.allocator.dupe(u8, path);
    }

    pub fn setError(self: *Manager, msg: []const u8) void {
        const n = @min(msg.len, self.last_error.len);
        @memcpy(self.last_error[0..n], msg[0..n]);
        self.last_error_len = n;
    }

    pub fn lastError(self: *const Manager) []const u8 {
        return self.last_error[0..self.last_error_len];
    }

    pub fn start(self: *Manager, backend: protocol.Backend, token: []const u8) !u16 {
        if (self.http_server != null) return self.http_server.?.port();
        const effective = getConfig(self);
        self.sessions.max_sessions.store(effective.max_concurrent_sessions, .release);
        self.audit_log.enabled.store(effective.audit_log_enabled, .release);
        self.sessions.paused.store(false, .release);

        self.http_server = http.Server.init(self.allocator, .{
            .allocator = self.allocator,
            .sessions = &self.sessions,
            .approvals = &self.approvals,
            .audit_log = &self.audit_log,
            .backend = backend,
            .get_config = getConfig,
            .config_context = self,
        });
        errdefer self.http_server = null;
        try self.http_server.?.setToken(token);
        const bound_port = self.http_server.?.start(effective.port) catch |err| {
            self.setError(if (err == error.BindFailed) "端口已被占用，无法绑定 127.0.0.1" else @errorName(err));
            return err;
        };
        self.started_at_ms = nowWallMs();
        self.last_error_len = 0;
        if (self.discovery_path) |path| {
            discovery.writeAtomic(self.allocator, path, bound_port, self.started_at_ms) catch {};
        }
        return bound_port;
    }

    pub fn stop(self: *Manager) void {
        if (self.http_server) |*server| {
            server.stop();
            self.http_server = null;
        }
        if (self.discovery_path) |path| {
            discovery.remove(self.allocator, path);
        }
    }

    pub fn rotateToken(self: *Manager, new_token: []const u8) ![]@import("../host/identity.zig").SessionHandle {
        self.approvals.cancelAll();
        const owned = try self.sessions.disconnectAll(self.allocator);
        if (self.http_server) |*server| {
            try server.setToken(new_token);
        }
        return owned;
    }

    pub fn togglePause(self: *Manager) bool {
        const prev = self.sessions.paused.load(.acquire);
        const next = !prev;
        self.sessions.paused.store(next, .release);
        if (next) {
            self.approvals.cancelAll();
            _ = self.sessions.generation.fetchAdd(1, .acq_rel);
        }
        return next;
    }

    pub fn status(self: *const Manager) http.Status {
        if (self.http_server) |*s| return s.status();
        return if (self.last_error_len != 0) .port_conflict else .stopped;
    }

    pub fn boundPort(self: *const Manager) u16 {
        if (self.http_server) |*s| return s.port();
        return 0;
    }
};
