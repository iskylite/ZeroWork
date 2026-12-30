//! API 2 tools: immutable request authority, generic JSON parameters and results.
const std = @import("std");
const scope = @import("tool_scope.zig");
const services = @import("../host/plugin_services.zig");
const identity = @import("../host/identity.zig");
const images = @import("image_attachments.zig");
pub const host = @import("host_tools.zig");

pub const Effect = enum { read_state, observe_image, remote_input, resource_write };
// `always_confirm` is retained as a legacy manifest spelling. Automatic
// execution overrides both confirmation policies after deny/capability gates.
pub const ApprovalPolicy = enum { read_only, confirm, always_confirm };
pub const ToolDefinition = struct {
    id: []const u8,
    version: u32 = 1,
    description: []const u8 = "",
    /// Supported JSON Schema subset is checked at registration; unknown keywords
    /// fail closed instead of being silently ignored during host validation.
    schema: []const u8,
    /// Host-side bound, independent of model schema character counts.
    max_argument_bytes: usize = 64 * 1024,
    validate: ?*const fn (std.json.Value) anyerror!void = null,
    required_services: []const services.Requirement = &.{},
    effect: Effect = .read_state,
    approval_policy: ApprovalPolicy = .read_only,
    evaluate_policy: ?*const fn (std.json.Value, Policy, bool) anyerror!bool = null,
};
pub const Invocation = struct {
    owner: identity.SessionHandle,
    operation_id: u64,
    call_id: []const u8 = "",
    turn_id: u64 = 0,
    tool_id: []const u8,
    effect: Effect = .read_state,
    arguments: std.json.Value,
    arguments_json: []const u8,
    arguments_hash: [32]u8,
    user_approved: bool = false,
    /// Issued by the generic content host only after approval/preflight. This
    /// borrowed proof is checked by input services at every effect boundary.
    automation_proof: ?@import("../host/content_context.zig").AutomationProof = null,
};
pub const ToolBinding = struct {
    plugin_id: []const u8,
    definition_id: []const u8,
    handler: *const fn (*anyopaque, Invocation, std.mem.Allocator) anyerror!ToolResult,
    execution: enum { controller, worker } = .controller,
    required_services: []const services.Requirement = &.{},
};
pub const Status = enum { succeeded, failed, rejected, cancelled_unsent, outcome_unknown };
pub const ContentBlock = union(enum) { text: []const u8, structured: []const u8, image_ref: images.ContentRef };
pub const Receipt = struct { operation_id: u64, owner: identity.SessionHandle, local_released: bool = true, remote_effect_unknown: bool = false };
pub const ToolResult = struct {
    managed_local_file: bool = false,
    verification: ?@import("readonly_verification.zig").Anchor = null,
    status: Status,
    blocks: []const ContentBlock = &.{},
    receipt: Receipt,
    /// Host-only bounded retry hint for an observation that produced no pixels.
    /// It never authorizes repeating an input or a resource write.
    observation_retry_ms: ?u16 = null,
    /// Internal image preparation may wait even when no new-frame wait was requested.
    observation_preparing: bool = false,
    /// All handlers allocate blocks/text through the invocation allocator and
    /// return owned image references. Both result cards and providers retain the
    /// same immutable references; neither receives a filesystem path as pixels.
    pub fn deinit(self: *ToolResult, allocator: std.mem.Allocator) void {
        for (self.blocks) |block| switch (block) {
            .text, .structured => |bytes| allocator.free(bytes),
            .image_ref => |reference| {
                var owned = reference;
                owned.release();
            },
        };
        allocator.free(self.blocks);
        self.* = undefined;
    }
    pub fn validate(self: ToolResult, owner: identity.SessionHandle, operation_id: u64) !void {
        if (!self.receipt.owner.eql(owner) or self.receipt.operation_id != operation_id or self.blocks.len > 32) return error.InvalidToolResult;
        var text_bytes: usize = 0;
        var image_bytes: usize = 0;
        var image_count: usize = 0;
        for (self.blocks) |block| switch (block) {
            .text, .structured => |bytes| {
                if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidToolResult;
                text_bytes = std.math.add(usize, text_bytes, bytes.len) catch return error.ToolResultTooLarge;
                if (text_bytes > 64 * 1024) return error.ToolResultTooLarge;
                if (block == .structured) {
                    const parsed = try std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, bytes, .{});
                    parsed.deinit();
                }
            },
            .image_ref => |reference| {
                const content = reference.content() orelse return error.EmptyAttachmentResult;
                image_count += 1;
                image_bytes += content.bytes.len;
                if (image_count > images.max_count or image_bytes > images.max_bytes) return error.ToolResultTooLarge;
            },
        };
        if (self.status == .succeeded and (!self.receipt.local_released or self.receipt.remote_effect_unknown)) return error.InvalidToolResult;
    }
};

const legacy_names = [_][]const u8{ "run_command", "read_terminal", "list_remote_files", "read_remote_file" };
pub fn legacyName(id: []const u8) bool {
    for (legacy_names) |name| if (std.mem.eql(u8, id, name)) return true;
    return false;
}
/// '.' => '__', '_' => '_u'. Escaping underscores makes this reversible even
/// for IDs containing literal '__', unlike replacing only the separator.
pub fn encodeName(buffer: []u8, id: []const u8) ![]const u8 {
    if (id.len == 0 or id.len > 64 or id[0] == '.' or id[id.len - 1] == '.') return error.InvalidToolId;
    if (legacyName(id)) {
        if (buffer.len < id.len) return error.ToolNameTooLong;
        @memcpy(buffer[0..id.len], id);
        return buffer[0..id.len];
    }
    var len: usize = 0;
    var previous_dot = false;
    for (id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-' and byte != '.') return error.InvalidToolId;
        if (previous_dot and byte == '.') return error.InvalidToolId;
        previous_dot = byte == '.';
        const size: usize = if (byte == '.' or byte == '_') 2 else 1;
        if (len + size > @min(buffer.len, 64)) return error.ToolNameTooLong;
        if (byte == '.' or byte == '_') {
            buffer[len] = '_';
            buffer[len + 1] = if (byte == '.') '_' else 'u';
        } else buffer[len] = byte;
        len += size;
    }
    const name = buffer[0..len];
    if (legacyName(name)) return error.ToolNameCollision;
    return name;
}
pub fn decodeName(buffer: []u8, name: []const u8) ![]const u8 {
    if (legacyName(name)) {
        if (buffer.len < name.len) return error.ToolNameTooLong;
        @memcpy(buffer[0..name.len], name);
        return buffer[0..name.len];
    }
    var src: usize = 0;
    var dst: usize = 0;
    while (src < name.len) : (src += 1) {
        if (dst == buffer.len) return error.ToolNameTooLong;
        if (name[src] == '_') {
            src += 1;
            if (src == name.len) return error.InvalidToolName;
            buffer[dst] = switch (name[src]) {
                '_' => '.',
                'u' => '_',
                else => return error.InvalidToolName,
            };
        } else buffer[dst] = name[src];
        dst += 1;
    }
    var encoded: [64]u8 = undefined;
    if (!std.mem.eql(u8, try encodeName(&encoded, buffer[0..dst]), name)) return error.InvalidToolName;
    return buffer[0..dst];
}

