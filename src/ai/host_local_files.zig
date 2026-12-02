//! Host-local observations use the current conversation's authority and a
//! frozen path. They never masquerade as reads from a connection.
const std = @import("std");
const host = @import("host_tools.zig");
const provider = @import("provider.zig");
const paths = @import("../host/local_path.zig");
const reads = @import("../host/local_file_reads.zig");
const scanning = @import("../host/local_file_search.zig");
const workspace = @import("../host/local_workspace.zig");
const ConversationId = @import("../host/identity.zig").ConversationId;
const reference = @import("../host/local_file_reference.zig");
pub const openReference = reference.open;
const sealReference = reference.seal;

pub const path_fields = "\"path\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":4095},\"base_directory\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":4095,\"description\":\"Absolute Mac directory for a relative path. Omit with an absolute path, a ~/ path, or file_ref.\"}";
const scan_fields = path_fields ++ ",\"glob\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":256},\"cursor\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":8192},\"respect_ignores\":{\"type\":\"boolean\"}";
const Kind = enum { read, list, search };
pub const contributions = [_]host.Contribution{
    .{ .authority = .local_files, .definition = .{
        .id = "host.local_read_text",
        .description = "Read UTF-8 text from the Mac, independent of the bound connection. Supply path or an unchanged file_ref. Use next_offset or next_line with the returned version to continue, and never combine pages from different versions. Choose byte pagination with offset or line pagination with start_line and max_lines. Supply expected_version when offset is nonzero or start_line is greater than 1. Omit base_directory with file_ref. A relative path uses the local workspace unless base_directory is specified.",
        .schema = "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{" ++ path_fields ++ ",\"file_ref\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":8192},\"offset\":{\"type\":\"integer\",\"minimum\":0},\"start_line\":{\"type\":\"integer\",\"minimum\":1},\"max_lines\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":1000},\"max_bytes\":{\"type\":\"integer\",\"minimum\":4,\"maximum\":8192},\"expected_version\":{\"type\":\"string\",\"minLength\":68,\"maxLength\":68,\"description\":\"Use the exact zw1: version returned by the local read.\"}}}",
    } },
    .{ .authority = .local_files, .definition = .{
        .id = "host.local_list_files",
        .description = "List a directory on the Mac. Omit path to list the preferred local base, or supply a specific directory. Results are a bounded live scan; use next_cursor with the same path and filters.",
        .schema = "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{" ++ scan_fields ++ ",\"limit\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":32}}}",
    } },
    .{ .authority = .local_files, .definition = .{
        .id = "host.local_search_text",
        .description = "Search for literal UTF-8 text under a local directory. Send a JSON object with pattern (the text to find), and optionally path (the directory to search). The literal pattern must be one line and at most 256 UTF-8 bytes; use local_list_files to list a directory. Results include file versions and are a bounded live scan, not a stable snapshot. An incomplete scan does not prove there are no more matches.",
        .schema = "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{" ++ scan_fields ++ ",\"limit\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":16},\"pattern\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":256,\"description\":\"Literal text to find; path selects the directory. Use one line and at most 256 UTF-8 bytes.\"},\"context_lines\":{\"type\":\"integer\",\"minimum\":0,\"maximum\":2},\"follow_directory_symlinks\":{\"type\":\"boolean\"}},\"required\":[\"pattern\"]}",
    } },
};
const scoped_contributions = blk: {
    var scoped = contributions;
    const scope_description = "Paths must stay in the selected Mac workspace; no terminal is required. No home expansion, symlink traversal or mount traversal.";
    const path_schema = "\"path\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":4095}";
    const scan_schema = path_schema ++ ",\"glob\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":256},\"cursor\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":8192},\"respect_ignores\":{\"type\":\"boolean\"}";
    scoped[0].definition.description = scope_description ++ " Read UTF-8 text by path or an unchanged file_ref. Page using the returned version and next_offset or next_line.";
    scoped[0].definition.schema = "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{" ++ path_schema ++ ",\"file_ref\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":8192},\"offset\":{\"type\":\"integer\",\"minimum\":0},\"start_line\":{\"type\":\"integer\",\"minimum\":1},\"max_lines\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":1000},\"max_bytes\":{\"type\":\"integer\",\"minimum\":4,\"maximum\":8192},\"expected_version\":{\"type\":\"string\",\"minLength\":68,\"maxLength\":68}}}";
    scoped[1].definition.description = scope_description ++ " List entries; omit path for the selected root.";
    scoped[1].definition.schema = "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{" ++ scan_schema ++ ",\"limit\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":32}}}";
    scoped[2].definition.description = scope_description ++ " Search for literal one-line UTF-8 text. Results are a bounded live scan.";
    scoped[2].definition.schema = "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{" ++ scan_schema ++ ",\"limit\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":16},\"pattern\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":256},\"context_lines\":{\"type\":\"integer\",\"minimum\":0,\"maximum\":2}},\"required\":[\"pattern\"]}";
    break :blk scoped;
};

