//! MCP Streamable HTTP JSON-RPC 2.0 protocol engine and full-mode tool catalog.
//! Reuses ZeroWork's exact local tool definitions, schemas, and semantics while
//! strictly excluding management tools (host/group/credential/note deletion/power)
//! and web browser interaction tools.
const std = @import("std");
const config = @import("../config/config.zig");
const discovery = @import("discovery.zig");
const audit = @import("audit.zig");
const session_mod = @import("session.zig");
const approval_mod = @import("approval.zig");

const host_catalog = @import("../ai/host_catalog.zig");
const host_queries = @import("../ai/host_queries.zig");
const host_lifecycle = @import("../ai/host_lifecycle.zig");
const terminal_files = @import("../ai/terminal_file_tools.zig");
const host_transfer = @import("../ai/host_transfer.zig");
const legacy_adapter = @import("../ai/legacy_adapter.zig");
const batch_output = @import("../ai/batch_output.zig");
const host_execution = @import("../ai/host_execution.zig");
const host_terminal_queries = @import("../ai/host_terminal_queries.zig");
const notes_tools = @import("../plugins/notes/ai_tools.zig");
const bmc_tools = @import("../plugins/bmc_ikvm/tools.zig");

pub const Domain = enum {
    host_catalog,
    session_use,
    remote_files,
    transfers,
    batch_exec,
    interactive_terminal,
    notes_read,
    notes_write,
    kvm_read,
    kvm_input,
};

pub const Effect = enum {
    read,
    observe_image,
    write,
    remote_input,

    pub fn requiresWrite(self: Effect) bool {
        return self == .write or self == .remote_input;
    }

    pub fn needsApproval(self: Effect) bool {
        return self != .read;
    }
};

pub const ToolSpec = struct {
    name: []const u8,
    description: []const u8,
    input_schema: []const u8,
    domain: Domain,
    effect: Effect,
    long_running: bool = false,
};