/// Model-facing next-tool hints use the same encoding as registration.
pub fn toolHints(allocator: std.mem.Allocator, ids: []const []const u8) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    for (ids, 0..) |id, index| {
        if (index != 0) try text.append(allocator, '/');
        var name: [64]u8 = undefined;
        try text.appendSlice(allocator, try encodeName(&name, id));
    }
    return text.toOwnedSlice(allocator);
}
pub fn validateDefinition(definition: ToolDefinition) !void {
    var name: [64]u8 = undefined;
    _ = try encodeName(&name, definition.id);
    if (definition.version == 0 or definition.description.len > 4096 or definition.schema.len > 32 * 1024 or definition.max_argument_bytes == 0 or definition.max_argument_bytes > 512 * 1024) return error.InvalidToolDefinition;
    const parsed = try std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, definition.schema, .{});
    defer parsed.deinit();
    try validateSchema(parsed.value, 0);
    const kind = parsed.value.object.get("type") orelse return error.InvalidToolSchema;
    if (kind != .string or !std.mem.eql(u8, kind.string, "object")) return error.InvalidToolSchema;
}
pub fn sameDefinition(a: ToolDefinition, b: ToolDefinition) bool {
    if (!std.mem.eql(u8, a.id, b.id) or a.version != b.version or a.max_argument_bytes != b.max_argument_bytes or !std.mem.eql(u8, a.schema, b.schema) or !std.mem.eql(u8, a.description, b.description) or a.effect != b.effect or a.approval_policy != b.approval_policy or a.evaluate_policy != b.evaluate_policy or a.validate != b.validate or a.required_services.len != b.required_services.len) return false;
    for (a.required_services, b.required_services) |left, right| if (!left.matches(right)) return false;
    return true;
}
pub fn validateBindings(plugin_id: []const u8, definitions: []const ToolDefinition, bindings: []const ToolBinding, declared: []const services.Definition) !void {
    for (bindings, 0..) |binding, index| {
        if (std.mem.startsWith(u8, binding.definition_id, "host.")) return error.ReservedToolNamespace;
        if (!std.mem.eql(u8, plugin_id, binding.plugin_id)) return error.ToolPluginMismatch;
        for (bindings[0..index]) |previous| if (std.mem.eql(u8, previous.definition_id, binding.definition_id)) return error.DuplicateToolBinding;
        const definition = findDefinition(definitions, binding.definition_id) orelse return error.UnknownToolDefinition;
        try validateDefinition(definition);
        for ([_][]const services.Requirement{ definition.required_services, binding.required_services }) |requirements| for (requirements) |requirement| {
            var found = false;
            for (declared) |service| if (service.matches(requirement)) {
                found = true;
                break;
            };
            if (!found) return error.ToolServiceUndeclared;
        };
    }
}
fn findDefinition(definitions: []const ToolDefinition, id: []const u8) ?ToolDefinition {
    for (definitions) |definition| if (std.mem.eql(u8, definition.id, id)) return definition;
    return null;
}