pub fn contributionsFor(scoped: bool) []const host.Contribution {
    return if (scoped) &scoped_contributions else &contributions;
}

fn classify(id: []const u8) ?Kind {
    for (contributions, std.enums.values(Kind)) |entry, kind| if (std.mem.eql(u8, id, entry.definition.id)) return kind;
    return null;
}
pub fn supports(id: []const u8) bool {
    return classify(id) != null;
}
pub const State = struct {
    workspace: workspace.Snapshot,
    cwd: ?[]const u8 = null,
    home: ?[]const u8 = null,
    app_data_root: ?[]const u8 = null,
    key: [32]u8,
    reference_key: ?[32]u8 = null,
    scoped_workspace: bool = false,
    /// Only foreground conversations mint refs bound to the selected root.
    bind_workspace_references: bool = false,
};

/// A read reference may locate a file but never authorize it. Scope-signed
/// refs additionally expire at a root revision change (even A→B→A).
pub fn workspaceReferenceKey(state: State) ?reference.Key {
    const key = state.reference_key orelse return null;
    if (state.workspace.availability != .ready) return null;
    const root = state.workspace.directory_identity orelse return null;
    var encoded: [24]u8 = undefined;
    std.mem.writeInt(u64, encoded[0..8], root.device, .little);
    std.mem.writeInt(u64, encoded[8..16], root.inode, .little);
    std.mem.writeInt(u64, encoded[16..24], state.workspace.revision, .little);
    var mac = std.crypto.auth.hmac.sha2.HmacSha256.init(&key);
    mac.update("ZeroWork selected workspace reference v1");
    mac.update(&encoded);
    var scoped_key: reference.Key = undefined;
    mac.final(&scoped_key);
    return scoped_key;
}

fn readReference(a: std.mem.Allocator, state: State, conversation: ConversationId, token: []const u8) !paths.Reference {
    if (state.bind_workspace_references) if (workspaceReferenceKey(state)) |scoped_key| {
        if (openReference(a, scoped_key, conversation, token)) |ref| return ref else |err| {
            if (err != error.InvalidFileReference) return err;
        }
    };
    // Legacy attachment/read locators retain read access through the normal
    // current path policy, but cannot stand in for a scoped mutation ref.
    return openReference(a, state.reference_key orelse return error.LocalFileReferenceUnavailable, conversation, token);
}

fn signReadReference(a: std.mem.Allocator, state: State, ref: paths.Reference) !?[]u8 {
    const root_key = if (state.bind_workspace_references and paths.withinWorkspace(state.workspace, ref.absolute)) workspaceReferenceKey(state) else null;
    const key = root_key orelse state.reference_key orelse return null;
    return try sealReference(a, key, ref);
}

const Args = struct {
    path: ?[]const u8 = null,
    base_directory: ?[]const u8 = null,
    file_ref: ?[]const u8 = null,
    offset: ?u64 = null,
    start_line: ?u64 = null,
    max_lines: ?u32 = null,
    max_bytes: usize = 4096,
    expected_version: ?[]const u8 = null,
    glob: ?[]const u8 = null,
    cursor: ?[]const u8 = null,
    respect_ignores: bool = true,
    limit: ?usize = null,
    pattern: ?[]const u8 = null,
    follow_directory_symlinks: bool = false,
    context_lines: u8 = 0,
};

pub fn usesPreferredBase(arguments: std.json.Value) bool {
    if (arguments != .object) return false;
    if (arguments.object.contains("file_ref") or arguments.object.contains("base_directory")) return false;
    const value = arguments.object.get("path") orelse return true;
    if (value != .string) return false;
    return !std.fs.path.isAbsolute(value.string) and !std.mem.startsWith(u8, value.string, "~/");
}