fn buildCatalog() []const ToolSpec {
    @setEvalBranchQuota(20000);
    comptime var list: []const ToolSpec = &.{};

    // 1. Host catalog (read-only; explicitly excludes host.create_host)
    for (host_catalog.contributions) |c| {
        if (std.mem.eql(u8, c.definition.id, "host.create_host")) continue;
        list = list ++ &[_]ToolSpec{.{
            .name = c.definition.id,
            .description = c.definition.description,
            .input_schema = c.definition.schema,
            .domain = .host_catalog,
            .effect = .read,
        }};
    }
    for (host_queries.contributions) |c| {
        if (std.mem.eql(u8, c.definition.id, "host.get_current_context")) continue;
        list = list ++ &[_]ToolSpec{.{
            .name = c.definition.id,
            .description = c.definition.description,
            .input_schema = c.definition.schema,
            .domain = .host_catalog,
            .effect = .read,
        }};
    }

    // 2. Session use (excludes group management & set_session_retention)
    for (host_lifecycle.contributions) |c| {
        const id = c.definition.id;
        if (std.mem.eql(u8, id, "host.open_session") or
            std.mem.eql(u8, id, "host.wait_session_ready") or
            std.mem.eql(u8, id, "host.reconnect_session") or
            std.mem.eql(u8, id, "host.disconnect_session") or
            std.mem.eql(u8, id, "host.close_session"))
        {
            const is_wait = std.mem.eql(u8, id, "host.wait_session_ready");
            list = list ++ &[_]ToolSpec{.{
                .name = id,
                .description = c.definition.description,
                .input_schema = c.definition.schema,
                .domain = .session_use,
                .effect = if (is_wait) .read else .write,
                .long_running = is_wait or std.mem.eql(u8, id, "host.open_session") or std.mem.eql(u8, id, "host.reconnect_session"),
            }};
        }
    }

    // 3. Remote files
    for (terminal_files.definitions) |d| {
        list = list ++ &[_]ToolSpec{.{
            .name = d.id,
            .description = d.description,
            .input_schema = d.schema,
            .domain = .remote_files,
            .effect = if (d.effect == .resource_write) .write else .read,
        }};
    }

    // 4. SFTP transfers
    for (host_transfer.contributions) |c| {
        const id = c.definition.id;
        list = list ++ &[_]ToolSpec{.{
            .name = id,
            .description = c.definition.description,
            .input_schema = c.definition.schema,
            .domain = .transfers,
            .effect = if (c.definition.effect == .resource_write) .write else .read,
            .long_running = std.mem.eql(u8, id, "host.wait_transfer"),
        }};
    }

    // 5. Batch execution
    for (legacy_adapter.builtin_definitions) |d| {
        if (!std.mem.eql(u8, d.id, "run_command")) continue;
        list = list ++ &[_]ToolSpec{.{
            .name = d.id,
            .description = d.description,
            .input_schema = d.schema,
            .domain = .batch_exec,
            .effect = .write,
            .long_running = true,
        }};
    }
    list = list ++ &[_]ToolSpec{.{
        .name = batch_output.contribution.definition.id,
        .description = batch_output.contribution.definition.description,
        .input_schema = batch_output.contribution.definition.schema,
        .domain = .batch_exec,
        .effect = .read,
    }};

    // 6. Interactive terminal execution & history queries
    for (host_execution.contributions) |c| {
        const id = c.definition.id;
        const is_read = c.definition.effect == .read_state;
        const is_input = std.mem.eql(u8, id, "host.send_execution_input");
        list = list ++ &[_]ToolSpec{.{
            .name = id,
            .description = c.definition.description,
            .input_schema = c.definition.schema,
            .domain = .interactive_terminal,
            .effect = if (is_read) .read else if (is_input) .remote_input else .write,
            .long_running = std.mem.eql(u8, id, "host.wait_execution") or std.mem.eql(u8, id, "host.run_in_terminal"),
        }};
    }
    for (host_terminal_queries.contributions) |c| {
        list = list ++ &[_]ToolSpec{.{
            .name = c.definition.id,
            .description = c.definition.description,
            .input_schema = c.definition.schema,
            .domain = .interactive_terminal,
            .effect = .read,
        }};
    }

    // 7. Notes (all 12 tools, including 4 version tools; no delete/move/library mgmt)
    for (notes_tools.contributions) |c| {
        const d = c.definition;
        const eff: Effect = switch (d.effect) {
            .resource_write => .write,
            .observe_image => .observe_image,
            .remote_input => .remote_input,
            .read_state => .read,
        };
        list = list ++ &[_]ToolSpec{.{
            .name = d.id,
            .description = d.description,
            .input_schema = d.schema,
            .domain = if (eff == .write) .notes_write else .notes_read,
            .effect = eff,
        }};
    }

    // 8. KVM (definitions[0..7]; read-only power/boot, no write management)
    for (bmc_tools.definitions[0..7]) |d| {
        const eff: Effect = switch (d.effect) {
            .resource_write => .write,
            .observe_image => .observe_image,
            .remote_input => .remote_input,
            .read_state => .read,
        };
        list = list ++ &[_]ToolSpec{.{
            .name = d.id,
            .description = d.description,
            .input_schema = d.schema,
            .domain = if (eff == .remote_input) .kvm_input else .kvm_read,
            .effect = eff,
            .long_running = std.mem.eql(u8, d.id, "bmc_ikvm.screenshot"),
        }};
    }

    return list;
}

pub const catalog: []const ToolSpec = buildCatalog();

pub fn findTool(name: []const u8) ?ToolSpec {
    for (catalog) |spec| {
        if (std.mem.eql(u8, spec.name, name)) return spec;
    }
    return null;
}

pub fn isToolEnabled(spec: ToolSpec, cfg: config.McpServer) bool {
    if (cfg.approval_mode == .readonly and spec.effect.requiresWrite()) return false;
    return switch (spec.domain) {
        .host_catalog => cfg.allow_host_catalog,
        .session_use => cfg.allow_session_use,
        .remote_files => cfg.allow_remote_files,
        .transfers => cfg.allow_transfers,
        .batch_exec => cfg.allow_batch_exec,
        .interactive_terminal => cfg.allow_interactive_terminal,
        .notes_read => cfg.allow_notes_read,
        .notes_write => cfg.allow_notes_write,
        .kvm_read => cfg.allow_kvm_read,
        .kvm_input => cfg.allow_kvm_input,
    };
}

pub fn isLongRunningCall(raw_body: []const u8) bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), raw_body, .{}) catch return false;
    if (parsed != .object) return false;
    const method = parsed.object.get("method") orelse return false;
    if (method != .string or !std.mem.eql(u8, method.string, "tools/call")) return false;
    const params = parsed.object.get("params") orelse return false;
    if (params != .object) return false;
    const name = params.object.get("name") orelse return false;
    if (name != .string) return false;
    const spec = findTool(name.string) orelse return false;
    return spec.long_running;
}