pub const Member = struct {
    owner: identity.SessionHandle,
    plugin_id: []const u8,
    context: *anyopaque,
    bindings: []const ToolBinding,
    services: []const services.Binding = &.{},
    capability_revision: u64 = 1,
    policy_revision: u64 = 1,
    authorized: bool = true,
};
pub const TargetBinding = struct { owner: identity.SessionHandle, binding: ToolBinding, context: *anyopaque, capability_revision: u64, policy_revision: u64, services: []const services.Binding };
pub const Entry = struct { definition: ToolDefinition, provider_name: []const u8, targets: []const TargetBinding, authority: @import("provider.zig").ToolAuthority = .session_targets };
pub const RequestTable = struct {
    arena: std.heap.ArenaAllocator,
    captured_scope: scope.Scope,
    entries: []const Entry,
    host_context: ?host.Context = null,
    pub fn init(allocator: std.mem.Allocator, captured_scope: scope.Scope, definitions: []const ToolDefinition, members: []const Member) !RequestTable {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        for (definitions, 0..) |definition, index| {
            try validateDefinition(definition);
            for (definitions[0..index]) |previous| if (std.mem.eql(u8, previous.id, definition.id) and !sameDefinition(previous, definition)) return error.ToolDefinitionConflict;
        }
        var entries: std.ArrayList(Entry) = .empty;
        for (members, 0..) |member, member_index| {
            _ = try captured_scope.validate(&.{@backingInt(member.owner.session_id)});
            for (members[0..member_index]) |previous| if (previous.owner.session_id == member.owner.session_id) return error.DuplicateTarget;
            if (!member.authorized) continue;
            for (member.bindings, 0..) |binding, binding_index| {
                if (std.mem.startsWith(u8, binding.definition_id, "host.")) return error.ReservedToolNamespace;
                if (!std.mem.eql(u8, member.plugin_id, binding.plugin_id)) return error.ToolPluginMismatch;
                for (member.bindings[0..binding_index]) |previous| if (std.mem.eql(u8, previous.definition_id, binding.definition_id)) return error.DuplicateToolBinding;
                const definition = findDefinition(definitions, binding.definition_id) orelse return error.UnknownToolDefinition;
                try validateDefinition(definition);
                checkServices(definition, binding, member) catch |err| switch (err) {
                    error.RequiredServiceUnavailable, error.ServiceDenied => continue,
                    else => return err,
                };
                var found: ?usize = null;
                for (entries.items, 0..) |entry, i| if (std.mem.eql(u8, entry.definition.id, definition.id)) {
                    found = i;
                    break;
                };
                const index = found orelse blk: {
                    var encoded: [64]u8 = undefined;
                    const name = try encodeName(&encoded, definition.id);
                    const owned_definition = try copyDefinition(a, definition);
                    try entries.append(a, .{ .definition = owned_definition, .provider_name = try a.dupe(u8, name), .targets = &.{} });
                    break :blk entries.items.len - 1;
                };
                var entry = &entries.items[index];
                const targets = try a.alloc(TargetBinding, entry.targets.len + 1);
                @memcpy(targets[0..entry.targets.len], entry.targets);
                const copied_services = try a.dupe(services.Binding, member.services);
                for (copied_services) |*service| service.definition.key.name = try a.dupe(u8, service.definition.key.name);
                var copied_binding = binding;
                copied_binding.plugin_id = try a.dupe(u8, binding.plugin_id);
                copied_binding.definition_id = entry.definition.id;
                copied_binding.required_services = try copyRequirements(a, binding.required_services);
                targets[entry.targets.len] = .{ .owner = member.owner, .binding = copied_binding, .context = member.context, .capability_revision = member.capability_revision, .policy_revision = member.policy_revision, .services = copied_services };
                entry.targets = targets;
            }
        }
        const owned_scope = try captured_scope.clone(a);
        const owned_entries = try entries.toOwnedSlice(a);
        return .{ .arena = arena, .captured_scope = owned_scope, .entries = owned_entries };
    }
    pub fn deinit(self: *RequestTable) void {
        self.arena.deinit();
        self.* = undefined;
    }
    pub fn initWithHost(allocator: std.mem.Allocator, captured_scope: scope.Scope, definitions: []const ToolDefinition, members: []const Member, context: host.Context, contributions: []const host.Contribution) !RequestTable {
        try context.validate();
        if (!context.binding.eql(captured_scope.owner)) return error.InvalidHostAuthority;
        var table = try init(allocator, captured_scope, definitions, members);
        errdefer table.deinit();
        const a = table.arena.allocator();
        // The host query replaces the legacy tail-only read. Keep its captured
        // targets only to advertise authorized live references in the schema;
        // content dispatch still revalidates the host grant and generation.
        const has_terminal_query = for (contributions) |item| {
            if (std.mem.eql(u8, item.definition.id, "host.read_terminal")) break true;
        } else false;
        const legacy_read = if (has_terminal_query) table.lookup("read_terminal") else null;
        const terminal_targets: []const TargetBinding = if (legacy_read) |entry| entry.targets else &.{};
        const plugin_count = table.entries.len - @intFromBool(legacy_read != null);
        const entries = try a.alloc(Entry, plugin_count + contributions.len);
        var kept: usize = 0;
        for (table.entries) |entry| {
            if (legacy_read != null and std.mem.eql(u8, entry.definition.id, "read_terminal")) continue;
            entries[kept] = entry;
            kept += 1;
        }
        for (contributions) |contribution| {
            if (context.child_origin != null) {
                if (std.mem.eql(u8, contribution.definition.id, "host.agent_tasks")) continue;
                if (contribution.authority == .lifecycle) {
                    const lifecycle = @import("host_lifecycle.zig");
                    if (!lifecycle.childCanUse(lifecycle.kind(contribution.definition.id) orelse continue)) continue;
                }
            }
            const index = kept;
            const definition = contribution.definition;
            if (contribution.authority == .session_targets or !std.mem.startsWith(u8, definition.id, "host.") or definition.required_services.len != 0) return error.InvalidHostAuthority;
            try validateDefinition(definition);
            var encoded: [64]u8 = undefined;
            const name = try encodeName(&encoded, definition.id);
            for (entries[0..index]) |entry| if (std.mem.eql(u8, entry.provider_name, name)) return error.ToolDefinitionConflict;
            var owned_definition = try copyDefinition(a, definition);
            const terminal_source = @import("host_terminal_queries.zig").supports(definition.id) or
                std.mem.eql(u8, definition.id, "host.run_in_terminal") or std.mem.eql(u8, definition.id, "host.attach_shell") or std.mem.eql(u8, definition.id, @import("builtin_tools.zig").id);
            if (terminal_source) {
                if (context.child_origin != null and contribution.session_targets == null) return error.ChildCapabilityTargetsRequired;
                if (context.child_origin != null and contribution.session_targets.?.len == 0) continue;
                if (contribution.session_targets) |owners| {
                    for (owners) |owner| _ = try captured_scope.validate(&.{@backingInt(owner.session_id)});
                    owned_definition.schema = try sessionSourceSchema(a, definition.schema, owners, context);
                } else if (terminal_targets.len != 0) owned_definition.schema = try terminalSourceSchema(a, definition.schema, terminal_targets, context);
            }
            entries[index] = .{ .definition = owned_definition, .provider_name = try a.dupe(u8, name), .targets = &.{}, .authority = contribution.authority };
            kept += 1;
        }
        table.entries = entries[0..kept];
        table.host_context = context;
        _ = try @import("provider.zig").catalogTextBytes(try providerDefinitions(&table, a));
        return table;
    }
    pub fn lookup(self: *const RequestTable, provider_name: []const u8) ?*const Entry {
        for (self.entries) |*entry| if (std.mem.eql(u8, entry.provider_name, provider_name)) return entry;
        return null;
    }
    /// Suggest an exact catalog provider_name when a model emits an unencoded
    /// internal ID (e.g. "host.run_in_terminal"), misses "_u" escaping
    /// ("host__run_in_terminal"), or drops the "host." prefix ("notes_list").
    /// Returns null unless a single unambiguous entry matches.
    pub fn suggestToolName(self: *const RequestTable, raw_name: []const u8) ?[]const u8 {
        if (raw_name.len == 0 or raw_name.len > 128) return null;
        for (self.entries) |entry| if (std.mem.eql(u8, entry.definition.id, raw_name)) return entry.provider_name;
        var raw_buf: [128]u8 = undefined;
        const norm_raw = normalizeComparableName(&raw_buf, raw_name);
        if (norm_raw.len == 0) return null;
        var match: ?[]const u8 = null;
        for (self.entries) |entry| {
            var id_buf: [128]u8 = undefined;
            const norm_id = normalizeComparableName(&id_buf, entry.definition.id);
            if (std.mem.eql(u8, norm_raw, norm_id)) {
                if (match != null) return null;
                match = entry.provider_name;
            }
        }
        if (match != null) return match;
        for (self.entries) |entry| {
            const stripped = std.mem.cutPrefix(u8, entry.definition.id, "host.") orelse continue;
            var id_buf: [128]u8 = undefined;
            const norm_stripped = normalizeComparableName(&id_buf, stripped);
            if (std.mem.eql(u8, norm_raw, norm_stripped)) {
                if (match != null) return null;
                match = entry.provider_name;
            }
        }
        return match;
    }
    /// The caller owns the scratch allocator and must serialize the issue before
    /// freeing it. Use after a failed parse to keep the successful path unchanged.
    pub fn argumentIssue(self: *const RequestTable, scratch: std.mem.Allocator, name: []const u8, arguments: []const u8) !?ArgumentIssue {
        const entry = self.lookup(name) orelse return null;
        if (arguments.len > entry.definition.max_argument_bytes) return .{ .rule = "maxBytes", .expected = .{ .integer = @intCast(entry.definition.max_argument_bytes) } };
        var value = std.json.parseFromSliceLeaky(std.json.Value, scratch, arguments, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return .{ .rule = "jsonSyntax" },
        };
        const schema = try std.json.parseFromSliceLeaky(std.json.Value, scratch, entry.definition.schema, .{});
        try normalizeArguments(schema, &value, scratch, 0);
        if (findArgumentIssue(schema, value, scratch, 0)) |issue| return issue;
        if (entry.authority != .session_targets and !std.mem.eql(u8, entry.definition.id, "host.agent_tasks") and value == .object) {
            if (value.object.get("request_key")) |rk| if (rk == .string and !validRequestKey(rk.string)) {
                return .{ .rule = "charset", .field = "request_key", .expected = .{ .string = "ASCII letters, digits, or - _ . :" } };
            };
        }
        if (entry.definition.validate) |validator| {
            validator(value) catch return validateFailureIssue(entry.definition.id, value);
        }
        return null;
    }
    pub fn parse(self: *const RequestTable, allocator: std.mem.Allocator, name: []const u8, arguments: []const u8) !ParsedCall {
        return self.parseWithCallId(allocator, name, arguments, null);
    }
    pub fn parseWithCallId(self: *const RequestTable, allocator: std.mem.Allocator, name: []const u8, arguments: []const u8, call_id: ?[]const u8) !ParsedCall {
        const entry = self.lookup(name) orelse return error.ToolNotInRequest;
        if (arguments.len > entry.definition.max_argument_bytes) return error.InvalidToolArguments;
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, arguments, .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.InvalidToolArguments,
        };
        errdefer parsed.deinit();
        if (parsed.value != .object) return error.InvalidToolArguments;
        const schema = try std.json.parseFromSlice(std.json.Value, allocator, entry.definition.schema, .{});
        defer schema.deinit();
        try normalizeArguments(schema.value, &parsed.value, parsed.arena.allocator(), 0);
        if (entry.authority != .session_targets and !std.mem.eql(u8, entry.definition.id, "host.agent_tasks")) {
            if (schema.value.object.get("properties")) |props| if (props == .object and props.object.contains("request_key")) {
                if (parsed.value.object.get("request_key")) |rk| {
                    if (rk == .string and !validRequestKey(rk.string)) return error.InvalidToolArguments;
                } else if (call_id) |cid| if (cid.len != 0) {
                    const derived = deriveRequestKey(cid);
                    const owned = try parsed.arena.allocator().dupe(u8, &derived);
                    try parsed.value.object.put(parsed.arena.allocator(), "request_key", .{ .string = owned });
                };
            };
        }
        try validateValue(schema.value, parsed.value, 0);
        if (entry.definition.validate) |validator| try validator(parsed.value);
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(arguments, &hash, .{});
        if (entry.authority != .session_targets) {
            try (self.host_context orelse return error.InvalidHostAuthority).validate();
            return .{ .json = parsed, .entry = entry, .targets = .{}, .arguments_hash = hash, .canonical_arguments_hash = try @import("canonical_arguments.zig").digest(allocator, parsed.value) };
        }
        const ids = parsed.value.object.get("session_ids") orelse return error.InvalidToolArguments;
        if (ids != .array or ids.array.items.len == 0 or ids.array.items.len > scope.max_targets) return error.InvalidTargetCount;
        var targets: scope.Targets = .{};
        for (ids.array.items, 0..) |id, index| {
            if (id != .integer or id.integer <= 0) return error.InvalidToolArguments;
            targets.ids[index] = @intCast(id.integer);
            if (entryTarget(entry, targets.ids[index]) == null) return error.ToolCapabilityUnavailable;
        }
        targets.len = ids.array.items.len;
        _ = try self.captured_scope.validate(targets.slice());
        return .{ .json = parsed, .entry = entry, .targets = targets, .arguments_hash = hash };
    }
};

pub fn validRequestKey(value: []const u8) bool {
    if (value.len == 0 or value.len > 128) return false;
    for (value) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and byte != '.' and byte != ':') return false;
    return true;
}

pub fn deriveRequestKey(call_id: []const u8) [27]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(call_id, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..12].*, .lower);
    var out: [27]u8 = undefined;
    @memcpy(out[0..3], "zw:");
    @memcpy(out[3..27], &hex);
    return out;
}

