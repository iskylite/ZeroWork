//! V0.8.1 Agent Local Sandbox policy seam.
//! Centralizes defaults, denial reasons, executable identity fingerprinting,
//! and HTTP MCP endpoint/IP address classification before dispatch.
const std = @import("std");

pub const WorkspaceAccess = enum { read_only, review_changes };
pub const ProcessNetwork = enum { deny };
pub const StdioMcpMode = enum { require_sandbox, legacy_unisolated };
pub const HttpMcpMode = enum { review_payload, allow_verified };
pub const AddressClass = enum { public, approved_private, explicit_loopback };

pub const SandboxConfig = struct {
    local_commands: bool = false,
    default_workspace_access: WorkspaceAccess = .read_only,
    process_network: ProcessNetwork = .deny,
    stdio_mcp: StdioMcpMode = .require_sandbox,
    http_mcp: HttpMcpMode = .review_payload,
    max_parallel_runners: u32 = 2,
    command_timeout_sec: u32 = 120,
    max_working_copy_mib: u32 = 512,
    max_output_mib: u32 = 8,

    pub fn validate(self: SandboxConfig) !void {
        if (self.max_parallel_runners == 0 or self.max_parallel_runners > 16) return error.InvalidSandboxConfig;
        if (self.command_timeout_sec == 0 or self.command_timeout_sec > 3600) return error.InvalidSandboxConfig;
        if (self.max_working_copy_mib == 0 or self.max_working_copy_mib > 16384) return error.InvalidSandboxConfig;
        if (self.max_output_mib == 0 or self.max_output_mib > 256) return error.InvalidSandboxConfig;
    }
};

pub const DenialReason = enum {
    sandbox_unavailable,
    workspace_scope_denied,
    workspace_changed,
    policy_changed,
    mcp_program_changed,
    mcp_endpoint_denied,
    mcp_payload_review_required,
    workspace_write_conflict,
    mcp_delivery_unknown,

    pub fn userMessage(self: DenialReason) []const u8 {
        return switch (self) {
            .sandbox_unavailable => "本机隔离不可用，未启动命令或 MCP",
            .workspace_scope_denied => "这项操作不在获准的本地范围内",
            .workspace_changed => "工作区位置已变化，请重新发起",
            .policy_changed => "权限策略已变化，旧批准已失效，请重新发起",
            .mcp_program_changed => "本机 MCP 程序已变化，请重新确认",
            .mcp_endpoint_denied => "不允许连接该地址，未发送业务内容和凭据",
            .mcp_payload_review_required => "此请求会向该 MCP 发送以下数据，确认前不会发出",
            .workspace_write_conflict => "原文件已变化，未覆盖",
            .mcp_delivery_unknown => "请求已交给服务，但无法确认结果，不自动重放",
        };
    }
};