pub const ToolCallOutput = struct {
    is_error: bool = false,
    content_json: []u8, // JSON array of MCP content blocks: [{"type":"text",...}, {"type":"image",...}]

    pub fn deinit(self: *ToolCallOutput, allocator: std.mem.Allocator) void {
        allocator.free(self.content_json);
    }
};

pub fn textContentArray(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, &[_]struct { type: []const u8, text: []const u8 }{
        .{ .type = "text", .text = text },
    }, .{});
}

pub fn errorContentArray(allocator: std.mem.Allocator, code: []const u8, message: []const u8) ![]u8 {
    const inner = try std.json.Stringify.valueAlloc(allocator, .{ .@"error" = code, .message = message }, .{});
    defer allocator.free(inner);
    return textContentArray(allocator, inner);
}

pub fn imageContentArray(allocator: std.mem.Allocator, mime_type: []const u8, raw_bytes: []const u8, metadata_json: ?[]const u8) ![]u8 {
    const enc_len = std.base64.standard.Encoder.calcSize(raw_bytes.len);
    const b64 = try allocator.alloc(u8, enc_len);
    defer allocator.free(b64);
    _ = std.base64.standard.Encoder.encode(b64, raw_bytes);

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.writeByte('[');
    if (metadata_json) |meta| {
        try out.writer.writeAll("{\"type\":\"text\",\"text\":");
        try std.json.Stringify.value(meta, .{}, &out.writer);
        try out.writer.writeAll("},");
    }
    try out.writer.writeAll("{\"type\":\"image\",\"data\":");
    try std.json.Stringify.value(b64, .{}, &out.writer);
    try out.writer.writeAll(",\"mimeType\":");
    try std.json.Stringify.value(mime_type, .{}, &out.writer);
    try out.writer.writeAll("}]");
    return out.toOwnedSlice();
}

pub const CallContext = struct {
    session: *session_mod.Session,
    spec: ToolSpec,
    arguments_json: []const u8,
    arguments: std.json.Value,
    cfg: config.McpServer,
    generation: u64,
};

pub const Backend = struct {
    context: *anyopaque,
    invoke: *const fn (*anyopaque, CallContext, std.mem.Allocator) anyerror!ToolCallOutput,
    reclaim_sessions: ?*const fn (*anyopaque, []const @import("../host/identity.zig").SessionHandle) void = null,
    describe_target: ?*const fn (*anyopaque, []const u8, std.json.Value, []u8) []const u8 = null,
};

pub const DispatchContext = struct {
    allocator: std.mem.Allocator,
    sessions: *session_mod.Registry,
    approvals: *approval_mod.Queue,
    audit_log: *audit.Log,
    backend: Backend,
    get_config: *const fn (*anyopaque) config.McpServer,
    config_context: *anyopaque,
};

pub const HttpOutcome = struct {
    status: u16 = 200,
    session_id: ?[32]u8 = null,
    body: ?[]u8 = null, // null means 202 Accepted (notification)

    pub fn deinit(self: *HttpOutcome, allocator: std.mem.Allocator) void {
        if (self.body) |b| allocator.free(b);
    }
};

fn nowWallMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.REALTIME, &ts);
    return @as(i64, ts.sec) * std.time.ms_per_s + @divFloor(@as(i64, ts.nsec), std.time.ns_per_ms);
}

fn jsonRpcResult(allocator: std.mem.Allocator, id_raw: []const u8, result_json: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}", .{ id_raw, result_json });
}

fn jsonRpcError(allocator: std.mem.Allocator, id_raw: []const u8, code: i32, message: []const u8) ![]u8 {
    const msg_json = try std.json.Stringify.valueAlloc(allocator, message, .{});
    defer allocator.free(msg_json);
    return std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":{d},\"message\":{s}}}}}", .{ id_raw, code, msg_json });
}