fn normalizeComparableName(buf: []u8, input: []const u8) []const u8 {
    var len: usize = 0;
    var i: usize = 0;
    while (i < input.len and len < buf.len) {
        if (input[i] == '_' and i + 1 < input.len and (input[i + 1] == '_' or input[i + 1] == 'u')) {
            if (len == 0 or buf[len - 1] != '_') {
                buf[len] = '_';
                len += 1;
            }
            i += 2;
            continue;
        }
        const byte = input[i];
        i += 1;
        if (byte == '.' or byte == '_' or byte == '-') {
            if (len == 0 or buf[len - 1] != '_') {
                buf[len] = '_';
                len += 1;
            }
        } else if (std.ascii.isAlphanumeric(byte)) {
            buf[len] = std.ascii.toLower(byte);
            len += 1;
        }
    }
    while (len > 0 and buf[len - 1] == '_') len -= 1;
    return buf[0..len];
}
pub const ParsedCall = struct {
    json: std.json.Parsed(std.json.Value),
    entry: *const Entry,
    targets: scope.Targets,
    arguments_hash: [32]u8,
    canonical_arguments_hash: ?[32]u8 = null,
    pub fn deinit(self: *ParsedCall) void {
        self.json.deinit();
    }
};
fn copyRequirements(a: std.mem.Allocator, input: []const services.Requirement) ![]const services.Requirement {
    const output = try a.dupe(services.Requirement, input);
    for (output) |*requirement| requirement.key.name = try a.dupe(u8, requirement.key.name);
    return output;
}
fn copyDefinition(a: std.mem.Allocator, input: ToolDefinition) !ToolDefinition {
    var output = input;
    output.id = try a.dupe(u8, input.id);
    output.schema = try a.dupe(u8, input.schema);
    output.description = try a.dupe(u8, input.description);
    output.required_services = try copyRequirements(a, input.required_services);
    return output;
}
fn entryTarget(entry: *const Entry, session_id: u64) ?TargetBinding {
    for (entry.targets) |target| if (@backingInt(target.owner.session_id) == session_id) return target;
    return null;
}
fn checkServices(definition: ToolDefinition, binding: ToolBinding, member: Member) !void {
    for ([_][]const services.Requirement{ definition.required_services, binding.required_services }) |requirements| for (requirements) |requirement| {
        var found = false;
        for (member.services) |service| if (service.definition.matches(requirement)) {
            if (!service.owner.eql(member.owner) or service.generation != member.owner.generation) return error.StaleBinding;
            if (!service.authorized) return error.ServiceDenied;
            found = true;
            break;
        };
        if (!found) return error.RequiredServiceUnavailable;
    };
}

pub const Policy = struct { engine: @import("permission.zig").Engine = .{}, full_control: bool = false, allow_read: bool = true, allow_input: bool = true, allow_write: bool = true };
pub fn needsApproval(definition: ToolDefinition, policy: Policy) !bool {
    if (!policy.allow_read and (definition.effect == .read_state or definition.effect == .observe_image)) return error.ToolExecutionDenied;
    if (!policy.allow_input and definition.effect == .remote_input) return error.ToolExecutionDenied;
    if (!policy.allow_write and definition.effect == .resource_write) return error.ToolExecutionDenied;
    return switch (definition.approval_policy) {
        .always_confirm, .confirm => !(policy.full_control or policy.engine.mode == .auto),
        .read_only => false,
    };
}
pub fn callNeedsApproval(call: ParsedCall, policy: Policy, grouped: bool) !bool {
    const basic = try needsApproval(call.entry.definition, policy);
    if (call.entry.definition.evaluate_policy) |evaluate| {
        var effective = policy;
        if (policy.full_control) effective.engine.mode = .auto;
        return evaluate(call.json.value, effective, grouped);
    }
    return basic;
}
pub const ApprovalTicket = struct {
    owner: scope.Owner,
    arguments_hash: [32]u8,
    tool_id_hash: u64,
    targets: [scope.max_targets]FrozenTarget = @splat(.{}),
    len: usize,
    expires_at_ms: i64,
    used: bool = false,
    approved: bool = false,
    /// A waiter released by a policy change has no user approval to retain.
    policy_bypass: bool = false,
    const FrozenTarget = struct { owner: identity.SessionHandle = .{ .session_id = @fromBackingInt(0) }, capability_revision: u64 = 0, policy_revision: u64 = 0, service_revision_hash: u64 = 0 };
    pub fn create(table: *const RequestTable, call: ParsedCall, now_ms: i64, ttl_ms: u32) !ApprovalTicket {
        if (ttl_ms == 0 or ttl_ms > 300_000) return error.InvalidApprovalExpiry;
        var ticket: ApprovalTicket = .{ .owner = table.captured_scope.owner, .arguments_hash = call.arguments_hash, .tool_id_hash = std.hash.Wyhash.hash(0, call.entry.definition.id), .len = call.targets.len, .expires_at_ms = std.math.add(i64, now_ms, ttl_ms) catch return error.InvalidApprovalExpiry };
        for (call.targets.slice(), 0..) |id, index| {
            const target = entryTarget(call.entry, id).?;
            ticket.targets[index] = .{ .owner = target.owner, .capability_revision = target.capability_revision, .policy_revision = target.policy_revision, .service_revision_hash = serviceRevisionHash(target.services) };
        }
        return ticket;
    }
    /// AI user confirmation has no TTL. Identity/hash/service revisions and
    /// one-use consumption are still validated immediately before dispatch.
    pub fn waiting(table: *const RequestTable, call: ParsedCall) !ApprovalTicket {
        var ticket = try create(table, call, 0, 1);
        ticket.expires_at_ms = std.math.maxInt(i64);
        return ticket;
    }
    pub fn approve(self: *ApprovalTicket) void {
        if (!self.used) self.approved = true;
    }
};
fn serviceRevisionHash(bindings: []const services.Binding) u64 {
    var hash = std.hash.Wyhash.init(0);
    for (bindings) |binding| {
        hash.update(binding.definition.key.name);
        hash.update(std.mem.asBytes(&binding.definition.key.major));
        hash.update(std.mem.asBytes(&binding.revision));
        hash.update(std.mem.asBytes(&binding.authorized));
        const token = @intFromPtr(binding.definition.type_token);
        const context = @intFromPtr(binding.context);
        const vtable = @intFromPtr(binding.vtable);
        const owner = @backingInt(binding.owner.session_id);
        hash.update(std.mem.asBytes(&token));
        hash.update(std.mem.asBytes(&context));
        hash.update(std.mem.asBytes(&vtable));
        hash.update(std.mem.asBytes(&owner));
        hash.update(std.mem.asBytes(&binding.owner.generation));
        hash.update(std.mem.asBytes(&binding.generation));
    }
    return hash.final();
}
/// Validate every group member before invoking any handler. Live services must
/// retain the exact captured type, owner and revisions, including read tools.
pub fn preflight(table: *const RequestTable, call: ParsedCall, live_scope: scope.Scope, members: []const Member) !void {
    if (!table.captured_scope.owner.eql(live_scope.owner)) return error.AssistantOwnerChanged;
    _ = try live_scope.validate(call.targets.slice());
    for (call.targets.slice()) |id| {
        const captured = entryTarget(call.entry, id).?;
        const member = for (members) |candidate| {
            if (@backingInt(candidate.owner.session_id) == id) break candidate;
        } else return error.ToolCapabilityUnavailable;
        if (!member.authorized) return error.ToolExecutionDenied;
        if (!captured.owner.eql(member.owner) or captured.capability_revision != member.capability_revision or captured.policy_revision != member.policy_revision) return error.StaleToolAuthority;
        const binding = for (member.bindings) |candidate| {
            if (std.mem.eql(u8, candidate.definition_id, call.entry.definition.id)) break candidate;
        } else return error.ToolCapabilityUnavailable;
        if (!std.mem.eql(u8, binding.plugin_id, captured.binding.plugin_id) or binding.handler != captured.binding.handler or member.context != captured.context) return error.StaleToolAuthority;
        try checkServices(call.entry.definition, binding, member);
        if (serviceRevisionHash(captured.services) != serviceRevisionHash(member.services)) return error.StaleToolAuthority;
    }
}
/// Consumes approval before crossing the effect boundary. Repeated approval,
/// changed parameters, expiry, reconnect and revocation all remain zero dispatch.
pub fn authorize(table: *const RequestTable, call: ParsedCall, live_scope: scope.Scope, members: []const Member, policy: Policy, ticket: ?*ApprovalTicket, now_ms: i64) !void {
    try preflight(table, call, live_scope, members);
    if (!try callNeedsApproval(call, policy, table.captured_scope.owner == .group)) return;
    const approved = ticket orelse return error.ToolApprovalRequired;
    if (approved.used) return error.ToolApprovalAlreadyUsed;
    if (!approved.approved) return error.ToolApprovalRequired;
    if (now_ms >= approved.expires_at_ms) return error.ToolApprovalExpired;
    if (!approved.owner.eql(table.captured_scope.owner) or !std.mem.eql(u8, &approved.arguments_hash, &call.arguments_hash) or approved.tool_id_hash != std.hash.Wyhash.hash(0, call.entry.definition.id) or approved.len != call.targets.len) return error.ToolApprovalChanged;
    for (call.targets.slice(), 0..) |id, index| {
        const target = entryTarget(call.entry, id).?;
        const frozen = approved.targets[index];
        if (!frozen.owner.eql(target.owner) or frozen.capability_revision != target.capability_revision or frozen.policy_revision != target.policy_revision or frozen.service_revision_hash != serviceRevisionHash(target.services)) return error.ToolApprovalChanged;
    }
    approved.used = true;
}

