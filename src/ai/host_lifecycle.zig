//! Trusted lifecycle catalog and strict typed arguments. References carry the
//! conversation/task identity; resolving one never creates an authorization.
const std = @import("std");
const host = @import("host_tools.zig");
const identity = @import("../host/identity.zig");
pub const lifecycle = @import("../host/lifecycle_supervisor.zig");
pub const Kind = enum { create_group, open_session, rename_group, add_group_member, remove_group_member, close_session, disconnect_session, reconnect_session, set_session_retention, wait_session_ready };
pub const Request = struct {
    kind: Kind,
    request_key: []const u8 = "",
    session: ?identity.SessionHandle = null,
    group: ?identity.GroupOwner = null,
    source: ?identity.SessionHandle = null,
    saved_source: ?identity.AssetOwner = null,
    local_source: bool = false,
    name: ?[]const u8 = null,
    connection_policy: ?lifecycle.ConnectionPolicy = null,
    retention: ?lifecycle.Retention = null,
    operation: ?identity.HostOperationId = null,
    after_revision: ?u64 = null,
    wait_ms: u32 = 1000,
    wait_for: enum { revision, transport, interactive } = .revision,
    interactive_execution: bool = false,
};
const session = "\"session_ref\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":128}";
const group = "\"group_ref\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":128}";
const key = "\"request_key\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":128,\"description\":\"Optional. Use 1 to 128 ASCII letters, digits, or these characters: - _ . : . Omit to derive a per-call key automatically; reuse the same key only to inspect or retry an identical request.\"}";
const name = "\"name\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":120}";
const policy = "\"connection_policy\":{\"type\":\"string\",\"enum\":[\"reuse_only\",\"new_only\",\"prefer_reuse\"]}";
const retention = "\"retention\":{\"type\":\"string\",\"enum\":[\"auto_idle\",\"ask\",\"keep\"]}";
fn contribution(comptime id: []const u8, description: []const u8, comptime fields: []const u8, comptime required: []const u8) host.Contribution {
    return .{ .authority = .lifecycle, .definition = .{ .id = "host." ++ id, .effect = if (std.mem.eql(u8, id, "wait_session_ready")) .read_state else .resource_write, .description = description, .schema = "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{" ++ fields ++ "},\"required\":[" ++ required ++ "]}" } };
}
pub const create_group_contribution = contribution("create_group", "Create a real group from this conversation's exact initial_session_ref and move this same conversation to it. This is the first step to open another work session from a single-session conversation; the session-creation tool becomes available only after a successful group handoff and catalog refresh, subject to host policy. Requires a precise host grant/approval. Refresh context after success before opening a work session. Same request_key returns the original receipt; never retry unknown effects with another key.", "\"initial_session_ref\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":128}," ++ name ++ "," ++ key, "\"initial_session_ref\"");
pub const contributions = [_]host.Contribution{
    create_group_contribution,
    contribution("open_session", "Create one task-owned work session in the current group without executing a user command. Use an authorized source_ref: an existing session reference (s1:...), a saved SSH host reference (c1:...), or \"local\" with connection_policy=new_only to open a new Mac local terminal after approval. Single sessions must first host.create_group and refresh context. reuse_only never opens a new connection; prefer_reuse needs explicit fallback authorization. Returns opening/ready and stable refs; use host.wait_session_ready. Shell integration is a default session capability and may initialize one in-session text hook in the existing SSH shell; interactive_execution is retained for compatibility and does not request helper deployment. No remote binaries are uploaded. Inspect live PTY capability and completion_source after the session becomes ready; a connected shell may still be initializing or unsupported. Same request_key never creates twice.", group ++ ",\"source_ref\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":128}," ++ policy ++ "," ++ retention ++ ",\"interactive_execution\":{\"type\":\"boolean\"}," ++ key, "\"group_ref\",\"source_ref\",\"connection_policy\""),
    contribution("rename_group", "Rename this conversation's exact group after host authorization. Identity and membership remain stable. Same request_key returns the original operation receipt.", group ++ "," ++ name ++ "," ++ key, "\"group_ref\",\"name\""),
    contribution("add_group_member", "Confirm an exact current member in this conversation's group. Existing sessions outside the current binding are inaccessible and cannot be added. Does not connect or send input. Same request_key reuses the original relation receipt.", group ++ "," ++ session ++ "," ++ key, "\"group_ref\",\"session_ref\""),
    contribution("remove_group_member", "Remove only the exact group membership after host dependency checks. The session stays open. Removing the last member closes the group. Active executions require explicit resolution.", group ++ "," ++ session ++ "," ++ key, "\"group_ref\",\"session_ref\""),
    contribution("close_session", "Request a two-phase close of an exact authorized session after impact preflight/approval. Borrowed/user resources require explicit user close authorization. Returns closing/cleanup_pending; unknown outcomes must be inspected, never replayed against a newer generation.", session ++ "," ++ key, "\"session_ref\""),
    contribution("disconnect_session", "Disconnect only an exact supported session after explicit user approval and impact preflight. Returns pending/disconnected/outcome_unknown from the original IO owner; preserves its tab, context and records, disables automatic reconnect, and revokes old execution/input grants. Active execution/transfer/forward references block it. Same request_key queries the original receipt and never redispatches; Local sessions return NotSupported.", session ++ "," ++ key, "\"session_ref\""),
    contribution("reconnect_session", "Request one new connection generation for an authorized disconnected session using connection_policy=new_only. If the host reports ssh_transport_lost, use its previous_session_ref; this joins the exact automatic reconnect if it already started, without opening another connection. accepted acknowledges the request only. Use host.wait_session_ready with the returned operation_ref until ready or failed; use the returned new session_ref when ready. Never issue another reconnect to poll, recover a lost reply, or respond to a wait timeout. The same request_key only observes the original operation. If wait returns failed, tell the user its error_code and stop. This task cannot reconnect the same session again, including with a new request_key or a different generation. Old execution approvals never apply to the new generation.", session ++ ",\"connection_policy\":{\"type\":\"string\",\"enum\":[\"new_only\"]}," ++ key, "\"session_ref\",\"connection_policy\""),
    contribution("set_session_retention", "Set retention only for this task's owned session that remains in the current binding. Cannot acquire borrowed resources or undo user takeover. keep revokes old automatic cleanup plans. Same request_key returns the original decision receipt.", session ++ "," ++ retention ++ "," ++ key, "\"session_ref\",\"retention\""),
    contribution("wait_session_ready", "Observe this task's open or reconnect operation. Use the exact operation_ref from host.reconnect_session; session_ref is only for a task-owned open. Exactly one reference is required. Use wait_for=transport for connection readiness or interactive for PTY readiness. A reconnect returns the new session_ref when ready, or a failure reason when failed. Bounded observation never starts or repeats a connection; after a timeout keep the same operation_ref.", session ++ ",\"wait_for\":{\"type\":\"string\",\"enum\":[\"revision\",\"transport\",\"interactive\"]},\"operation_ref\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":128},\"after_revision\":{\"type\":\"integer\",\"minimum\":1},\"wait_ms\":{\"type\":\"integer\",\"minimum\":0,\"maximum\":30000}", ""),
};
pub fn supports(tool: []const u8) bool {
    return kind(tool) != null;
}
pub fn childCanUse(operation: Kind) bool {
    return switch (operation) {
        .create_group, .open_session, .wait_session_ready => true,
        else => false,
    };
}