pub const ProgramFingerprint = struct {
    device: u64,
    inode: u64,
    size: u64,
    sha256: [32]u8,

    pub fn eql(self: ProgramFingerprint, other: ProgramFingerprint) bool {
        return self.device == other.device and
            self.inode == other.inode and
            self.size == other.size and
            std.mem.eql(u8, &self.sha256, &other.sha256);
    }

    pub fn capture(io: std.Io, absolute_path: []const u8) !ProgramFingerprint {
        if (!std.fs.path.isAbsolute(absolute_path)) return error.InvalidMcpProgram;
        const file = try std.Io.Dir.openFileAbsolute(io, absolute_path, .{});
        defer file.close(io);
        return captureFromFd(file.handle);
    }

    pub fn capturePosix(absolute_path: []const u8) !ProgramFingerprint {
        if (!std.fs.path.isAbsolute(absolute_path)) return error.InvalidMcpProgram;
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (absolute_path.len >= path_buf.len) return error.InvalidMcpProgram;
        @memcpy(path_buf[0..absolute_path.len], absolute_path);
        path_buf[absolute_path.len] = 0;
        const path_z: [*:0]const u8 = @ptrCast(&path_buf);
        const fd = std.c.open(path_z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
        if (fd < 0) return error.McpProgramUnavailable;
        defer _ = std.c.close(fd);
        return captureFromFd(fd);
    }

    fn captureFromFd(fd: std.c.fd_t) !ProgramFingerprint {
        var st: std.c.Stat = undefined;
        if (std.c.fstat(fd, &st) != 0) return error.McpProgramUnavailable;
        if ((st.mode & std.c.S.IFMT) != std.c.S.IFREG) return error.InvalidMcpProgram;
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        var buf: [16 * 1024]u8 = undefined;
        while (true) {
            const n = std.c.read(fd, &buf, buf.len);
            if (n < 0) return error.McpProgramUnavailable;
            if (n == 0) break;
            hasher.update(buf[0..@intCast(n)]);
        }
        var digest: [32]u8 = undefined;
        hasher.final(&digest);
        return .{
            .device = @intCast(st.dev),
            .inode = @intCast(st.ino),
            .size = @intCast(st.size),
            .sha256 = digest,
        };
    }
};

pub const IpKind = enum {
    public,
    private,
    loopback,
    blocked_reserved,
};

pub fn classifyIpv4(octets: [4]u8) IpKind {
    const a = octets[0];
    const b = octets[1];
    // Unspecified / current network
    if (a == 0) return .blocked_reserved;
    // Loopback: 127.0.0.0/8
    if (a == 127) return .loopback;
    // Link-local / cloud metadata: 169.254.0.0/16
    if (a == 169 and b == 254) return .blocked_reserved;
    // Carrier-grade NAT: 100.64.0.0/10
    if (a == 100 and b >= 64 and b <= 127) return .blocked_reserved;
    // Multicast / reserved: 224.0.0.0/4, 240.0.0.0/4
    if (a >= 224) return .blocked_reserved;
    // RFC 1918 private
    if (a == 10) return .private;
    if (a == 172 and b >= 16 and b <= 31) return .private;
    if (a == 192 and b == 168) return .private;
    return .public;
}

pub fn classifyIpv6(bytes: [16]u8) IpKind {
    // Unspecified ::/128
    var all_zero = true;
    for (bytes) |byte| {
        if (byte != 0) {
            all_zero = false;
            break;
        }
    }
    if (all_zero) return .blocked_reserved;
    // Loopback ::1/128
    var is_loopback = true;
    for (bytes[0..15]) |byte| {
        if (byte != 0) {
            is_loopback = false;
            break;
        }
    }
    if (is_loopback and bytes[15] == 1) return .loopback;
    // IPv4-mapped ::ffff:a.b.c.d
    var is_v4_mapped = bytes[10] == 0xff and bytes[11] == 0xff;
    if (is_v4_mapped) {
        for (bytes[0..10]) |byte| {
            if (byte != 0) {
                is_v4_mapped = false;
                break;
            }
        }
        if (is_v4_mapped) return classifyIpv4(bytes[12..16].*);
    }
    // Multicast ff00::/8
    if (bytes[0] == 0xff) return .blocked_reserved;
    // Link-local fe80::/10
    if (bytes[0] == 0xfe and (bytes[1] & 0xc0) == 0x80) return .blocked_reserved;
    // Unique local fc00::/7
    if ((bytes[0] & 0xfe) == 0xfc) return .private;
    return .public;
}

pub fn ipKindAllowed(kind: IpKind, allowed: AddressClass) bool {
    return switch (kind) {
        .public => true,
        .private => allowed == .approved_private,
        .loopback => allowed == .explicit_loopback,
        .blocked_reserved => false,
    };
}

pub fn isLoopbackHost(hostname: []const u8) bool {
    return std.ascii.eqlIgnoreCase(hostname, "localhost") or
        std.mem.eql(u8, hostname, "127.0.0.1") or
        std.mem.eql(u8, hostname, "[::1]") or
        std.mem.eql(u8, hostname, "::1");
}

fn parseIpv4Literal(host: []const u8) ?[4]u8 {
    var octets: [4]u8 = undefined;
    var iter = std.mem.splitScalar(u8, host, '.');
    var i: usize = 0;
    while (iter.next()) |part| : (i += 1) {
        if (i >= 4 or part.len == 0 or part.len > 3) return null;
        octets[i] = std.fmt.parseInt(u8, part, 10) catch return null;
    }
    if (i != 4) return null;
    return octets;
}

fn parseIpv6Literal(host: []const u8) ?[16]u8 {
    if (std.mem.indexOfScalar(u8, host, ':') == null) return null;
    const addr = std.Io.net.Ip6Address.parse(host, 0) catch return null;
    return addr.bytes;
}

pub fn validateEndpointUrl(endpoint: []const u8, allowed: AddressClass) !void {
    const uri = std.Uri.parse(endpoint) catch return error.McpEndpointDenied;
    if (uri.user != null or uri.password != null or uri.fragment != null) return error.McpEndpointDenied;
    const host_component = uri.host orelse return error.McpEndpointDenied;
    const raw_host = host_component.percent_encoded;
    const is_loopback = isLoopbackHost(raw_host);
    if (is_loopback and allowed != .explicit_loopback) return error.McpEndpointDenied;
    const is_https = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    const is_http = std.ascii.eqlIgnoreCase(uri.scheme, "http");
    if (!is_https and !(is_http and is_loopback)) return error.McpEndpointDenied;

    const bare_host = if (raw_host.len >= 2 and raw_host[0] == '[' and raw_host[raw_host.len - 1] == ']')
        raw_host[1 .. raw_host.len - 1]
    else
        raw_host;
    if (parseIpv4Literal(bare_host)) |octets| {
        const kind = classifyIpv4(octets);
        if (!ipKindAllowed(kind, allowed)) return error.McpEndpointDenied;
    } else if (parseIpv6Literal(bare_host)) |bytes| {
        const kind = classifyIpv6(bytes);
        if (!ipKindAllowed(kind, allowed)) return error.McpEndpointDenied;
    }
}

test "local sandbox config defaults and validation" {
    const cfg: SandboxConfig = .{};
    try std.testing.expect(!cfg.local_commands);
    try std.testing.expectEqual(WorkspaceAccess.read_only, cfg.default_workspace_access);
    try std.testing.expectEqual(StdioMcpMode.require_sandbox, cfg.stdio_mcp);
    try std.testing.expectEqual(HttpMcpMode.review_payload, cfg.http_mcp);
    try cfg.validate();

    var bad = cfg;
    bad.max_parallel_runners = 0;
    try std.testing.expectError(error.InvalidSandboxConfig, bad.validate());
}

test "denial reason messages are non-empty" {
    for (std.enums.values(DenialReason)) |reason| {
        try std.testing.expect(reason.userMessage().len > 0);
    }
}

test "ipv4 and ipv6 classification blocks metadata, reserved, and honors address class" {
    try std.testing.expectEqual(IpKind.blocked_reserved, classifyIpv4(.{ 169, 254, 169, 254 }));
    try std.testing.expectEqual(IpKind.blocked_reserved, classifyIpv4(.{ 0, 0, 0, 0 }));
    try std.testing.expectEqual(IpKind.blocked_reserved, classifyIpv4(.{ 100, 64, 0, 1 }));
    try std.testing.expectEqual(IpKind.blocked_reserved, classifyIpv4(.{ 224, 0, 0, 1 }));
    try std.testing.expectEqual(IpKind.private, classifyIpv4(.{ 10, 0, 0, 1 }));
    try std.testing.expectEqual(IpKind.private, classifyIpv4(.{ 172, 16, 5, 4 }));
    try std.testing.expectEqual(IpKind.private, classifyIpv4(.{ 192, 168, 1, 10 }));
    try std.testing.expectEqual(IpKind.loopback, classifyIpv4(.{ 127, 0, 0, 1 }));
    try std.testing.expectEqual(IpKind.public, classifyIpv4(.{ 93, 184, 216, 34 }));

    // IPv6 ::1, ::, fe80::1, fc00::1, ::ffff:169.254.169.254
    try std.testing.expectEqual(IpKind.blocked_reserved, classifyIpv6(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }));
    try std.testing.expectEqual(IpKind.loopback, classifyIpv6(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }));
    try std.testing.expectEqual(IpKind.blocked_reserved, classifyIpv6(.{ 0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }));
    try std.testing.expectEqual(IpKind.private, classifyIpv6(.{ 0xfc, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }));
    try std.testing.expectEqual(IpKind.blocked_reserved, classifyIpv6(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 169, 254, 169, 254 }));
    try std.testing.expectEqual(IpKind.loopback, classifyIpv6(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 127, 0, 0, 1 }));

    try std.testing.expect(!ipKindAllowed(.blocked_reserved, .public));
    try std.testing.expect(!ipKindAllowed(.blocked_reserved, .approved_private));
    try std.testing.expect(!ipKindAllowed(.blocked_reserved, .explicit_loopback));
    try std.testing.expect(!ipKindAllowed(.private, .public));
    try std.testing.expect(ipKindAllowed(.private, .approved_private));
    try std.testing.expect(!ipKindAllowed(.loopback, .public));
    try std.testing.expect(ipKindAllowed(.loopback, .explicit_loopback));
}