fn validateSchema(schema: std.json.Value, depth: usize) anyerror!void {
    if (depth > 12 or schema != .object) return error.InvalidToolSchema;
    const type_value = schema.object.get("type") orelse return error.InvalidToolSchema;
    if (type_value != .string) return error.InvalidToolSchema;
    const kinds = [_][]const u8{ "object", "array", "string", "integer", "number", "boolean", "null" };
    var supported = false;
    for (kinds) |kind| if (std.mem.eql(u8, type_value.string, kind)) {
        supported = true;
        break;
    };
    if (!supported) return error.InvalidToolSchema;
    const allowed = [_][]const u8{ "type", "properties", "required", "additionalProperties", "items", "minItems", "maxItems", "uniqueItems", "minLength", "maxLength", "minimum", "maximum", "enum", "description", "default", "title" };
    var fields = schema.object.iterator();
    while (fields.next()) |field| {
        var known = false;
        for (allowed) |key| if (std.mem.eql(u8, field.key_ptr.*, key)) {
            known = true;
            break;
        };
        if (!known) return error.UnsupportedToolSchema;
    }
    if (schema.object.get("properties")) |properties| {
        if (properties != .object) return error.InvalidToolSchema;
        var iterator = properties.object.iterator();
        while (iterator.next()) |property| try validateSchema(property.value_ptr.*, depth + 1);
    }
    if (schema.object.get("items")) |items| try validateSchema(items, depth + 1);
    if (schema.object.get("additionalProperties")) |additional| if (additional != .bool) return error.InvalidToolSchema;
    for ([_][]const u8{ "required", "enum" }) |key| if (schema.object.get(key)) |values| {
        if (values != .array) return error.InvalidToolSchema;
        if (std.mem.eql(u8, key, "required")) for (values.array.items) |value| {
            if (value != .string) return error.InvalidToolSchema;
        };
    };
    for ([_][]const u8{ "minItems", "maxItems", "minLength", "maxLength" }) |key| if (schema.object.get(key)) |value| if (value != .integer or value.integer < 0) return error.InvalidToolSchema;
    for ([_][]const u8{ "minimum", "maximum" }) |key| if (schema.object.get(key)) |value| if (value != .integer and value != .float) return error.InvalidToolSchema;
    if (schema.object.get("uniqueItems")) |value| if (value != .bool) return error.InvalidToolSchema;
}
fn number(value: std.json.Value) ?f64 {
    return switch (value) {
        .integer => |v| @floatFromInt(v),
        .float => |v| v,
        else => null,
    };
}
fn jsonEqual(a: std.json.Value, b: std.json.Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return if (number(a)) |left| if (number(b)) |right| left == right else false else false;
    return switch (a) {
        .null => true,
        .bool => |v| v == b.bool,
        .integer => |v| v == b.integer,
        .float => |v| v == b.float,
        .string => |v| std.mem.eql(u8, v, b.string),
        else => false,
    };
}
pub fn validateArguments(schema: std.json.Value, value: std.json.Value) !void {
    try validateValue(schema, value, 0);
}
fn validateValue(schema: std.json.Value, value: std.json.Value, depth: usize) anyerror!void {
    if (findArgumentIssue(schema, value, null, depth) != null) return error.InvalidToolArguments;
}

/// Normalize benign LLM JSON quirks before strict schema validation:
/// 1) Drop explicit `null` for optional declared properties (when schema type != "null").
/// 2) Coerce whole-number floats (e.g. 100.0) into integers when schema type == "integer".
/// Required fields, unknown fields, and non-integral floats remain strictly rejected.
pub fn normalizeArguments(schema: std.json.Value, value: *std.json.Value, allocator: std.mem.Allocator, depth: usize) anyerror!void {
    if (depth > 12 or schema != .object) return;
    const kind_val = schema.object.get("type") orelse return;
    if (kind_val != .string) return;
    const kind = kind_val.string;
    if (std.mem.eql(u8, kind, "integer") and value.* == .float) {
        const v = value.float;
        if (std.math.isFinite(v) and @trunc(v) == v and v >= -9223372036854775808.0 and v < 9223372036854775808.0) {
            value.* = .{ .integer = @intFromFloat(v) };
        }
        return;
    }
    if (std.mem.eql(u8, kind, "array") and value.* == .array) {
        if (schema.object.get("items")) |item_schema| {
            for (value.array.items) |*item| try normalizeArguments(item_schema, item, allocator, depth + 1);
        }
        return;
    }
    if (std.mem.eql(u8, kind, "object") and value.* == .object) {
        const properties = schema.object.get("properties") orelse return;
        if (properties != .object) return;
        const required = schema.object.get("required");
        var to_remove: std.ArrayList([]const u8) = .empty;
        defer to_remove.deinit(allocator);
        var it = value.object.iterator();
        while (it.next()) |field| {
            const key = field.key_ptr.*;
            const field_schema = properties.object.get(key) orelse continue;
            if (field.value_ptr.* == .null) {
                const is_null_type = if (field_schema == .object) if (field_schema.object.get("type")) |t| (t == .string and std.mem.eql(u8, t.string, "null")) else false else false;
                if (is_null_type) continue;
                var is_required = false;
                if (required) |req| if (req == .array) {
                    for (req.array.items) |req_key| {
                        if (req_key == .string and std.mem.eql(u8, req_key.string, key)) {
                            is_required = true;
                            break;
                        }
                    }
                };
                if (!is_required) try to_remove.append(allocator, key);
            } else {
                try normalizeArguments(field_schema, field.value_ptr, allocator, depth + 1);
            }
        }
        for (to_remove.items) |key| _ = value.object.swapRemove(key);
    }
}

