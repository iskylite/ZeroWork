//! Human-readable node configuration export for sharing via clipboard.
//! Includes target node (hostname, IP/address, user, port, password) and any
//! configured jump hosts in connection order. Temporary secret buffers are
//! zeroed before release.
const std = @import("std");
const hosts = @import("hosts.zig");
const credentials = @import("credential_store.zig");
const envelopes = @import("connection_envelope.zig");
const bmc_model = @import("../plugins/bmc_ikvm/model.zig");
const identity = @import("../host/identity.zig");

pub fn canExportHost(host: hosts.HostConfig) bool {
    return host.isLegacy() or std.mem.eql(u8, host.protocolId(), bmc_model.protocol_id);
}

pub fn canExportProtocol(protocol_id: []const u8) bool {
    return std.mem.eql(u8, protocol_id, "ssh") or
        std.mem.eql(u8, protocol_id, "sftp") or
        std.mem.eql(u8, protocol_id, bmc_model.protocol_id);
}

pub fn formatHost(allocator: std.mem.Allocator, host: hosts.HostConfig, registry: *const hosts.Registry) ![]u8 {
    if (host.isLegacy()) return formatLegacyHost(allocator, host, registry);
    if (std.mem.eql(u8, host.protocolId(), bmc_model.protocol_id)) {
        return formatBmc(allocator, host.name, host.plugin_payload orelse return error.InvalidPayload, registry);
    }
    return error.UnsupportedProtocol;
}

pub fn formatEnvelope(allocator: std.mem.Allocator, envelope: envelopes.Envelope, registry: *const hosts.Registry) ![]u8 {
    if (std.mem.eql(u8, envelope.protocol_id, "ssh") or std.mem.eql(u8, envelope.protocol_id, "sftp")) {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        const host = try envelopes.decodeLegacy(arena.allocator(), envelope);
        return formatLegacyHost(allocator, host, registry);
    }
    if (std.mem.eql(u8, envelope.protocol_id, bmc_model.protocol_id)) {
        return formatBmc(allocator, envelope.name, envelope.payload, registry);
    }
    return error.UnsupportedProtocol;
}

fn formatLegacyHost(allocator: std.mem.Allocator, host: hosts.HostConfig, registry: *const hosts.Registry) ![]u8 {
    const hop_count = if (host.route.len != 0) host.route.len else host.jump_chain.len;
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer zeroAndDeinit(&out);
    const writer = &out.writer;

    if (hop_count > 0) try writer.writeAll("【目标主机】\n");
    try writeLegacyNode(allocator, writer, host);

    if (host.route.len != 0) {
        for (host.route, 0..) |hop_id, index| {
            try writer.writeAll("\n\n");
            try writeJumpHeader(writer, index, hop_count);
            if (registry.indexOf(hop_id)) |hop_index| {
                try writeLegacyNode(allocator, writer, registry.hosts[hop_index]);
            } else {
                const fallback_name = if (index < host.jump_chain.len and host.jump_chain[index].len != 0)
                    host.jump_chain[index]
                else
                    "未知跳板机";
                try writer.print("主机名: {s}（已删除，配置缺失）", .{fallback_name});
            }
        }
    } else if (host.jump_chain.len != 0) {
        for (host.jump_chain, 0..) |hop_name, index| {
            try writer.writeAll("\n\n");
            try writeJumpHeader(writer, index, hop_count);
            if (findHostByName(registry, hop_name)) |hop| {
                try writeLegacyNode(allocator, writer, hop);
            } else {
                const display = if (hop_name.len != 0) hop_name else "未知跳板机";
                try writer.print("主机名: {s}（未找到对应配置）", .{display});
            }
        }
    }

    return out.toOwnedSlice();
}

fn formatBmc(allocator: std.mem.Allocator, name: []const u8, payload_bytes: []const u8, registry: *const hosts.Registry) ![]u8 {
    var parsed = try bmc_model.parse(allocator, payload_bytes);
    defer parsed.deinit();
    const payload = parsed.value();
    const hops: []const bmc_model.Hop = switch (payload.access) {
        .direct => &.{},
        .ssh_route => |route| route.hops,
    };

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer zeroAndDeinit(&out);
    const writer = &out.writer;

    if (hops.len > 0) try writer.writeAll("【目标主机】\n");
    var owned_secret: ?[]u8 = null;
    defer if (owned_secret) |secret| {
        std.crypto.secureZero(u8, secret);
        allocator.free(secret);
    };
    if (payload.credential_ref) |ref| {
        owned_secret = try credentials.getIfPresent(allocator, ref);
    }
    const password_text = if (owned_secret) |secret| (if (secret.len != 0) secret else "未保存") else "未保存";
    try writer.print(
        "主机名: {s}\nIP地址: {s}\n用户: {s}\n端口: {d}\n密码: {s}",
        .{ name, payload.endpoint.host, payload.username, payload.endpoint.https_port, password_text },
    );

    for (hops, 0..) |hop, index| {
        try writer.writeAll("\n\n");
        try writeJumpHeader(writer, index, hops.len);
        const id: identity.ConnectionId = @fromBackingInt(hop.asset_id);
        if (registry.indexOf(id)) |hop_index| {
            try writeLegacyNode(allocator, writer, registry.hosts[hop_index]);
        } else {
            try writer.writeAll("主机名: 未知跳板机（已删除，配置缺失）");
        }
    }

    return out.toOwnedSlice();
}