pub fn handleRequest(ctx: DispatchContext, incoming_session_id: ?[]const u8, raw_body: []const u8) !HttpOutcome {
    const a = ctx.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch, raw_body, .{}) catch {
        return .{ .status = 400, .body = try jsonRpcError(a, "null", -32700, "Parse error") };
    };
    if (parsed != .object) {
        return .{ .status = 400, .body = try jsonRpcError(a, "null", -32600, "Invalid Request") };
    }
    const method_val = parsed.object.get("method") orelse {
        return .{ .status = 400, .body = try jsonRpcError(a, "null", -32600, "Missing method") };
    };
    if (method_val != .string) {
        return .{ .status = 400, .body = try jsonRpcError(a, "null", -32600, "Invalid method") };
    }
    const method = method_val.string;
    const id_val = parsed.object.get("id");
    const is_notification = id_val == null;
    const id_raw = if (id_val) |id| try std.json.Stringify.valueAlloc(scratch, id, .{}) else "null";

    if (std.mem.eql(u8, method, "initialize")) {
        if (ctx.sessions.paused.load(.acquire)) {
            return .{ .status = 503, .body = try jsonRpcError(a, id_raw, -32000, "MCP server is paused by user") };
        }
        var client_name: []const u8 = "unknown-client";
        var client_version: []const u8 = "";
        if (parsed.object.get("params")) |params| {
            if (params == .object) {
                if (params.object.get("clientInfo")) |ci| {
                    if (ci == .object) {
                        if (ci.object.get("name")) |n| if (n == .string) {
                            client_name = n.string;
                        };
                        if (ci.object.get("version")) |v| if (v == .string) {
                            client_version = v.string;
                        };
                    }
                }
            }
        }
        const sess = ctx.sessions.create(client_name, client_version, nowWallMs()) catch {
            return .{ .status = 429, .body = try jsonRpcError(a, id_raw, -32001, "Maximum concurrent MCP sessions reached") };
        };
        const init_json = try std.json.Stringify.valueAlloc(scratch, .{
            .protocolVersion = discovery.protocol_version,
            .capabilities = .{
                .tools = .{ .listChanged = true },
            },
            .serverInfo = .{
                .name = "ZeroWork",
                .version = "0.9.9",
            },
            .instructions = "ZeroWork local Streamable HTTP MCP server (127.0.0.1 only). Provides host catalog/session use, batch execution, interactive terminals, remote files/SFTP, notes with mandatory pre-edit versioning, and KVM interaction. Host/credential/note management, KVM power writes, and browser interaction are intentionally excluded.",
        }, .{});
        return .{
            .status = 200,
            .session_id = sess.id,
            .body = try jsonRpcResult(a, id_raw, init_json),
        };
    }

    if (is_notification or std.mem.eql(u8, method, "notifications/initialized")) {
        return .{ .status = 202, .body = null };
    }

    if (std.mem.eql(u8, method, "ping")) {
        return .{ .status = 200, .body = try jsonRpcResult(a, id_raw, "{}") };
    }

    const sid = incoming_session_id orelse {
        return .{ .status = 400, .body = try jsonRpcError(a, id_raw, -32002, "Missing Mcp-Session-Id header") };
    };
    const sess = ctx.sessions.find(sid, nowWallMs()) orelse {
        return .{ .status = 404, .body = try jsonRpcError(a, id_raw, -32003, "Session not found or expired") };
    };

    const cfg = ctx.get_config(ctx.config_context);

    if (std.mem.eql(u8, method, "tools/list")) {
        var out: std.Io.Writer.Allocating = .init(scratch);
        try out.writer.writeAll("{\"tools\":[");
        var first = true;
        for (catalog) |spec| {
            if (!isToolEnabled(spec, cfg)) continue;
            if (!first) try out.writer.writeByte(',');
            first = false;
            try out.writer.writeAll("{\"name\":");
            try std.json.Stringify.value(spec.name, .{}, &out.writer);
            try out.writer.writeAll(",\"description\":");
            try std.json.Stringify.value(spec.description, .{}, &out.writer);
            try out.writer.writeAll(",\"inputSchema\":");
            try out.writer.writeAll(spec.input_schema);
            try out.writer.writeByte('}');
        }
        try out.writer.writeAll("]}");
        return .{
            .status = 200,
            .session_id = sess.id,
            .body = try jsonRpcResult(a, id_raw, out.written()),
        };
    }

    if (std.mem.eql(u8, method, "tools/call")) {
        const started_ms = nowWallMs();
        const params = parsed.object.get("params") orelse {
            return .{ .status = 400, .session_id = sess.id, .body = try jsonRpcError(a, id_raw, -32602, "Missing params") };
        };
        if (params != .object) {
            return .{ .status = 400, .session_id = sess.id, .body = try jsonRpcError(a, id_raw, -32602, "Invalid params") };
        }
        const name_val = params.object.get("name") orelse {
            return .{ .status = 400, .session_id = sess.id, .body = try jsonRpcError(a, id_raw, -32602, "Missing tool name") };
        };
        if (name_val != .string) {
            return .{ .status = 400, .session_id = sess.id, .body = try jsonRpcError(a, id_raw, -32602, "Invalid tool name") };
        }
        const tool_name = name_val.string;
        const args_val: std.json.Value = params.object.get("arguments") orelse .{ .object = .empty };
        const args_json = try std.json.Stringify.valueAlloc(scratch, args_val, .{});
        const redacted_summary = audit.redactArguments(scratch, args_json, 480) catch "{}";
        var target_buf: [128]u8 = undefined;
        const target_str = if (ctx.backend.describe_target) |f| f(ctx.backend.context, tool_name, args_val, &target_buf) else tool_name;

        const spec = findTool(tool_name) orelse {
            ctx.audit_log.record(.{
                .timestamp_ms = started_ms,
                .session_id = &sess.id,
                .client_name = sess.clientName(),
                .tool_name = tool_name,
                .target = target_str,
                .summary = redacted_summary,
                .approval = .not_needed,
                .status = .err,
                .duration_ms = 0,
            });
            return .{ .status = 200, .session_id = sess.id, .body = try jsonRpcError(a, id_raw, -32601, "Tool not available or excluded by policy") };
        };

        if (ctx.sessions.paused.load(.acquire)) {
            ctx.audit_log.record(.{
                .timestamp_ms = started_ms,
                .session_id = &sess.id,
                .client_name = sess.clientName(),
                .tool_name = tool_name,
                .target = target_str,
                .summary = redacted_summary,
                .approval = .paused,
                .status = .err,
                .duration_ms = 0,
            });
            const content = try errorContentArray(scratch, "ServerPaused", "External MCP server is paused by user.");
            const res = try std.fmt.allocPrint(scratch, "{{\"content\":{s},\"isError\":true}}", .{content});
            return .{ .status = 200, .session_id = sess.id, .body = try jsonRpcResult(a, id_raw, res) };
        }

        if (!isToolEnabled(spec, cfg)) {
            const code = if (cfg.approval_mode == .readonly and spec.effect.requiresWrite()) "ReadOnlyMode" else "ToolDisabled";
            ctx.audit_log.record(.{
                .timestamp_ms = started_ms,
                .session_id = &sess.id,
                .client_name = sess.clientName(),
                .tool_name = tool_name,
                .target = target_str,
                .summary = redacted_summary,
                .approval = if (cfg.approval_mode == .readonly) .denied_readonly else .rejected,
                .status = .err,
                .duration_ms = 0,
            });
            const content = try errorContentArray(scratch, code, "Tool is disabled by current MCP server settings.");
            const res = try std.fmt.allocPrint(scratch, "{{\"content\":{s},\"isError\":true}}", .{content});
            return .{ .status = 200, .session_id = sess.id, .body = try jsonRpcResult(a, id_raw, res) };
        }

        const expected_gen = ctx.sessions.generation.load(.acquire);
        var approval_outcome: audit.ApprovalOutcome = .not_needed;
        if (spec.effect.needsApproval()) {
            switch (cfg.approval_mode) {
                .auto => approval_outcome = .auto,
                .readonly => {
                    if (spec.effect.requiresWrite()) {
                        const content = try errorContentArray(scratch, "ReadOnlyMode", "Write tool blocked in readonly mode.");
                        const res = try std.fmt.allocPrint(scratch, "{{\"content\":{s},\"isError\":true}}", .{content});
                        return .{ .status = 200, .session_id = sess.id, .body = try jsonRpcResult(a, id_raw, res) };
                    }
                    approval_outcome = .auto;
                },
                .confirm => {
                    const decision = ctx.approvals.request(
                        sess.clientName(),
                        tool_name,
                        target_str,
                        redacted_summary,
                        cfg.approval_timeout_sec,
                        &ctx.sessions.generation,
                        expected_gen,
                    );
                    switch (decision) {
                        .approved => approval_outcome = .approved,
                        .rejected => {
                            ctx.audit_log.record(.{
                                .timestamp_ms = started_ms,
                                .session_id = &sess.id,
                                .client_name = sess.clientName(),
                                .tool_name = tool_name,
                                .target = target_str,
                                .summary = redacted_summary,
                                .approval = .rejected,
                                .status = .err,
                                .duration_ms = @intCast(@max(@as(i64, 0), nowWallMs() - started_ms)),
                            });
                            const content = try errorContentArray(scratch, "ApprovalDenied", "User rejected this MCP action.");
                            const res = try std.fmt.allocPrint(scratch, "{{\"content\":{s},\"isError\":true}}", .{content});
                            return .{ .status = 200, .session_id = sess.id, .body = try jsonRpcResult(a, id_raw, res) };
                        },
                        .timeout => {
                            ctx.audit_log.record(.{
                                .timestamp_ms = started_ms,
                                .session_id = &sess.id,
                                .client_name = sess.clientName(),
                                .tool_name = tool_name,
                                .target = target_str,
                                .summary = redacted_summary,
                                .approval = .timeout,
                                .status = .err,
                                .duration_ms = @intCast(@max(@as(i64, 0), nowWallMs() - started_ms)),
                            });
                            const content = try errorContentArray(scratch, "ApprovalTimeout", "Desktop approval timed out and was automatically denied.");
                            const res = try std.fmt.allocPrint(scratch, "{{\"content\":{s},\"isError\":true}}", .{content});
                            return .{ .status = 200, .session_id = sess.id, .body = try jsonRpcResult(a, id_raw, res) };
                        },
                        .cancelled, .pending => {
                            ctx.audit_log.record(.{
                                .timestamp_ms = started_ms,
                                .session_id = &sess.id,
                                .client_name = sess.clientName(),
                                .tool_name = tool_name,
                                .target = target_str,
                                .summary = redacted_summary,
                                .approval = .paused,
                                .status = .err,
                                .duration_ms = @intCast(@max(@as(i64, 0), nowWallMs() - started_ms)),
                            });
                            const content = try errorContentArray(scratch, "Cancelled", "Action cancelled because MCP server disconnected or paused.");
                            const res = try std.fmt.allocPrint(scratch, "{{\"content\":{s},\"isError\":true}}", .{content});
                            return .{ .status = 200, .session_id = sess.id, .body = try jsonRpcResult(a, id_raw, res) };
                        },
                    }
                },
            }
        }

        _ = ctx.sessions.active_calls.fetchAdd(1, .acq_rel);
        defer _ = ctx.sessions.active_calls.fetchSub(1, .acq_rel);

        var output = ctx.backend.invoke(ctx.backend.context, .{
            .session = sess,
            .spec = spec,
            .arguments_json = args_json,
            .arguments = args_val,
            .cfg = cfg,
            .generation = expected_gen,
        }, scratch) catch |err| {
            ctx.audit_log.record(.{
                .timestamp_ms = started_ms,
                .session_id = &sess.id,
                .client_name = sess.clientName(),
                .tool_name = tool_name,
                .target = target_str,
                .summary = redacted_summary,
                .approval = approval_outcome,
                .status = .err,
                .duration_ms = @intCast(@max(@as(i64, 0), nowWallMs() - started_ms)),
            });
            const content = try errorContentArray(scratch, @errorName(err), "Tool execution failed.");
            const res = try std.fmt.allocPrint(scratch, "{{\"content\":{s},\"isError\":true}}", .{content});
            return .{ .status = 200, .session_id = sess.id, .body = try jsonRpcResult(a, id_raw, res) };
        };
        defer output.deinit(scratch);

        ctx.audit_log.record(.{
            .timestamp_ms = started_ms,
            .session_id = &sess.id,
            .client_name = sess.clientName(),
            .tool_name = tool_name,
            .target = target_str,
            .summary = redacted_summary,
            .approval = approval_outcome,
            .status = if (output.is_error) .err else .ok,
            .duration_ms = @intCast(@max(@as(i64, 0), nowWallMs() - started_ms)),
        });

        const res = try std.fmt.allocPrint(scratch, "{{\"content\":{s},\"isError\":{}}}", .{ output.content_json, output.is_error });
        return .{ .status = 200, .session_id = sess.id, .body = try jsonRpcResult(a, id_raw, res) };
    }

    return .{ .status = 404, .session_id = sess.id, .body = try jsonRpcError(a, id_raw, -32601, "Method not found") };
}