pub fn execute(allocator: std.mem.Allocator, io: std.Io, state: State, invocation: host.Invocation, cancel: ?*const provider.CancelToken) !host.Result {
    if (invocation.authority != .local_files) return error.InvalidHostAuthority;
    const kind = classify(invocation.tool_id) orelse return error.InvalidHostAuthority;
    if ((state.scoped_workspace or usesPreferredBase(invocation.arguments)) and invocation.workspace_revision != state.workspace.revision) return error.WorkspaceChanged;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const args = (try std.json.parseFromValue(Args, a, invocation.arguments, .{})).value;
    if (kind == .search) {
        const pattern = args.pattern orelse return error.InvalidArguments;
        reads.validatePattern(pattern) catch {
            const over_limit = pattern.len > reads.max_pattern_bytes;
            return result(allocator, invocation, .rejected, .{
                .error_code = "InvalidSearchPattern",
                .argument_issue = .{ .field = "pattern", .rule = if (over_limit) "maxBytes" else "singleLine", .expected = if (over_limit) @as(?usize, reads.max_pattern_bytes) else null },
                .side_effect_started = false,
                .local_released = true,
                .remote_effect_unknown = false,
            });
        };
    }
    const options: paths.Options = .{
        .path = args.path orelse if (kind == .read) null else ".",
        .file_ref = if (args.file_ref) |ref| try readReference(a, state, invocation.context.conversation_id, ref) else null,
        .base_directory = args.base_directory,
        .workspace = state.workspace,
        .local_cwd = state.cwd,
        .home = if (state.scoped_workspace) null else state.home,
        .scoped_workspace = state.scoped_workspace,
        .app_data_root = state.app_data_root,
        .conversation = invocation.context.conversation_id,
    };
    const target = paths.resolve(a, io, options, if (kind == .read) .file else .directory) catch |err| {
        const attempted = paths.attempt(a, options) catch null;
        return result(allocator, invocation, .failed, .{
            .error_code = @errorName(err),
            .requested_path = if (attempted) |value| value.requested else args.path,
            .attempted_path = if (attempted) |value| value.absolute else null,
            .base_directory = if (attempted) |value| value.base_directory else null,
        });
    };
    defer target.deinit(a, io);
    const uncancelled: provider.CancelToken = .{};
    const token = cancel orelse &uncancelled;
    if (kind == .list) {
        const page = scanning.list(a, io, &target, .{ .glob = args.glob, .cursor = args.cursor, .respect_ignores = args.respect_ignores, .limit = args.limit orelse scanning.default_entries }, state.key, token) catch |err| return failed(allocator, invocation, target.absolute, err);
        return result(allocator, invocation, .succeeded, page);
    }
    if (kind == .search) {
        const page = scanning.search(a, io, &target, .{ .pattern = args.pattern orelse return error.InvalidArguments, .glob = args.glob, .cursor = args.cursor, .respect_ignores = args.respect_ignores, .limit = args.limit orelse scanning.default_matches, .follow_directory_symlinks = !state.scoped_workspace and args.follow_directory_symlinks, .context_lines = args.context_lines }, state.key, token) catch |err| return failed(allocator, invocation, target.absolute, err);
        return result(allocator, invocation, .succeeded, page);
    }
    const page = reads.readText(a, io, &target, .{
        .offset = args.offset,
        .start_line = args.start_line,
        .max_lines = args.max_lines,
        .max_bytes = args.max_bytes,
        .expected_version = args.expected_version,
    }, token) catch |err| return failed(allocator, invocation, target.absolute, err);
    return result(allocator, invocation, .succeeded, .{
        .path = target.absolute,
        .requested_path = target.requested,
        .base_directory = target.base_directory,
        .resolution_source = target.source,
        .workspace_revision = target.workspace_revision,
        .text = page.bytes,
        .version = @as([]const u8, &page.version),
        .file_ref = if (page.file_ref) |ref| try signReadReference(a, state, ref) else null,
        .start_offset = page.start_offset,
        .end_offset = page.end_offset,
        .start_line = page.start_line,
        .end_line = page.end_line,
        .next_offset = page.next_offset,
        .next_line = page.next_line,
        .line_fragment = page.line_fragment,
        .total_bytes = page.total_bytes,
        .truncated = page.truncated,
    });
}

fn failed(a: std.mem.Allocator, invocation: host.Invocation, path: []const u8, err: anyerror) !host.Result {
    return result(a, invocation, if (err == error.Cancelled) .cancelled_unsent else .failed, .{ .error_code = @errorName(err), .path = path });
}