pub const ArgumentIssue = struct {
    rule: []const u8,
    field: ?[]const u8 = null,
    expected: ?std.json.Value = null,
    allowed_fields: ?[]const []const u8 = null,
    hint: ?[]const u8 = null,
};
fn safeUnknownFieldName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64 or !std.ascii.isAlphabetic(name[0])) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}
fn validateFailureIssue(tool_id: []const u8, value: std.json.Value) ArgumentIssue {
    if (value == .object) {
        if (std.mem.eql(u8, tool_id, "list_remote_files") or std.mem.eql(u8, tool_id, "read_remote_file")) {
            if (value.object.get("path")) |p| if (p == .string and !std.mem.startsWith(u8, p.string, "/")) {
                return .{ .rule = "validation", .field = "path", .hint = "Absolute remote path must start with /." };
            };
        }
        if (std.mem.eql(u8, tool_id, "file.read_text") or std.mem.eql(u8, tool_id, "file.write_text") or std.mem.eql(u8, tool_id, "file.edit_text")) {
            if (value.object.get("path")) |p| if (p == .string and std.mem.indexOfAny(u8, p.string, "\x00\r\n") != null) {
                return .{ .rule = "validation", .field = "path", .hint = "Path must be a single line without control characters." };
            };
            if (value.object.get("mode")) |m| if (m == .string and std.mem.eql(u8, m.string, "replace") and value.object.get("expected_version") == null) {
                return .{ .rule = "required", .field = "expected_version", .hint = "mode=replace requires expected_version from a current read." };
            };
            if (value.object.get("offset")) |o| if (o == .integer and o.integer != 0 and value.object.get("expected_version") == null) {
                return .{ .rule = "required", .field = "expected_version", .hint = "Nonzero offset requires expected_version from the first page." };
            };
        }
        if (std.mem.eql(u8, tool_id, "bmc_ikvm.pointer")) {
            return .{ .rule = "validation", .field = "action", .hint = "Match fields to action: move/click need x,y (click accepts button and optional count 1..2); drag needs points (>=2); wheel needs steps_x or steps_y." };
        }
        if (std.mem.eql(u8, tool_id, "bmc_ikvm.keyboard")) {
            return .{ .rule = "validation", .field = "action", .hint = "Match fields to action: key needs keysym or key; chord needs keys or key_names; text needs printable US ASCII text with layout=us_ascii." };
        }
    }
    return .{ .rule = "validation", .hint = "Check tool argument constraints and mutually exclusive fields." };
}
fn findArgumentIssue(schema: std.json.Value, value: std.json.Value, scratch: ?std.mem.Allocator, depth: usize) ?ArgumentIssue {
    if (depth > 12) return .{ .rule = "maxDepth" };
    const kind = schema.object.get("type").?.string;
    const matches = if (std.mem.eql(u8, kind, "object")) value == .object else if (std.mem.eql(u8, kind, "array")) value == .array else if (std.mem.eql(u8, kind, "string")) value == .string else if (std.mem.eql(u8, kind, "integer")) value == .integer else if (std.mem.eql(u8, kind, "number")) number(value) != null else if (std.mem.eql(u8, kind, "boolean")) value == .bool else value == .null;
    if (!matches) return .{ .rule = "type", .expected = .{ .string = kind } };
    if (schema.object.get("enum")) |values| {
        var found = false;
        for (values.array.items) |candidate| if (jsonEqual(candidate, value)) {
            found = true;
            break;
        };
        if (!found) return .{ .rule = "enum", .expected = values };
    }
    if (number(value)) |numeric| {
        if (schema.object.get("minimum")) |min| if (numeric < number(min).?) return .{ .rule = "minimum", .expected = min };
        if (schema.object.get("maximum")) |max| if (numeric > number(max).?) return .{ .rule = "maximum", .expected = max };
    }
    if (value == .string) {
        if (!std.unicode.utf8ValidateSlice(value.string)) return .{ .rule = "utf8" };
        if (std.mem.indexOfScalar(u8, value.string, 0) != null) return .{ .rule = "nullByte" };
        const length = std.unicode.utf8CountCodepoints(value.string) catch return .{ .rule = "utf8" };
        if (schema.object.get("minLength")) |min| if (length < min.integer) return .{ .rule = "minLength", .expected = min };
        if (schema.object.get("maxLength")) |max| if (length > max.integer) return .{ .rule = "maxLength", .expected = max };
    }
    if (value == .array) {
        if (schema.object.get("minItems")) |min| if (value.array.items.len < min.integer) return .{ .rule = "minItems", .expected = min };
        if (schema.object.get("maxItems")) |max| if (value.array.items.len > max.integer) return .{ .rule = "maxItems", .expected = max };
        for (value.array.items, 0..) |item, index| {
            if (schema.object.get("items")) |item_schema| if (findArgumentIssue(item_schema, item, scratch, depth + 1)) |issue| return issue;
            if (schema.object.get("uniqueItems")) |unique| if (unique.bool) for (value.array.items[0..index]) |previous| if (jsonEqual(previous, item)) return .{ .rule = "uniqueItems" };
        }
    }
    if (value == .object) {
        if (schema.object.get("required")) |required| for (required.array.items) |key| if (value.object.get(key.string) == null) return .{ .rule = "required", .field = key.string };
        const properties = schema.object.get("properties");
        var iterator = value.object.iterator();
        while (iterator.next()) |field| {
            if (properties) |all| if (all.object.get(field.key_ptr.*)) |field_schema| {
                if (findArgumentIssue(field_schema, field.value_ptr.*, scratch, depth + 1)) |issue| {
                    var tagged = issue;
                    if (tagged.field == null) tagged.field = field.key_ptr.*;
                    return tagged;
                }
                continue;
            };
            if (schema.object.get("additionalProperties")) |additional| if (!additional.bool) {
                var allowed: ?[]const []const u8 = null;
                if (scratch) |a| if (properties) |all| if (all == .object) {
                    const keys = all.object.keys();
                    const count = @min(keys.len, 32);
                    if (a.alloc([]const u8, count)) |slice| {
                        @memcpy(slice, keys[0..count]);
                        allowed = slice;
                    } else |_| {}
                };
                return .{
                    .rule = "additionalProperties",
                    .field = if (safeUnknownFieldName(field.key_ptr.*)) field.key_ptr.* else null,
                    .allowed_fields = allowed,
                };
            };
        }
    }
    return null;
}

/// Generates wire definitions from the same captured table used for execution.
/// Target IDs, narrowed schemas and descriptions live in the caller allocator.
/// Descriptions project internal IDs to the final catalog's provider names.
pub fn providerDefinitions(table: *const RequestTable, allocator: std.mem.Allocator) ![]@import("provider.zig").ToolDefinition {
    const output = try allocator.alloc(@import("provider.zig").ToolDefinition, table.entries.len);
    for (table.entries, output) |entry, *definition| {
        const ids = try allocator.alloc(u64, entry.targets.len);
        for (entry.targets, ids) |target, *id| id.* = @backingInt(target.owner.session_id);
        definition.* = .{ .session_ids = ids, .authority = entry.authority, .dynamic = .{ .id = entry.definition.id, .name = entry.provider_name, .schema = try builtinTargetSchema(allocator, entry, ids), .description = entry.definition.description } };
    }
    for (output) |*definition| {
        definition.dynamic.?.description = try @import("provider.zig").projectToolNames(allocator, output, definition.dynamic.?.description);
    }
    return output;
}

/// Builtin tools advertise the same captured target bounds in every provider
/// path. Dispatch still validates the target binding, generation and live scope.
fn builtinTargetSchema(allocator: std.mem.Allocator, entry: Entry, ids: []const u64) ![]const u8 {
    if (entry.authority != .session_targets) return entry.definition.schema;
    return narrowSessionSchema(allocator, entry.definition.schema, ids);
}

/// Shared by captured builtin tools and the legacy provider wire adapter.
pub fn narrowSessionSchema(allocator: std.mem.Allocator, input: []const u8, ids: []const u64) ![]const u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, input, .{});
    defer parsed.deinit();
    var schema = parsed.value;
    const properties = schema.object.getPtr("properties") orelse return input;
    const targets = properties.object.getPtr("session_ids") orelse return input;
    const items = targets.object.getPtr("items") orelse return input;
    // Do not replace a plugin's own enum or remove any declared constraints.
    if (items.object.contains("enum")) return input;
    const a = parsed.arena.allocator();
    var allowed: std.array_list.Managed(std.json.Value) = .init(a);
    for (ids) |id| try allowed.append(if (std.math.cast(i64, id)) |value| .{ .integer = value } else .{ .number_string = try std.fmt.allocPrint(a, "{d}", .{id}) });
    try items.object.put(a, "enum", .{ .array = allowed });
    if (targets.object.getPtr("maxItems")) |maximum| if (maximum.* == .integer) {
        maximum.integer = @min(maximum.integer, @as(i64, @intCast(ids.len)));
    };
    return std.json.Stringify.valueAlloc(allocator, schema, .{});
}