fn writeJumpHeader(writer: *std.Io.Writer, index: usize, total: usize) !void {
    if (total == 1) {
        try writer.writeAll("【跳板机】\n");
    } else {
        try writer.print("【跳板机 {d}】\n", .{index + 1});
    }
}

fn writeLegacyNode(allocator: std.mem.Allocator, writer: *std.Io.Writer, host: hosts.HostConfig) !void {
    var owned_secret: ?[]u8 = null;
    defer if (owned_secret) |secret| {
        std.crypto.secureZero(u8, secret);
        allocator.free(secret);
    };
    const password_text: []const u8 = blk: {
        if (host.password) |plain| {
            if (plain.len != 0) break :blk plain;
        }
        if (host.password_ref) |ref| {
            owned_secret = try credentials.getIfPresent(allocator, ref);
            if (owned_secret) |secret| {
                if (secret.len != 0) break :blk secret;
            }
        }
        break :blk switch (host.auth_mode) {
            .private_key => "未保存（私钥认证）",
            .agent => "未保存（SSH Agent 认证）",
            .password => "未保存",
        };
    };

    try writer.print(
        "主机名: {s}\nIP地址: {s}\n用户: {s}\n端口: {d}\n密码: {s}",
        .{ host.name, host.host, host.user, host.port, password_text },
    );
}

fn findHostByName(registry: *const hosts.Registry, name: []const u8) ?hosts.HostConfig {
    for (registry.hosts) |candidate| {
        if (candidate.isLegacy() and std.mem.eql(u8, candidate.name, name)) return candidate;
    }
    return null;
}

fn zeroAndDeinit(out: *std.Io.Writer.Allocating) void {
    const written = out.written();
    if (written.len != 0) std.crypto.secureZero(u8, written);
    out.deinit();
}

test "node_export: direct SSH host formats readable fields including resolved password" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tx = try credentials.Transaction.init();
    defer tx.deinit();
    var password: ?[]const u8 = "S3cr3t!Pass";
    var password_ref: ?[]const u8 = null;
    try tx.stageHost(io, a, &password, &password_ref, null);
    tx.commit();
    defer if (password_ref) |ref| a.free(ref);

    var registry: hosts.Registry = .{ .arena = .init(a), .hosts = &.{} };
    defer registry.deinit();
    const owner = try registry.add(.{
        .name = "prod-web-01",
        .host = "10.0.1.20",
        .user = "root",
        .port = 2222,
        .auth_mode = .password,
        .password_ref = password_ref,
    });

    const text = try formatHost(a, try registry.get(owner), &registry);
    defer {
        std.crypto.secureZero(u8, text);
        a.free(text);
    }
    try std.testing.expectEqualStrings(
        \\主机名: prod-web-01
        \\IP地址: 10.0.1.20
        \\用户: root
        \\端口: 2222
        \\密码: S3cr3t!Pass
    , text);
}

test "node_export: SSH host with single and multiple jump hosts formats target and jumps in order" {
    const a = std.testing.allocator;
    var registry: hosts.Registry = .{ .arena = .init(a), .hosts = &.{} };
    defer registry.deinit();
    const hop1 = try registry.add(.{
        .name = "bastion-01",
        .host = "203.0.113.10",
        .user = "ops",
        .port = 2200,
        .auth_mode = .password,
        .password = "jump-pass-1",
    });
    const hop2 = try registry.add(.{
        .name = "bastion-02",
        .host = "10.0.1.5",
        .user = "relay",
        .port = 22,
        .auth_mode = .private_key,
        .identity_file = "~/.ssh/id_ed25519",
    });
    const single_target = try registry.add(.{
        .name = "prod-db-01",
        .host = "10.0.2.50",
        .user = "ubuntu",
        .port = 22,
        .auth_mode = .password,
        .password = "db-pass",
        .route = &.{hop1.id},
    });
    const multi_target = try registry.add(.{
        .name = "inner-db-02",
        .host = "172.16.0.10",
        .user = "dba",
        .port = 5432,
        .auth_mode = .agent,
        .route = &.{ hop1.id, hop2.id },
    });

    const single_text = try formatHost(a, try registry.get(single_target), &registry);
    defer {
        std.crypto.secureZero(u8, single_text);
        a.free(single_text);
    }
    try std.testing.expectEqualStrings(
        \\【目标主机】
        \\主机名: prod-db-01
        \\IP地址: 10.0.2.50
        \\用户: ubuntu
        \\端口: 22
        \\密码: db-pass
        \\
        \\【跳板机】
        \\主机名: bastion-01
        \\IP地址: 203.0.113.10
        \\用户: ops
        \\端口: 2200
        \\密码: jump-pass-1
    , single_text);

    const multi_text = try formatHost(a, try registry.get(multi_target), &registry);
    defer {
        std.crypto.secureZero(u8, multi_text);
        a.free(multi_text);
    }
    try std.testing.expectEqualStrings(
        \\【目标主机】
        \\主机名: inner-db-02
        \\IP地址: 172.16.0.10
        \\用户: dba
        \\端口: 5432
        \\密码: 未保存（SSH Agent 认证）
        \\
        \\【跳板机 1】
        \\主机名: bastion-01
        \\IP地址: 203.0.113.10
        \\用户: ops
        \\端口: 2200
        \\密码: jump-pass-1
        \\
        \\【跳板机 2】
        \\主机名: bastion-02
        \\IP地址: 10.0.1.5
        \\用户: relay
        \\端口: 22
        \\密码: 未保存（私钥认证）
    , multi_text);
}