pub fn result(a: std.mem.Allocator, invocation: host.Invocation, status: @import("plugin_tools.zig").Status, body: anytype) !host.Result {
    const encoded = try std.json.Stringify.valueAlloc(a, body, .{});
    errdefer a.free(encoded);
    if (encoded.len > 60 * 1024) return error.ResultLimit;
    const blocks = try a.alloc(host.Block, 1);
    blocks[0] = .{ .structured = encoded };
    return .{ .status = status, .blocks = blocks, .receipt = .{
        .conversation_id = invocation.context.conversation_id,
        .task_id = invocation.context.task_id,
        .operation_id = invocation.operation_id,
        .binding_revision = invocation.context.binding_revision,
    } };
}

test "selected workspace local file reference expires when root or revision changes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const conversation: ConversationId = .{ .bytes = @splat(1) };
    var state: State = .{
        .workspace = .{ .revision = 2, .availability = .ready, .directory = "/fixture/a", .resolved_directory = "/fixture/a", .directory_identity = .{ .device = 1, .inode = 4 } },
        .key = @splat(0),
        .reference_key = @splat(7),
        .scoped_workspace = true,
        .bind_workspace_references = true,
    };
    const token = (try signReadReference(a, state, .{
        .conversation = conversation,
        .requested = "file",
        .absolute = "/fixture/a/file",
        .identity = .{ .device = 1, .inode = 5 },
    })).?;
    try std.testing.expectEqualStrings("/fixture/a/file", (try readReference(a, state, conversation, token)).absolute);
    try std.testing.expectError(error.InvalidFileReference, openReference(a, state.reference_key.?, conversation, token));
    state.workspace.directory_identity.?.inode += 1;
    try std.testing.expectError(error.InvalidFileReference, readReference(a, state, conversation, token));
    state.workspace.directory_identity.?.inode -= 1;
    state.workspace.revision += 2;
    try std.testing.expectError(error.InvalidFileReference, readReference(a, state, conversation, token));
}

test "v0.4.3 local file references cannot be moved to another conversation" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const conversation: ConversationId = .{ .bytes = @splat(1) };
    const token = try sealReference(a, @splat(7), .{
        .conversation = conversation,
        .requested = "foo",
        .absolute = "/tmp/foo",
        .identity = .{ .device = 4, .inode = 5 },
    });
    try std.testing.expectEqualStrings("/tmp/foo", (try openReference(a, @splat(7), conversation, token)).absolute);
    try std.testing.expectError(error.InvalidFileReference, openReference(a, @splat(7), .{ .bytes = @splat(2) }, token));
    try std.testing.expectError(error.InvalidFileReference, openReference(a, @splat(8), conversation, token));
}

test "tool diagnostics local search rejects multiline and UTF-8 byte overflow before resolving path" {
    const a = std.testing.allocator;
    const identity = @import("../host/identity.zig");
    const context: host.Context = .{ .conversation_id = identity.ConversationId.generate(), .task_id = identity.TaskId.generate(), .binding = .{ .group = 7 }, .binding_revision = 2, .grant_revision = 3 };
    const cases = .{
        .{ "{\"pattern\":\"第一行\\n第二行\",\"path\":\"/nonexistent-fixture-path\"}", "singleLine" },
        .{ "{\"pattern\":\"" ++ "字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字字" ++ "\",\"path\":\"/nonexistent-fixture-path\"}", "maxBytes" },
    };
    inline for (cases) |case| {
        const parsed = try std.json.parseFromSlice(std.json.Value, a, case[0], .{});
        defer parsed.deinit();
        var value = try execute(a, std.testing.io, .{ .workspace = .{}, .key = @splat(0) }, .{
            .context = context,
            .authority = .local_files,
            .operation_id = 1,
            .turn_id = 1,
            .call_id = "pattern-issue",
            .tool_id = "host.local_search_text",
            .arguments = parsed.value,
            .arguments_json = case[0],
            .arguments_hash = @splat(0),
            .canonical_arguments_hash = @splat(0),
        }, null);
        defer value.deinit(a);
        try std.testing.expectEqual(.rejected, value.status);
        try std.testing.expect(!value.receipt.side_effect_started and value.receipt.local_released and !value.receipt.remote_effect_unknown);
        try std.testing.expect(std.mem.indexOf(u8, value.blocks[0].structured, case[1]) != null);
        try std.testing.expect(std.mem.indexOf(u8, value.blocks[0].structured, "/nonexistent-fixture-path") == null);
    }
}