fn terminalSourceSchema(allocator: std.mem.Allocator, input: []const u8, targets: []const TargetBinding, context: host.Context) ![]const u8 {
    const owners = try allocator.alloc(identity.SessionHandle, targets.len);
    defer allocator.free(owners);
    for (targets, owners) |target, *owner| owner.* = target.owner;
    return sessionSourceSchema(allocator, input, owners, context);
}

fn sessionSourceSchema(allocator: std.mem.Allocator, input: []const u8, owners: []const identity.SessionHandle, context: host.Context) ![]const u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, input, .{});
    defer parsed.deinit();
    var schema = parsed.value;
    const properties = schema.object.getPtr("properties") orelse return error.InvalidToolSchema;
    const source = properties.object.getPtr("session_ref") orelse return error.InvalidToolSchema;
    const a = parsed.arena.allocator();
    var references: std.array_list.Managed(std.json.Value) = .init(a);
    for (owners) |owner| try references.append(.{ .string = try @import("host_queries.zig").sessionRef(a, context, owner) });
    try source.object.put(a, "enum", .{ .array = references });
    return std.json.Stringify.valueAlloc(allocator, schema, .{});
}

pub fn cloneTable(input: *const RequestTable, allocator: std.mem.Allocator) !RequestTable {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const entries = try a.dupe(Entry, input.entries);
    for (entries) |*entry| {
        entry.definition = try copyDefinition(a, entry.definition);
        entry.provider_name = try a.dupe(u8, entry.provider_name);
        const targets = try a.dupe(TargetBinding, entry.targets);
        for (targets) |*target| {
            target.binding.plugin_id = try a.dupe(u8, target.binding.plugin_id);
            target.binding.definition_id = entry.definition.id;
            target.binding.required_services = try copyRequirements(a, target.binding.required_services);
            const copied = try a.dupe(services.Binding, target.services);
            for (copied) |*service| service.definition.key.name = try a.dupe(u8, service.definition.key.name);
            target.services = copied;
        }
        entry.targets = targets;
    }
    const owned_scope = try input.captured_scope.clone(a);
    return .{ .arena = arena, .captured_scope = owned_scope, .entries = entries, .host_context = input.host_context };
}

pub const DynamicInvocation = struct {
    workspace_revision: ?u64 = null,
    dispatch_fence: ?@import("provider.zig").DispatchFence = null,
    table: *const RequestTable,
    parsed: ParsedCall,
    turn_id: u64,
    call_id: []const u8,
    arguments: []const u8,
    operation_id: u64,
};
/// Main-thread facade implementations may marshal this synchronous call onto
/// their owner thread. The worker never accesses a SessionHost or UI root.
pub const Runtime = struct {
    context: *anyopaque,
    live_scope: *const fn (*anyopaque) anyerror!scope.Scope,
    live_members: *const fn (*anyopaque) anyerror![]const Member,
    current_policy: *const fn (*anyopaque) Policy,
    now_ms: *const fn (*anyopaque) i64,
    /// Blocks only in the caller's worker, respects token and deadline. Returning
    /// true is a user decision; authorize still checks all frozen facts again.
    approval: ?*const fn (*anyopaque, DynamicInvocation, *ApprovalTicket, ?*@import("provider.zig").CancelToken) anyerror!bool = null,
    operations: *@import("../host/operation_store.zig").Store,
    invoke: ?*const fn (*anyopaque, TargetBinding, Invocation, std.mem.Allocator, ?*@import("provider.zig").CancelToken) anyerror!ToolResult = null,

    pub fn execute(self: Runtime, invocation: DynamicInvocation, allocator: std.mem.Allocator, cancel: ?*@import("provider.zig").CancelToken) ![]ToolResult {
        if (invocation.dispatch_fence) |fence| try fence.check();
        const parsed = invocation.parsed;
        if (parsed.entry.authority != .session_targets) return error.InvalidHostAuthority;
        var ticket: ?ApprovalTicket = null;
        // No effects or approval prompts before complete group preflight.
        try preflight(invocation.table, parsed, try self.live_scope(self.context), try self.live_members(self.context));
        // Reserve all operation records before sending any group member.
        for (parsed.targets.slice()) |id| {
            const target = entryTarget(parsed.entry, id).?;
            const existing = self.operations.lookup(target.owner, invocation.operation_id);
            if (existing != null) return error.ToolOperationAlreadyRecorded;
        }
        var reserved: scope.Targets = .{};
        errdefer for (reserved.slice()) |id| {
            self.operations.cancel(entryTarget(parsed.entry, id).?.owner, invocation.operation_id) catch {};
        };
        for (parsed.targets.slice()) |id| {
            const target = entryTarget(parsed.entry, id).?;
            _ = try self.operations.beginNew(target.owner, invocation.operation_id, parsed.entry.definition.id, parsed.arguments_hash, target.policy_revision);
            reserved.ids[reserved.len] = id;
            reserved.len += 1;
        }
        var waited = false;
        while (true) {
            if (try callNeedsApproval(parsed, self.current_policy(self.context), invocation.table.captured_scope.owner == .group)) {
                ticket = try ApprovalTicket.waiting(invocation.table, parsed);
                if (!waited) for (parsed.targets.slice()) |id| {
                    const owner = entryTarget(parsed.entry, id).?.owner;
                    try self.operations.transition(owner, invocation.operation_id, .pending_approval, "");
                };
                waited = true;
                const ask = self.approval orelse return error.ToolApprovalRequired;
                if (!try ask(self.context, invocation, &ticket.?, cancel)) {
                    for (parsed.targets.slice()) |id| {
                        const owner = entryTarget(parsed.entry, id).?.owner;
                        try self.operations.transition(owner, invocation.operation_id, .rejected, "rejected");
                    }
                    return error.ToolApprovalRejected;
                }
                if (!ticket.?.policy_bypass) ticket.?.approve();
            }
            if (cancel) |token| if (token.isCancelled()) return error.CancelledBeforeDispatch;
            if (invocation.dispatch_fence) |fence| try fence.check();
            authorize(invocation.table, parsed, try self.live_scope(self.context), try self.live_members(self.context), self.current_policy(self.context), if (ticket) |*value| value else null, self.now_ms(self.context)) catch |err| switch (err) {
                // A concurrent auto -> confirm change must wait for a real user
                // decision, never turn an automatic bypass into a retained grant.
                error.ToolApprovalRequired => continue,
                else => return err,
            };
            break;
        }
        if (ticket != null) for (parsed.targets.slice()) |id| {
            const owner = entryTarget(parsed.entry, id).?.owner;
            try self.operations.transition(owner, invocation.operation_id, .approved, "");
        };
        const output = try allocator.alloc(ToolResult, parsed.targets.len);
        var initialized: usize = 0;
        errdefer {
            for (output[0..initialized]) |*result| result.deinit(allocator);
            allocator.free(output);
        }
        var uncertain = false;
        for (parsed.targets.slice(), output) |id, *result| {
            const target = entryTarget(parsed.entry, id).?;
            var selected = parsed;
            selected.targets.ids[0] = id;
            selected.targets.len = 1;
            const cancelled = if (cancel) |token| token.isCancelled() else false;
            const superseded = if (invocation.dispatch_fence) |fence| !fence.current(fence.context, fence.revision) else false;
            if (cancelled or uncertain or superseded) {
                try self.operations.cancel(target.owner, invocation.operation_id);
                try self.operations.resourcesReleased(target.owner, invocation.operation_id);
                result.* = .{ .status = .cancelled_unsent, .receipt = .{ .owner = target.owner, .operation_id = invocation.operation_id } };
                initialized += 1;
                continue;
            }
            result.* = self.dispatchTarget(invocation, selected, target, if (ticket) |value| value.approved else false, allocator, cancel) catch |err| {
                const stage = self.operations.lookup(target.owner, invocation.operation_id).?.stage;
                const was_sent = stage == .sent or stage == .verifying or stage == .outcome_unknown;
                try self.operations.cancel(target.owner, invocation.operation_id);
                uncertain = was_sent;
                result.* = try dispatchFailure(allocator, target.owner, invocation.operation_id, parsed.entry.definition.id, err, was_sent);
                initialized += 1;
                if (result.receipt.local_released) try self.operations.resourcesReleased(target.owner, invocation.operation_id);
                @import("tool_trace.zig").emit(.{ .event = "dynamic_result", .call_id = invocation.call_id, .tool_id = parsed.entry.definition.id, .owner = target.owner, .operation_id = invocation.operation_id, .status = result.status, .local_released = result.receipt.local_released, .remote_effect_unknown = result.receipt.remote_effect_unknown });
                continue;
            };
            initialized += 1;
            result.validate(target.owner, invocation.operation_id) catch |err| {
                try self.operations.cancel(target.owner, invocation.operation_id);
                return err;
            };
            const historical_unknown = self.operations.lookup(target.owner, invocation.operation_id).?.stage == .outcome_unknown;
            if ((if (cancel) |token| token.isCancelled() else false) or historical_unknown or result.status == .outcome_unknown or result.receipt.remote_effect_unknown or !result.receipt.local_released) {
                result.status = .outcome_unknown;
                result.receipt.remote_effect_unknown = true;
                try self.operations.cancel(target.owner, invocation.operation_id);
                uncertain = true;
            } else try self.operations.finish(target.owner, invocation.operation_id, result.status == .succeeded, @tagName(result.status));
            if (result.receipt.local_released) try self.operations.resourcesReleased(target.owner, invocation.operation_id);
            @import("tool_trace.zig").emit(.{ .event = "dynamic_result", .call_id = invocation.call_id, .tool_id = parsed.entry.definition.id, .owner = target.owner, .operation_id = invocation.operation_id, .status = result.status, .local_released = result.receipt.local_released, .remote_effect_unknown = result.receipt.remote_effect_unknown });
        }
        return output;
    }

    fn dispatchTarget(self: Runtime, invocation: DynamicInvocation, selected: ParsedCall, target: TargetBinding, approved: bool, allocator: std.mem.Allocator, cancel: ?*@import("provider.zig").CancelToken) !ToolResult {
        const grouped = invocation.table.captured_scope.owner == .group;
        var user_approved = approved;
        var pending_invocation = invocation;
        pending_invocation.parsed = selected;
        while (true) {
            if (cancel) |token| if (token.isCancelled()) return error.CancelledBeforeDispatch;
            if (invocation.dispatch_fence) |fence| try fence.check();
            try preflight(invocation.table, selected, try self.live_scope(self.context), try self.live_members(self.context));
            const needs_approval = try callNeedsApproval(selected, self.current_policy(self.context), grouped);
            if (needs_approval and !user_approved) {
                var ticket = try ApprovalTicket.waiting(invocation.table, selected);
                const stage = self.operations.lookup(target.owner, invocation.operation_id).?.stage;
                if (stage == .prepared) try self.operations.transition(target.owner, invocation.operation_id, .pending_approval, "");
                const ask = self.approval orelse return error.ToolApprovalRequired;
                if (!try ask(self.context, pending_invocation, &ticket, cancel)) return error.ToolApprovalRejected;
                user_approved = !ticket.policy_bypass;
                if (stage == .prepared) try self.operations.transition(target.owner, invocation.operation_id, .approved, "");
                continue;
            }
            const request: Invocation = .{ .owner = target.owner, .operation_id = invocation.operation_id, .call_id = invocation.call_id, .turn_id = invocation.turn_id, .tool_id = selected.entry.definition.id, .effect = selected.entry.definition.effect, .arguments = selected.json.value, .arguments_json = invocation.arguments, .arguments_hash = selected.arguments_hash, .user_approved = user_approved };
            if (self.invoke) |invoke| return invoke(self.context, target, request, allocator, cancel) catch |err| {
                if (err != error.ToolApprovalRequired or user_approved) return err;
                // Retry only the member the adapter proved it never sent.
                const stage = self.operations.lookup(target.owner, invocation.operation_id).?.stage;
                if (stage != .prepared and stage != .approved) return err;
                continue;
            };
            try markSent(self.operations, target.owner, invocation.operation_id, invocation.call_id, selected.entry.definition.id, selected.arguments_hash);
            return target.binding.handler(target.context, request, allocator);
        }
    }
};