pub fn kind(tool: []const u8) ?Kind {
    if (!std.mem.startsWith(u8, tool, "host.")) return null;
    return std.meta.stringToEnum(Kind, tool[5..]);
}
fn text(args: std.json.Value, field: []const u8) ![]const u8 {
    const value = args.object.get(field) orelse return error.InvalidArguments;
    if (value != .string or value.string.len == 0 or !std.unicode.utf8ValidateSlice(value.string) or std.mem.indexOfScalar(u8, value.string, 0) != null) return error.InvalidArguments;
    return value.string;
}
fn decimal(part: []const u8) !u64 {
    if (part.len == 0 or (part.len > 1 and part[0] == '0')) return error.StaleReference;
    for (part) |byte| if (!std.ascii.isDigit(byte)) return error.StaleReference;
    const value = std.fmt.parseInt(u64, part, 10) catch return error.StaleReference;
    return if (value > 0) value else error.StaleReference;
}
pub fn sessionHandle(context: host.Context, reference: []const u8) !identity.SessionHandle {
    if (reference.len > 128) return error.StaleReference;
    var parts = std.mem.splitScalar(u8, reference, ':');
    if (!std.mem.eql(u8, parts.next() orelse "", "s1") or !std.mem.eql(u8, parts.next() orelse "", &std.fmt.bytesToHex(context.conversation_id.bytes, .lower))) return error.StaleReference;
    const id = try decimal(parts.next() orelse "");
    const generation = try decimal(parts.next() orelse "");
    if (parts.next() != null) return error.StaleReference;
    return .{ .session_id = @fromBackingInt(id), .generation = generation };
}
pub fn groupOwner(context: host.Context, reference: []const u8) !identity.GroupOwner {
    if (reference.len > 128) return error.StaleReference;
    var parts = std.mem.splitScalar(u8, reference, ':');
    if (!std.mem.eql(u8, parts.next() orelse "", "g1") or !std.mem.eql(u8, parts.next() orelse "", &std.fmt.bytesToHex(context.conversation_id.bytes, .lower))) return error.StaleReference;
    const id = try decimal(parts.next() orelse "");
    if (parts.next() != null) return error.StaleReference;
    return .{ .id = @fromBackingInt(id) };
}
pub fn connectionRef(a: std.mem.Allocator, context: host.Context, source: identity.AssetOwner) ![]const u8 {
    if (@backingInt(source.id) == 0 or source.revision == 0) return error.StaleReference;
    return std.fmt.allocPrint(a, "c1:{s}:{d}:{d}", .{ std.fmt.bytesToHex(context.conversation_id.bytes, .lower), @backingInt(source.id), source.revision });
}
pub fn connectionOwner(context: host.Context, reference: []const u8) !identity.AssetOwner {
    if (reference.len > 128) return error.StaleReference;
    var parts = std.mem.splitScalar(u8, reference, ':');
    if (!std.mem.eql(u8, parts.next() orelse "", "c1") or !std.mem.eql(u8, parts.next() orelse "", &std.fmt.bytesToHex(context.conversation_id.bytes, .lower))) return error.StaleReference;
    const id = try decimal(parts.next() orelse "");
    const revision = try decimal(parts.next() orelse "");
    if (parts.next() != null) return error.StaleReference;
    return .{ .id = @fromBackingInt(id), .revision = revision };
}
pub fn operationRef(a: std.mem.Allocator, context: host.Context, operation: identity.HostOperationId) ![]const u8 {
    return std.fmt.allocPrint(a, "o1:{s}:{s}:{s}", .{ std.fmt.bytesToHex(context.conversation_id.bytes, .lower), std.fmt.bytesToHex(context.task_id.bytes, .lower), std.fmt.bytesToHex(operation.bytes, .lower) });
}
pub fn operationId(context: host.Context, reference: []const u8) !identity.HostOperationId {
    var parts = std.mem.splitScalar(u8, reference, ':');
    if (!std.mem.eql(u8, parts.next() orelse "", "o1") or !std.mem.eql(u8, parts.next() orelse "", &std.fmt.bytesToHex(context.conversation_id.bytes, .lower)) or !std.mem.eql(u8, parts.next() orelse "", &std.fmt.bytesToHex(context.task_id.bytes, .lower))) return error.StaleReference;
    const id = identity.HostOperationId.parse(parts.next() orelse "") catch return error.StaleReference;
    if (parts.next() != null) return error.StaleReference;
    return id;
}
pub fn parse(invocation: host.Invocation) !Request {
    try invocation.context.validate();
    if (invocation.authority != .lifecycle) return error.PermissionDenied;
    const operation = kind(invocation.tool_id) orelse return error.ToolNotAvailable;
    const args = invocation.arguments;
    if (args != .object) return error.InvalidArguments;
    var request: Request = .{ .kind = operation };
    var allowed: []const []const u8 = undefined;
    switch (operation) {
        .create_group => allowed = &.{ "initial_session_ref", "name", "request_key" },
        .open_session => allowed = &.{ "group_ref", "source_ref", "connection_policy", "retention", "interactive_execution", "request_key" },
        .rename_group => allowed = &.{ "group_ref", "name", "request_key" },
        .add_group_member, .remove_group_member => allowed = &.{ "group_ref", "session_ref", "request_key" },
        .close_session, .disconnect_session => allowed = &.{ "session_ref", "request_key" },
        .reconnect_session => allowed = &.{ "session_ref", "connection_policy", "request_key" },
        .set_session_retention => allowed = &.{ "session_ref", "retention", "request_key" },
        .wait_session_ready => allowed = &.{ "operation_ref", "session_ref", "after_revision", "wait_ms", "wait_for" },
    }
    for (args.object.keys()) |field| {
        for (allowed) |candidate| if (std.mem.eql(u8, field, candidate)) break else {} else return error.InvalidArguments;
    }
    if (operation != .wait_session_ready) {
        request.request_key = try text(args, "request_key");
        if (request.request_key.len > 128) return error.InvalidArguments;
        for (request.request_key) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and byte != '.' and byte != ':') return error.InvalidArguments;
    }
    if (operation == .create_group) {
        request.session = try sessionHandle(invocation.context, try text(args, "initial_session_ref"));
    }
    if (operation == .open_session or operation == .rename_group or operation == .add_group_member or operation == .remove_group_member) {
        request.group = try groupOwner(invocation.context, try text(args, "group_ref"));
        if (invocation.context.child_origin == null and (invocation.context.binding != .group or invocation.context.binding.group != @backingInt(request.group.?.id))) return error.TargetNotAuthorized;
    }
    if (operation == .open_session) {
        if (args.object.get("interactive_execution")) |value| {
            if (value != .bool) return error.InvalidArguments;
            request.interactive_execution = value.bool;
        }
        const reference = try text(args, "source_ref");
        if (std.mem.startsWith(u8, reference, "s1:")) request.source = try sessionHandle(invocation.context, reference) else if (std.mem.startsWith(u8, reference, "c1:")) request.saved_source = try connectionOwner(invocation.context, reference) else if (std.mem.eql(u8, reference, "local")) request.local_source = true else return error.UnsupportedSource;
    }
    if (operation == .rename_group or args.object.get("name") != null) {
        request.name = try text(args, "name");
        const name_cp = std.unicode.utf8CountCodepoints(request.name.?) catch return error.InvalidName;
        if (request.name.?.len > 480 or name_cp > 120 or std.mem.trim(u8, request.name.?, " \t\r\n").len == 0) return error.InvalidName;
        for (request.name.?) |byte| if (byte < 0x20 or byte == 0x7f) return error.InvalidName;
    }
    if (operation != .create_group and operation != .open_session and operation != .rename_group and operation != .wait_session_ready) request.session = try sessionHandle(invocation.context, try text(args, "session_ref"));
    if (operation == .open_session or operation == .reconnect_session) request.connection_policy = std.meta.stringToEnum(lifecycle.ConnectionPolicy, try text(args, "connection_policy")) orelse return error.InvalidArguments;
    if (operation == .open_session and request.local_source and request.connection_policy != .new_only) return error.UnsupportedSource;
    if (operation == .set_session_retention or args.object.get("retention") != null) request.retention = std.meta.stringToEnum(lifecycle.Retention, try text(args, "retention")) orelse return error.InvalidArguments;
    if (operation == .wait_session_ready) {
        if (args.object.get("wait_for")) |value| {
            if (value != .string) return error.InvalidArguments;
            request.wait_for = std.meta.stringToEnum(@TypeOf(request.wait_for), value.string) orelse return error.InvalidArguments;
        }
        const op = args.object.get("operation_ref") != null;
        const sess = args.object.get("session_ref") != null;
        if (op == sess) return error.InvalidArguments;
        if (op) request.operation = try operationId(invocation.context, try text(args, "operation_ref"));
        if (sess) request.session = try sessionHandle(invocation.context, try text(args, "session_ref"));
        if (args.object.get("wait_ms")) |value| {
            if (value != .integer or value.integer < 0 or value.integer > 30000) return error.InvalidArguments;
            request.wait_ms = @intCast(value.integer);
        }
        if (args.object.get("after_revision")) |value| {
            if (value != .integer or value.integer < 1) return error.InvalidArguments;
            request.after_revision = @intCast(value.integer);
        }
    }
    return request;
}