test "endpoint url validation enforces scheme and address class" {
    try validateEndpointUrl("https://mcp.example.com/tools", .public);
    try std.testing.expectError(error.McpEndpointDenied, validateEndpointUrl("https://169.254.169.254/latest/meta-data", .public));
    try std.testing.expectError(error.McpEndpointDenied, validateEndpointUrl("https://10.0.0.5/mcp", .public));
    try validateEndpointUrl("https://10.0.0.5/mcp", .approved_private);
    try std.testing.expectError(error.McpEndpointDenied, validateEndpointUrl("http://mcp.example.com/tools", .public));
    try validateEndpointUrl("http://127.0.0.1:8080/mcp", .explicit_loopback);
    try std.testing.expectError(error.McpEndpointDenied, validateEndpointUrl("http://127.0.0.1:8080/mcp", .public));
    try std.testing.expectError(error.McpEndpointDenied, validateEndpointUrl("https://[::1]:8443/mcp", .public));
    try validateEndpointUrl("https://[::1]:8443/mcp", .explicit_loopback);
    try std.testing.expectError(error.McpEndpointDenied, validateEndpointUrl("https://[fe80::1]/mcp", .approved_private));
    try std.testing.expectError(error.McpEndpointDenied, validateEndpointUrl("https://[fc00::1]/mcp", .public));
    try validateEndpointUrl("https://[fc00::1]/mcp", .approved_private);
    try std.testing.expectError(error.McpEndpointDenied, validateEndpointUrl("https://[::ffff:169.254.169.254]/latest/meta-data", .approved_private));
}

test "program fingerprint detects binary replacement" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "tool", .data = "v1-binary" });
    const path = try tmp.dir.realPathFileAlloc(io, "tool", a);
    defer a.free(path);
    const first = try ProgramFingerprint.capture(io, path);
    const second = try ProgramFingerprint.capturePosix(path);
    try std.testing.expect(first.eql(second));
    try tmp.dir.writeFile(io, .{ .sub_path = "tool", .data = "v2-binary" });
    const replaced = try ProgramFingerprint.capturePosix(path);
    try std.testing.expect(!first.eql(replaced));
}