// Controller preflight errors must reach both the result card and the model.
// In particular, approval does not imply a focused window or an input lease.
// Preserve the dispatch boundary: a handler failure after markSent is unknown.
fn dispatchFailure(allocator: std.mem.Allocator, owner: identity.SessionHandle, operation_id: u64, tool_id: []const u8, err: anyerror, started: bool) !ToolResult {
    const detail = if (!started) try @import("kvm_tool_feedback.zig").preflightBody(allocator, tool_id, @errorName(err), &.{@backingInt(owner.session_id)}) else null;
    const bytes = detail orelse try std.json.Stringify.valueAlloc(allocator, .{
        .error_code = @errorName(err),
        .stage = if (started) "dispatch" else "preflight",
        .side_effect_started = started,
        .remote_effect_unknown = started,
        .automatic_replay_allowed = false,
    }, .{});
    errdefer allocator.free(bytes);
    const blocks = try allocator.alloc(ContentBlock, 1);
    blocks[0] = .{ .structured = bytes };
    return .{ .status = if (started) .outcome_unknown else if (detail != null) .rejected else .cancelled_unsent, .blocks = blocks, .receipt = .{ .owner = owner, .operation_id = operation_id, .remote_effect_unknown = started } };
}

test "BMC AI preflight feedback never converts post dispatch uncertainty into unsent rejection" {
    const a = std.testing.allocator;
    const owner: identity.SessionHandle = .{ .session_id = @fromBackingInt(83), .generation = 1 };
    for ([_]bool{ false, true }) |started| {
        var result = try dispatchFailure(a, owner, 1, "bmc_ikvm.keyboard", error.WindowNotFocused, started);
        defer result.deinit(a);
        try std.testing.expectEqual(if (started) Status.outcome_unknown else Status.rejected, result.status);
        try std.testing.expectEqual(started, result.receipt.remote_effect_unknown);
        const body = try std.json.parseFromSlice(std.json.Value, a, result.blocks[0].structured, .{});
        defer body.deinit();
        try std.testing.expectEqual(started, body.value.object.get("side_effect_started").?.bool);
        if (!started) {
            try std.testing.expect(!body.value.object.get("dispatch").?.bool);
            try std.testing.expect(std.mem.indexOf(u8, body.value.object.get("next_step").?.string, "激活目标窗口") != null);
        }
    }
}

test {
    _ = @import("plugin_tools_tests.zig");
}

pub fn markSent(store: *@import("../host/operation_store.zig").Store, owner: identity.SessionHandle, operation_id: u64, call_id: []const u8, tool_id: []const u8, arguments_hash: [32]u8) !void {
    try store.markSent(owner, operation_id);
    @import("tool_trace.zig").emit(.{ .event = "dynamic_dispatch", .call_id = call_id, .tool_id = tool_id, .owner = owner, .operation_id = operation_id, .arguments_hash = std.fmt.bytesToHex(arguments_hash, .lower) });
}

test {
    _ = @import("plugin_gateway_live_tests.zig");
}

test "efficiency all session target schemas advertise captured ids without relaxing constraints" {
    const a = std.testing.allocator;
    const input = @import("../plugins/bmc_ikvm/tools.zig").screenshot_schema;
    const wire = try narrowSessionSchema(a, input, &.{171});
    defer a.free(wire);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, wire, .{});
    defer parsed.deinit();
    const targets = parsed.value.object.get("properties").?.object.get("session_ids").?.object;
    try std.testing.expectEqual(@as(i64, 1), targets.get("maxItems").?.integer);
    const ids = targets.get("items").?.object.get("enum").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), ids.len);
    try std.testing.expectEqual(@as(i64, 171), ids[0].integer);
}