test "lifecycle references bind the conversation and operation task" {
    const a = std.testing.allocator;
    const context: host.Context = .{ .conversation_id = identity.ConversationId.generate(), .task_id = identity.TaskId.generate(), .binding = .{ .session = 1 }, .binding_revision = 1, .grant_revision = 1 };
    const op = identity.HostOperationId.generate();
    const reference = try operationRef(a, context, op);
    defer a.free(reference);
    try std.testing.expect((try operationId(context, reference)).eql(op));
    var other = context;
    other.task_id = identity.TaskId.generate();
    try std.testing.expectError(error.StaleReference, operationId(other, reference));
}

test "lifecycle saved-source references fence asset revision and conversation" {
    const a = std.testing.allocator;
    const context: host.Context = .{ .conversation_id = identity.ConversationId.generate(), .task_id = identity.TaskId.generate(), .binding = .{ .group = 7 }, .binding_revision = 1, .grant_revision = 1 };
    const source: identity.AssetOwner = .{ .id = @fromBackingInt(9), .revision = 4 };
    const reference = try connectionRef(a, context, source);
    defer a.free(reference);
    try std.testing.expect(std.meta.eql(source, try connectionOwner(context, reference)));
    var other = context;
    other.conversation_id = identity.ConversationId.generate();
    try std.testing.expectError(error.StaleReference, connectionOwner(other, reference));
    const zero_revision = try std.fmt.allocPrint(a, "c1:{s}:9:0", .{std.fmt.bytesToHex(context.conversation_id.bytes, .lower)});
    defer a.free(zero_revision);
    try std.testing.expectError(error.StaleReference, connectionOwner(context, zero_revision));
}