test "node_export: missing jump host falls back gracefully and BMC hosts export endpoint and route" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tx = try credentials.Transaction.init();
    defer tx.deinit();
    var bmc_pass: ?[]const u8 = "bmc-secret";
    var bmc_ref: ?[]const u8 = null;
    try tx.stageHost(io, a, &bmc_pass, &bmc_ref, null);
    tx.commit();
    defer if (bmc_ref) |ref| a.free(ref);

    var registry: hosts.Registry = .{ .arena = .init(a), .hosts = &.{} };
    defer registry.deinit();
    const hop = try registry.add(.{
        .name = "oob-jump",
        .host = "198.51.100.8",
        .user = "admin",
        .port = 22,
        .auth_mode = .password,
        .password = "oob-pass",
    });

    const missing_jump_host: hosts.HostConfig = .{
        .name = "orphan-node",
        .host = "10.9.0.1",
        .user = "root",
        .port = 22,
        .auth_mode = .password,
        .route = &.{@fromBackingInt(999)},
        .jump_chain = &.{"deleted-bastion"},
    };
    const orphan_text = try formatHost(a, missing_jump_host, &registry);
    defer a.free(orphan_text);
    try std.testing.expectEqualStrings(
        \\【目标主机】
        \\主机名: orphan-node
        \\IP地址: 10.9.0.1
        \\用户: root
        \\端口: 22
        \\密码: 未保存
        \\
        \\【跳板机】
        \\主机名: deleted-bastion（已删除，配置缺失）
    , orphan_text);

    const payload = try std.fmt.allocPrint(a, "{{\"endpoint\":{{\"host\":\"10.20.30.40\",\"https_port\":8443}},\"username\":\"bmcadmin\",\"credential_ref\":\"{s}\",\"access\":{{\"ssh_route\":{{\"hops\":[{{\"asset_id\":{d}}}]}}}}}}", .{ bmc_ref.?, @backingInt(hop.id) });
    defer a.free(payload);
    const bmc_host: hosts.HostConfig = .{
        .name = "rack-01-bmc",
        .host = "",
        .user = "",
        .protocol_id = bmc_model.protocol_id,
        .plugin_payload = payload,
    };
    try std.testing.expect(canExportHost(bmc_host));
    try std.testing.expect(!canExportHost(.{ .name = "portal", .host = "", .user = "", .protocol_id = "web", .plugin_payload = "{}" }));

    const bmc_text = try formatHost(a, bmc_host, &registry);
    defer {
        std.crypto.secureZero(u8, bmc_text);
        a.free(bmc_text);
    }
    try std.testing.expectEqualStrings(
        \\【目标主机】
        \\主机名: rack-01-bmc
        \\IP地址: 10.20.30.40
        \\用户: bmcadmin
        \\端口: 8443
        \\密码: bmc-secret
        \\
        \\【跳板机】
        \\主机名: oob-jump
        \\IP地址: 198.51.100.8
        \\用户: admin
        \\端口: 22
        \\密码: oob-pass
    , bmc_text);

    const envelope_text = try formatEnvelope(a, .{
        .protocol_id = bmc_model.protocol_id,
        .name = "rack-01-bmc",
        .payload = payload,
    }, &registry);
    defer {
        std.crypto.secureZero(u8, envelope_text);
        a.free(envelope_text);
    }
    try std.testing.expectEqualStrings(bmc_text, envelope_text);
}

test "node_export: credential access denial propagates instead of silently masking password" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var memory: credentials.MemoryBackend = .{};
    defer memory.deinit();
    const previous = credentials.useBackendForTesting(memory.backend());
    defer credentials.restoreBackendForTesting(previous);

    var tx = try credentials.Transaction.init();
    defer tx.deinit();
    var password: ?[]const u8 = "secret";
    var password_ref: ?[]const u8 = null;
    try tx.stageHost(io, a, &password, &password_ref, null);
    tx.commit();
    defer if (password_ref) |ref| a.free(ref);

    memory.denied = true;
    var registry: hosts.Registry = .{ .arena = .init(a), .hosts = &.{} };
    defer registry.deinit();
    const host: hosts.HostConfig = .{
        .name = "locked-host",
        .host = "10.0.0.5",
        .user = "root",
        .port = 22,
        .auth_mode = .password,
        .password_ref = password_ref,
    };
    try std.testing.expectError(error.CredentialDenied, formatHost(a, host, &registry));
}