test "lifecycle catalog validates through the host table and marks effects explicitly" {
    const context: host.Context = .{ .conversation_id = identity.ConversationId.generate(), .task_id = identity.TaskId.generate(), .binding = .{ .group = 7 }, .binding_revision = 1, .grant_revision = 1 };
    var table = try @import("plugin_tools.zig").RequestTable.initWithHost(std.testing.allocator, .{ .owner = context.binding, .members = .{} }, &.{}, &.{}, context, &contributions);
    defer table.deinit();
    try std.testing.expectEqual(@as(usize, 10), table.entries.len);
    for (contributions) |item| try std.testing.expectEqual(if (std.mem.eql(u8, item.definition.id, "host.wait_session_ready")) @import("plugin_tools.zig").Effect.read_state else .resource_write, item.definition.effect);
}

test "open_session accepts local source only with new_only policy" {
    const a = std.testing.allocator;
    const context: host.Context = .{ .conversation_id = identity.ConversationId.generate(), .task_id = identity.TaskId.generate(), .binding = .{ .group = 7 }, .binding_revision = 1, .grant_revision = 1 };
    const hex = std.fmt.bytesToHex(context.conversation_id.bytes, .lower);
    const valid_json = try std.fmt.allocPrint(a, "{{\"group_ref\":\"g1:{s}:7\",\"source_ref\":\"local\",\"connection_policy\":\"new_only\",\"request_key\":\"open-local\"}}", .{hex});
    defer a.free(valid_json);
    const valid_args = try std.json.parseFromSlice(std.json.Value, a, valid_json, .{});
    defer valid_args.deinit();
    const parsed = try parse(.{ .context = context, .authority = .lifecycle, .operation_id = 1, .turn_id = 1, .call_id = "c1", .tool_id = "host.open_session", .arguments = valid_args.value, .arguments_json = valid_json, .arguments_hash = @splat(0), .canonical_arguments_hash = @splat(0) });
    try std.testing.expect(parsed.local_source);
    try std.testing.expect(parsed.source == null and parsed.saved_source == null);
    try std.testing.expectEqual(lifecycle.ConnectionPolicy.new_only, parsed.connection_policy.?);

    const invalid_json = try std.fmt.allocPrint(a, "{{\"group_ref\":\"g1:{s}:7\",\"source_ref\":\"local\",\"connection_policy\":\"reuse_only\",\"request_key\":\"open-local-bad\"}}", .{hex});
    defer a.free(invalid_json);
    const invalid_args = try std.json.parseFromSlice(std.json.Value, a, invalid_json, .{});
    defer invalid_args.deinit();
    try std.testing.expectError(error.UnsupportedSource, parse(.{ .context = context, .authority = .lifecycle, .operation_id = 2, .turn_id = 1, .call_id = "c2", .tool_id = "host.open_session", .arguments = invalid_args.value, .arguments_json = invalid_json, .arguments_hash = @splat(0), .canonical_arguments_hash = @splat(0) }));
}
