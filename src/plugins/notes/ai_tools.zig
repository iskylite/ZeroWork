//! Built-in notes capabilities, restricted to each library's explicit assistant
//! permissions. Assistant mutations only create or update note contents.
const std = @import("std");
const host = @import("../../ai/host_tools.zig");
const assets = @import("assets.zig");
const local_files = @import("local_files.zig");
const md_file_io = @import("../markdown_file/file_io.zig");
const query = @import("queries.zig");
const Allocator = std.mem.Allocator;

const id_schema = "{\"type\":\"string\",\"minLength\":32,\"maxLength\":32}";
const library = "\"library_id\":" ++ id_schema;
const folder = "\"folder_id\":" ++ id_schema;
const note = "\"note_id\":" ++ id_schema;
const revision = "\"expected_revision\":{\"type\":\"integer\",\"minimum\":1}";
const cursor = "\"cursor\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":64}";
const title = "\"title\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":120}";
const body_schema = "\"body_md\":{\"type\":\"string\",\"maxLength\":8388608}";
const object = "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{";

pub const contributions = [_]host.Contribution{
    tool(.list, "Browse authorized notes in three steps: {} lists libraries. Supply only library_id from that result to list the library root. To open a subfolder, supply its exact returned folder_id together with its library_id. Do not send root, an empty string, null, a name, a path, or a guessed ID. For pagination pass the returned cursor with the original scope.", object ++ library ++ ",\"folder_id\":{\"type\":\"string\",\"minLength\":32,\"maxLength\":32,\"description\":\"Omit for library root; only use an exact folder_id previously returned by host.notes_list. Requires library_id.\"}," ++ cursor ++ "}}"),
    tool(.search, "Find committed notes by short literal keywords, such as a configuration name or two Chinese characters. Results include source_ref for citation.", object ++ "\"query\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":256},\"library_ids\":{\"type\":\"array\",\"maxItems\":64,\"uniqueItems\":true,\"items\":" ++ id_schema ++ "}," ++ folder ++ "," ++ cursor ++ ",\"limit\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":20}},\"required\":[\"query\"]}"),
    tool(.read, "Read committed Markdown from an authorized note. For zerowork://note/<library_id>/<note_id> links always supply BOTH IDs; never look up by title or retry without library_id. A nonzero start_byte requires expected_revision. To continue, use the returned next_byte and revision.", object ++ library ++ "," ++ note ++ "," ++ revision ++ ",\"start_byte\":{\"type\":\"integer\",\"minimum\":0},\"max_bytes\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":32768}},\"required\":[\"note_id\"]}"),
    tool(.read_image, "Read one image explicitly referenced by the committed, authorized note at expected_revision.", object ++ note ++ "," ++ revision ++ ",\"asset_ref\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":128}},\"required\":[\"note_id\",\"expected_revision\",\"asset_ref\"]}"),
    tool(.create, "Create a note with Markdown content inside an existing library whose ai_writable is true. An optional folder_id must already exist in that library. Each tool call accepts up to 512 KiB of JSON arguments; for larger notes create first and append with host.notes_update (mode=\"append\"). This cannot create libraries or folders.", object ++ library ++ "," ++ folder ++ "," ++ title ++ "," ++ body_schema ++ "},\"required\":[\"library_id\",\"title\"]}"),
    tool(.update, "Replace or append to an existing note's Markdown content in a writable library (set mode=\"append\" to append instead of replacing the entire body). Read the note first and pass its expected_revision; read_only notes cannot be changed. Each tool call accepts up to 512 KiB of JSON arguments. This cannot delete, move, or unlock notes or modify libraries.", object ++ library ++ "," ++ note ++ "," ++ revision ++ "," ++ title ++ "," ++ body_schema ++ ",\"mode\":{\"type\":\"string\",\"enum\":[\"replace\",\"append\"],\"description\":\"Defaults to replace; use append to add body_md to the end of the existing note.\"}},\"required\":[\"library_id\",\"note_id\",\"expected_revision\",\"title\",\"body_md\"]}"),
};

const text_contributions = contributions[0..3].* ++ contributions[4..].*;

const Kind = enum {
    list,
    search,
    read,
    read_image,
    create,
    update,

    fn mutates(self: Kind) bool {
        return self == .create or self == .update;
    }
};
fn tool(comptime kind: Kind, description: []const u8, schema: []const u8) host.Contribution {
    return .{ .authority = .conversation_context, .definition = .{
        .id = "host.notes_" ++ @tagName(kind),
        .description = description,
        .schema = schema,
        .max_argument_bytes = if (kind.mutates()) 512 * 1024 else 64 * 1024,
        .effect = if (kind.mutates()) .resource_write else if (kind == .read_image) .observe_image else .read_state,
        .approval_policy = if (kind.mutates()) .confirm else .read_only,
    } };
}

fn kindFor(id: []const u8) ?Kind {
    return std.meta.stringToEnum(Kind, std.mem.cutPrefix(u8, id, "host.notes_") orelse return null);
}

pub fn supports(id: []const u8) bool {
    return kindFor(id) != null;
}

pub fn available(queries: query.Queries, a: Allocator, vision: bool) ![]const host.Contribution {
    if (!try queries.hasReadableLibrary(a, null)) return &.{};
    if (try queries.hasWritableLibrary(a, null)) return if (vision) &contributions else &text_contributions;
    return contributions[0 .. @as(usize, 4) - @intFromBool(!vision)];
}

pub const Validate = struct {
    context: *anyopaque,
    run: *const fn (*anyopaque) anyerror!void,
};

/// Uses the caller's operation arena for target and detail. This preflight only
/// prepares review text; the Store repeats every permission check at commit.
pub fn prepareWrite(queries: query.Queries, invocation: host.Invocation, a: Allocator) !@import("../../ai/host_approval.zig").Subject {
    if (invocation.authority != .conversation_context) return error.InvalidHostAuthority;
    const kind = kindFor(invocation.tool_id) orelse return error.ToolNotAvailable;
    if (!kind.mutates()) return error.ToolNotAvailable;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const create_args = if (kind == .create) try parse(query.CreateArgs, scratch, invocation.arguments) else null;
    const update_args = if (kind == .update) try parse(query.UpdateArgs, scratch, invocation.arguments) else null;
    const library_id = if (create_args) |args| args.library_id else update_args.?.library_id;
    const draft_title = if (create_args) |args| args.title else update_args.?.title;
    const body_md = if (create_args) |args| args.body_md else update_args.?.body_md;
    const model = @import("model.zig");
    if (!library_id.valid()) return error.InvalidArguments;
    if (kind == .create and local_files.isLocalLibrary(library_id)) return error.Unavailable;
    const clean_title = try model.normalizeName(draft_title, model.max_title);
    if (body_md.len > @import("store.zig").max_note_bytes) return error.RecordTooLarge;
    if (!std.unicode.utf8ValidateSlice(body_md)) return error.InvalidBody;
    var library_record = try queries.store.loadLibrary(scratch, library_id, .active);
    defer library_record.deinit();
    const metadata = library_record.value;
    if (!metadata.ai_readable or !metadata.ai_writable) return error.Unavailable;
    const target = if (create_args) |args| blk: {
        if (args.folder_id) |id| if (!id.valid()) return error.InvalidArguments;
        if (!metadata.folderVisible(args.folder_id)) return error.Unavailable;
        break :blk try std.fmt.allocPrint(a, "{s} / {s}", .{ metadata.name, clean_title });
    } else blk: {
        const args = update_args.?;
        if (!args.note_id.valid() or args.expected_revision == 0) return error.InvalidArguments;
        var record = try queries.store.loadNote(scratch, .{ .library_id = library_id, .note_id = args.note_id }, .active);
        defer record.deinit();
        if (record.value.read_only) return error.ReadOnly;
        if (record.value.revision != args.expected_revision) return error.RevisionChanged;
        break :blk try std.fmt.allocPrint(a, "{s} / {s}", .{ metadata.name, record.value.title });
    };
    errdefer a.free(target);
    var end = @min(body_md.len, 48 * 1024);
    while (end < body_md.len and end > 0 and body_md[end] & 0xc0 == 0x80) end -= 1;
    const detail = try std.fmt.allocPrint(a, "标题：{s}\n\n{s}{s}", .{
        clean_title,
        body_md[0..end],
        if (end != body_md.len) "\n\n（内容较长，以上为部分预览；批准后将写入完整正文。）" else "",
    });
    return .{
        .kind = .notes,
        .target = target,
        .detail = detail,
        .impact = if (kind == .create)
            "将在此笔记库中新建笔记并填充正文。"
        else if (update_args != null and update_args.?.mode == .append)
            "将把以上内容追加到此笔记末尾。"
        else
            "将替换此笔记的标题和完整正文。",
    };
}

pub fn execute(queries: query.Queries, invocation: host.Invocation, a: Allocator, cancel: ?*const query.CancelToken, validate: ?Validate) !host.Result {
    if (invocation.authority != .conversation_context) return error.InvalidHostAuthority;
    const kind = kindFor(invocation.tool_id) orelse return error.ToolNotAvailable;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    if (kind.mutates()) {
        // Validate the current host authority before any side effect. Storage
        // checks library authorization again under its commit lock.
        const create_args = if (kind == .create) try parse(query.CreateArgs, scratch, invocation.arguments) else null;
        const update_args = if (kind == .update) try parse(query.UpdateArgs, scratch, invocation.arguments) else null;
        var response = try PreparedWriteResult.init(a, invocation);
        errdefer response.result.deinit(a);
        if (validate) |callback| try callback.run(callback.context);
        const receipt = if (create_args) |args| try queries.create(args, cancel) else try queries.update(update_args.?, cancel);
        return response.finish(receipt);
    }
    var guard: query.Guard = undefined;
    var result = switch (kind) {
        .list => try text(a, invocation, try queries.list(scratch, .assistant, try parse(query.ListArgs, scratch, invocation.arguments), cancel), &guard),
        .search => try text(a, invocation, try queries.search(scratch, .assistant, try parse(query.SearchArgs, scratch, invocation.arguments), cancel), &guard),
        .read => try text(a, invocation, try queries.read(scratch, .assistant, try parse(query.ReadArgs, scratch, invocation.arguments), cancel), &guard),
        .read_image => try image(queries, a, scratch, invocation, cancel, &guard),
        .create, .update => unreachable,
    };
    errdefer result.deinit(a);
    if (validate) |callback| try callback.run(callback.context);
    try queries.revalidate(.assistant, guard, cancel);
    const packet = try a.create(Delivery);
    errdefer a.destroy(packet);
    packet.* = .{
        .queries = queries,
        .guard = .{ .access = guard.access, .target = guard.target, .fences = try a.dupe(@import("store.zig").QueryFence, guard.fences) },
    };
    result.delivery_check = .{ .context = packet, .verify = Delivery.verify, .release = Delivery.release };
    return result;
}

const Delivery = struct {
    queries: query.Queries,
    guard: query.Guard,

    fn verify(raw: *anyopaque) !void {
        const self: *Delivery = @ptrCast(@alignCast(raw));
        try self.queries.revalidate(.assistant, self.guard, null);
    }

    fn release(raw: *anyopaque, a: Allocator) void {
        const self: *Delivery = @ptrCast(@alignCast(raw));
        a.free(self.guard.fences);
        a.destroy(self);
    }
};

fn parse(comptime T: type, a: Allocator, value: std.json.Value) !T {
    return std.json.parseFromValueLeaky(T, a, value, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidArguments,
    };
}

fn success(invocation: host.Invocation) host.Result {
    return .{ .status = .succeeded, .receipt = .{
        .conversation_id = invocation.context.conversation_id,
        .task_id = invocation.context.task_id,
        .binding_revision = invocation.context.binding_revision,
        .operation_id = invocation.operation_id,
    } };
}

fn text(a: Allocator, invocation: host.Invocation, checked: anytype, guard: *query.Guard) !host.Result {
    const body = try std.json.Stringify.valueAlloc(a, checked.value, .{});
    errdefer a.free(body);
    if (body.len > 64 * 1024) return error.ResultLimit;
    const blocks = try a.alloc(host.Block, 1);
    blocks[0] = .{ .structured = body };
    guard.* = checked.guard;
    var result = success(invocation);
    result.blocks = blocks;
    return result;
}

/// Reserve the entire acknowledgement before committing. Formatting IDs and
/// the bounded revision cannot allocate or fail after the note is written.
const PreparedWriteResult = struct {
    result: host.Result,
    buffer: []u8,

    fn init(a: Allocator, invocation: host.Invocation) !PreparedWriteResult {
        const blocks = try a.alloc(host.Block, 1);
        errdefer a.free(blocks);
        const buffer = try a.alloc(u8, "{\"library_id\":\"\",\"note_id\":\"\",\"revision\":}".len + 32 + 32 + 20);
        blocks[0] = .{ .structured = buffer };
        var result = success(invocation);
        result.blocks = blocks;
        return .{ .result = result, .buffer = buffer };
    }

    fn finish(self: *PreparedWriteResult, receipt: query.WriteResult) host.Result {
        // Keep the whole allocation in the owned block; trailing JSON
        // whitespace accounts for shorter decimal revisions without resizing.
        @memset(self.buffer, ' ');
        _ = std.fmt.bufPrint(self.buffer, "{{\"library_id\":\"{s}\",\"note_id\":\"{s}\",\"revision\":{d}}}", .{
            std.fmt.bytesToHex(receipt.library_id.bytes, .lower),
            std.fmt.bytesToHex(receipt.note_id.bytes, .lower),
            receipt.revision,
        }) catch unreachable;
        self.result.receipt.side_effect_started = true;
        return self.result;
    }
};

fn image(queries: query.Queries, a: Allocator, scratch: Allocator, invocation: host.Invocation, cancel: ?*const query.CancelToken, guard: *query.Guard) !host.Result {
    const args = try parse(query.ImageArgs, scratch, invocation.arguments);
    const checked = try queries.prepareImage(scratch, .assistant, args, cancel);
    const never_cancel: query.CancelToken = .{};
    var reference = if (local_files.isLocalLibrary(checked.value.key.library_id)) blk: {
        const file_path = try queries.store.resolveLocalFilePath(scratch, checked.value.key.note_id);
        const dir = std.fs.path.dirname(file_path) orelse "/";
        const loaded = md_file_io.readRelativeImage(queries.store.io, scratch, dir, checked.value.asset_ref) catch return error.Unavailable;
        const ContentRef = @import("../../ai/image_attachments.zig").ContentRef;
        const now_ms = std.Io.Clock.real.now(queries.store.io).toMilliseconds();
        break :blk ContentRef.create(a, checked.value.asset_ref, loaded.bytes, now_ms, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.Unavailable,
        };
    } else try assets.readReferenced(a, queries.store, checked.value.key.library_id, checked.value.body_md, checked.value.asset_ref, cancel orelse &never_cancel, .{});
    errdefer reference.release();
    const images = try a.alloc(@TypeOf(reference), 1);
    images[0] = reference;
    guard.* = checked.guard;
    var result = success(invocation);
    result.images = images;
    return result;
}

test "notes host tools hide unavailable libraries and revoke a prepared result" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try @import("store.zig").Store.init(a, io, tmp.dir);
    defer store.deinit();
    const library_id = try store.createLibrary("工作");
    const key = try store.createNote(library_id, null, "约定");
    _ = try store.changeNote(key, 1, .{ .save = .{ .title = "约定", .body_md = "证书续期" } });
    const queries: query.Queries = .{ .store = &store };
    try std.testing.expectEqual(@as(usize, 0), (try available(queries, a, true)).len);

    const payload = try std.json.Stringify.valueAlloc(a, .{ .note_id = key.note_id }, .{});
    defer a.free(payload);
    const args = try std.json.parseFromSlice(std.json.Value, a, payload, .{});
    defer args.deinit();
    const invocation: host.Invocation = .{
        .context = .{ .conversation_id = .{ .bytes = @splat(1) }, .task_id = .{ .bytes = @splat(2) }, .binding = .{ .session = 1 }, .binding_revision = 1, .grant_revision = 1 },
        .authority = .conversation_context,
        .operation_id = 1,
        .turn_id = 1,
        .call_id = "call",
        .tool_id = contributions[@backingInt(Kind.read)].definition.id,
        .arguments = args.value,
        .arguments_json = payload,
        .arguments_hash = @splat(0),
        .canonical_arguments_hash = @splat(0),
    };
    try std.testing.expectError(error.Unavailable, execute(queries, invocation, a, null, null));
    _ = try store.changeLibrary(library_id, 1, .{ .ai_readable = true });
    try std.testing.expectEqual(@as(usize, 3), (try available(queries, a, false)).len);
    try std.testing.expectEqual(@as(usize, 4), (try available(queries, a, true)).len);
    var result = try execute(queries, invocation, a, null, null);
    var result_owned = true;
    defer if (result_owned) result.deinit(a);
    try result.validate(invocation.context, invocation.operation_id);
    try std.testing.expect(std.mem.indexOf(u8, result.blocks[0].structured, "证书续期") != null);
    const loop_mod = @import("../../ai/tool_loop.zig");
    var loop = loop_mod.Loop.init(a, .{ .owner = invocation.context.binding, .members = .{} }, invocation.turn_id, .{});
    defer loop.deinit();
    try loop.start(.{ .model = "fixture", .system = "", .messages = &.{} });
    try loop.messages.append(loop.arena.allocator(), .{ .role = .tool, .content = result.blocks[0].structured, .tool_call_id = invocation.call_id });
    try loop.records.append(loop.arena.allocator(), .{
        .key = .{ .owner = invocation.context.binding, .turn_id = invocation.turn_id, .call_id = invocation.call_id },
        .name = invocation.tool_id,
        .arguments = invocation.arguments_json,
        .arguments_hash = invocation.arguments_hash,
        .host_result = result,
    });
    result_owned = false;
    const allowed_wire = try loop.nextRequest();
    try std.testing.expect(std.mem.indexOf(u8, allowed_wire.messages[0].content, "证书续期") != null);

    const Revoke = struct {
        store: *@import("store.zig").Store,
        library_id: @import("model.zig").LibraryId,

        fn run(raw: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            _ = try self.store.changeLibrary(self.library_id, 2, .{ .ai_readable = false });
        }
    };
    var revoke: Revoke = .{ .store = &store, .library_id = library_id };
    try std.testing.expectError(error.Unavailable, execute(queries, invocation, a, null, .{ .context = &revoke, .run = Revoke.run }));
    const delivery = result.delivery_check.?;
    try std.testing.expectError(error.Unavailable, delivery.verify(delivery.context));
    const blocked_wire = try loop.nextRequest();
    try std.testing.expectEqualStrings("{\"status\":\"rejected\",\"error_code\":\"Unavailable\"}", blocked_wire.messages[0].content);
}

fn fixtureInvocation(id: []const u8, payload: []const u8, arguments: std.json.Value) host.Invocation {
    return .{
        .context = .{ .conversation_id = .{ .bytes = @splat(1) }, .task_id = .{ .bytes = @splat(2) }, .binding = .{ .session = 1 }, .binding_revision = 1, .grant_revision = 1 },
        .authority = .conversation_context,
        .operation_id = 1,
        .turn_id = 1,
        .call_id = "call",
        .tool_id = id,
        .arguments = arguments,
        .arguments_json = payload,
        .arguments_hash = @splat(0),
        .canonical_arguments_hash = @splat(0),
    };
}

fn fixtureExecute(queries: query.Queries, id: []const u8, args: anytype, cancel: ?*const query.CancelToken, validate: ?Validate) !host.Result {
    const a = std.testing.allocator;
    const payload = try std.json.Stringify.valueAlloc(a, args, .{});
    defer a.free(payload);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, payload, .{});
    defer parsed.deinit();
    return execute(queries, fixtureInvocation(id, payload, parsed.value), a, cancel, validate);
}

fn fixturePrepareWrite(queries: query.Queries, arena: Allocator, id: []const u8, args: anytype) !@import("../../ai/host_approval.zig").Subject {
    const payload = try std.json.Stringify.valueAlloc(arena, args, .{});
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, payload, .{});
    return prepareWrite(queries, fixtureInvocation(id, payload, parsed.value), arena);
}

test "notes host tools prepare exact writable note review without committing and bound UTF8 previews" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try @import("store.zig").Store.init(a, std.testing.io, tmp.dir);
    defer store.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const queries: query.Queries = .{ .store = &store };
    const library_id = try store.createLibrary("资料");
    const key = try store.createNote(library_id, null, "原文档");
    const create: query.CreateArgs = .{ .library_id = library_id, .title = "新文档", .body_md = "# 正文" };
    try std.testing.expectError(error.Unavailable, fixturePrepareWrite(queries, alloc, "host.notes_create", create));
    _ = try store.changeLibrary(library_id, 1, .{ .ai_writable = true });
    const new_subject = try fixturePrepareWrite(queries, alloc, "host.notes_create", create);
    try std.testing.expectEqual(@import("../../ai/host_approval.zig").SubjectKind.notes, new_subject.kind);
    try std.testing.expectEqualStrings("资料 / 新文档", new_subject.target);
    try std.testing.expect(std.mem.indexOf(u8, new_subject.detail, create.body_md) != null);
    try std.testing.expect(std.mem.indexOf(u8, new_subject.impact, "新建") != null);
    var update: query.UpdateArgs = .{ .library_id = library_id, .note_id = key.note_id, .expected_revision = 1, .title = "新标题", .body_md = "新正文" };
    const changed_subject = try fixturePrepareWrite(queries, alloc, "host.notes_update", update);
    try std.testing.expectEqualStrings("资料 / 原文档", changed_subject.target);
    try std.testing.expect(std.mem.indexOf(u8, changed_subject.detail, update.title) != null);
    try std.testing.expect(std.mem.indexOf(u8, changed_subject.impact, "完整正文") != null);
    update.expected_revision = 2;
    try std.testing.expectError(error.RevisionChanged, fixturePrepareWrite(queries, alloc, "host.notes_update", update));
    try std.testing.expectError(error.Unavailable, fixturePrepareWrite(queries, alloc, "host.notes_create", query.CreateArgs{ .library_id = library_id, .folder_id = @import("model.zig").FolderId.generate(), .title = "未知目录" }));
    try std.testing.expectError(error.InvalidArguments, fixturePrepareWrite(queries, alloc, "host.notes_create", .{ .library_id = library_id, .title = "错误参数", .delete = true }));
    const long_body = try alloc.alloc(u8, 1 + 17000 * "文".len);
    long_body[0] = 'a';
    for (0..17000) |i| @memcpy(long_body[1 + i * "文".len ..][0.."文".len], "文");
    const long_subject = try fixturePrepareWrite(queries, alloc, "host.notes_create", query.CreateArgs{ .library_id = library_id, .title = "长正文", .body_md = long_body });
    try std.testing.expect(std.unicode.utf8ValidateSlice(long_subject.detail));
    try std.testing.expect(long_subject.detail.len < 50 * 1024);
    try std.testing.expect(std.mem.indexOf(u8, long_subject.detail, "部分预览") != null);
    _ = try store.changeNote(key, 1, .{ .lock = .{ .title = "原文档", .body_md = "原正文" } });
    try std.testing.expectError(error.ReadOnly, fixturePrepareWrite(queries, alloc, "host.notes_update", update));
    _ = try store.changeLibrary(library_id, 2, .{ .ai_writable = false });
    try std.testing.expectError(error.Unavailable, fixturePrepareWrite(queries, alloc, "host.notes_update", update));
    const ids = try store.listNoteIds(a, library_id, .active);
    defer a.free(ids);
    try std.testing.expectEqual(@as(usize, 1), ids.len);
    var saved = try store.loadNote(a, key, .active);
    defer saved.deinit();
    try std.testing.expectEqualStrings("原文档", saved.value.title);
    try std.testing.expectEqualStrings("原正文", saved.value.body_md);
}

test "notes host tools advertise writes only with explicit library permission" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try @import("store.zig").Store.init(a, std.testing.io, tmp.dir);
    defer store.deinit();
    const queries: query.Queries = .{ .store = &store };
    const library_id = try store.createLibrary("资料");
    _ = try store.changeLibrary(library_id, 1, .{ .ai_readable = true });
    for (try available(queries, a, true)) |entry| try std.testing.expect(entry.definition.effect != .resource_write);
    _ = try store.changeLibrary(library_id, 2, .{ .ai_writable = true });
    try std.testing.expectEqual(@as(usize, 6), (try available(queries, a, true)).len);
    const text_only = try available(queries, a, false);
    try std.testing.expectEqual(@as(usize, 5), text_only.len);
    var mutations: usize = 0;
    for (text_only) |entry| {
        try std.testing.expect(!std.mem.eql(u8, entry.definition.id, "host.notes_read_image"));
        if (entry.definition.effect == .resource_write) mutations += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), mutations);
    for (contributions) |entry| {
        const schema = try std.json.parseFromSlice(std.json.Value, a, entry.definition.schema, .{});
        defer schema.deinit();
        try std.testing.expect(!schema.value.object.get("additionalProperties").?.bool);
        const policy = @import("../../ai/plugin_tools.zig");
        if (entry.definition.effect == .resource_write) {
            try std.testing.expectEqual(policy.ApprovalPolicy.confirm, entry.definition.approval_policy);
            try std.testing.expect(try policy.needsApproval(entry.definition, .{ .engine = .{ .mode = .confirm } }));
            try std.testing.expect(!try policy.needsApproval(entry.definition, .{ .engine = .{ .mode = .auto } }));
            try std.testing.expectError(error.ToolExecutionDenied, policy.needsApproval(entry.definition, .{ .engine = .{ .mode = .auto }, .allow_write = false }));
        } else {
            try std.testing.expectEqual(policy.ApprovalPolicy.read_only, entry.definition.approval_policy);
            try std.testing.expect(!try policy.needsApproval(entry.definition, .{}));
        }
    }
    for ([_][]const u8{ "host.notes_delete", "host.notes_delete_library", "host.notes_create_library", "host.notes_create_folder", "host.notes_move", "host.notes_unlock" }) |id| {
        try std.testing.expect(!supports(id));
        try std.testing.expectError(error.ToolNotAvailable, fixtureExecute(queries, id, .{}, null, null));
    }
    _ = try store.changeLibrary(library_id, 3, .{ .ai_writable = false });
    try std.testing.expectEqual(@as(usize, 4), (try available(queries, a, true)).len);
}

test "notes host tools create filled notes and protect updates by permission revision and readonly" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try @import("store.zig").Store.init(a, std.testing.io, tmp.dir);
    defer store.deinit();
    const queries: query.Queries = .{ .store = &store };
    const library_id = try store.createLibrary("资料");
    const private_id = try store.createLibrary("私密");
    const private_note = try store.createNote(private_id, null, "私人笔记");
    _ = try store.changeLibrary(library_id, 1, .{ .ai_readable = true });
    const create: query.CreateArgs = .{ .library_id = library_id, .title = "新文档", .body_md = "# 已填充\n正文" };
    try std.testing.expectError(error.Unavailable, fixtureExecute(queries, "host.notes_create", create, null, null));
    _ = try store.changeLibrary(library_id, 2, .{ .ai_writable = true });
    var created = try fixtureExecute(queries, "host.notes_create", create, null, null);
    defer created.deinit(a);
    try std.testing.expect(created.receipt.side_effect_started);
    try std.testing.expect(created.delivery_check == null);
    const receipt = try std.json.parseFromSlice(query.WriteResult, a, created.blocks[0].structured, .{});
    defer receipt.deinit();
    const key: @import("model.zig").NoteKey = .{ .library_id = receipt.value.library_id, .note_id = receipt.value.note_id };
    var loaded_note = try store.loadNote(a, key, .active);
    defer loaded_note.deinit();
    try std.testing.expectEqual(@as(u64, 1), receipt.value.revision);
    try std.testing.expectEqualStrings(create.body_md, loaded_note.value.body_md);
    var update: query.UpdateArgs = .{ .library_id = key.library_id, .note_id = key.note_id, .expected_revision = 1, .title = "更新文档", .body_md = "新内容" };
    var updated = try fixtureExecute(queries, "host.notes_update", update, null, null);
    defer updated.deinit(a);
    try std.testing.expect(updated.receipt.side_effect_started);
    try std.testing.expectError(error.RevisionChanged, fixtureExecute(queries, "host.notes_update", update, null, null));
    update.expected_revision = 2;
    try std.testing.expectError(error.InvalidArguments, fixtureExecute(queries, "host.notes_update", .{ .library_id = key.library_id, .note_id = key.note_id, .title = "缺少版本", .body_md = "正文" }, null, null));
    try std.testing.expectError(error.InvalidArguments, fixtureExecute(queries, "host.notes_update", .{ .library_id = key.library_id, .note_id = key.note_id, .expected_revision = 2, .title = "越权参数", .body_md = "正文", .delete = true }, null, null));
    try std.testing.expectError(error.InvalidArguments, fixtureExecute(queries, "host.notes_create", .{ .library_id = "invalid", .title = "错误目标" }, null, null));
    try std.testing.expectError(error.Unavailable, fixtureExecute(queries, "host.notes_update", query.UpdateArgs{ .library_id = private_id, .note_id = private_note.note_id, .expected_revision = 1, .title = "私人笔记", .body_md = "禁止" }, null, null));
    var cancelled: query.CancelToken = .{};
    cancelled.cancel();
    try std.testing.expectError(error.Cancelled, fixtureExecute(queries, "host.notes_create", create, &cancelled, null));
    try std.testing.expectError(error.Cancelled, fixtureExecute(queries, "host.notes_update", update, &cancelled, null));
    _ = try store.changeNote(key, 2, .{ .lock = .{ .title = update.title, .body_md = update.body_md } });
    update.expected_revision = 3;
    try std.testing.expectError(error.ReadOnly, fixtureExecute(queries, "host.notes_update", update, null, null));
    _ = try store.changeLibrary(library_id, 3, .{ .ai_writable = false });
    try std.testing.expectError(error.Unavailable, fixtureExecute(queries, "host.notes_create", create, null, null));
    try std.testing.expectError(error.Unavailable, fixtureExecute(queries, "host.notes_update", update, null, null));
    const ids = try store.listNoteIds(a, library_id, .active);
    defer a.free(ids);
    try std.testing.expectEqual(@as(usize, 1), ids.len);
    var saved = try store.loadNote(a, key, .active);
    defer saved.deinit();
    try std.testing.expectEqual(@as(u64, 3), saved.value.revision);
    try std.testing.expectEqualStrings("更新文档", saved.value.title);
    try std.testing.expectEqualStrings("新内容", saved.value.body_md);
}

test "notes host tools validate authority and revocation before writing" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try @import("store.zig").Store.init(a, std.testing.io, tmp.dir);
    defer store.deinit();
    const queries: query.Queries = .{ .store = &store };
    const library_id = try store.createLibrary("资料");
    _ = try store.changeLibrary(library_id, 1, .{ .ai_writable = true });
    const Revoke = struct {
        store: *@import("store.zig").Store,
        library_id: @import("model.zig").LibraryId,
        fn run(raw: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            _ = try self.store.changeLibrary(self.library_id, 2, .{ .ai_writable = false });
        }
        fn deny(_: *anyopaque) !void {
            return error.InvalidHostAuthority;
        }
    };
    var hook: Revoke = .{ .store = &store, .library_id = library_id };
    const create: query.CreateArgs = .{ .library_id = library_id, .title = "不可写入", .body_md = "正文" };
    try std.testing.expectError(error.InvalidHostAuthority, fixtureExecute(queries, "host.notes_create", create, null, .{ .context = &hook, .run = Revoke.deny }));
    try std.testing.expectError(error.Unavailable, fixtureExecute(queries, "host.notes_create", create, null, .{ .context = &hook, .run = Revoke.run }));
    const ids = try store.listNoteIds(a, library_id, .active);
    defer a.free(ids);
    try std.testing.expectEqual(@as(usize, 0), ids.len);
}

test "notes host tools reserve write acknowledgements before any side effect" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try @import("store.zig").Store.init(a, std.testing.io, tmp.dir);
    defer store.deinit();
    const queries: query.Queries = .{ .store = &store };
    const library_id = try store.createLibrary("资料");
    _ = try store.changeLibrary(library_id, 1, .{ .ai_writable = true });
    const payload = try std.json.Stringify.valueAlloc(a, query.CreateArgs{ .library_id = library_id, .title = "新文档", .body_md = "正文" }, .{});
    defer a.free(payload);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, payload, .{});
    defer parsed.deinit();
    const invocation = fixtureInvocation("host.notes_create", payload, parsed.value);
    // Fail both response allocations, after the argument arena allocation.
    for ([_]usize{ 1, 2 }) |fail_index| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
        try std.testing.expectError(error.OutOfMemory, execute(queries, invocation, failing.allocator(), null, null));
        const ids = try store.listNoteIds(a, library_id, .active);
        defer a.free(ids);
        try std.testing.expectEqual(@as(usize, 0), ids.len);
    }
    const RejectLaterAllocations = struct {
        fn run(raw: *anyopaque) !void {
            const failing: *std.testing.FailingAllocator = @ptrCast(@alignCast(raw));
            failing.fail_index = failing.alloc_index;
            failing.resize_fail_index = failing.resize_index;
        }
    };
    var failing = std.testing.FailingAllocator.init(a, .{});
    var result = try execute(queries, invocation, failing.allocator(), null, .{ .context = &failing, .run = RejectLaterAllocations.run });
    defer result.deinit(failing.allocator());
    try std.testing.expect(!failing.has_induced_failure);
    try result.validate(invocation.context, invocation.operation_id);
    const receipt = try std.json.parseFromSlice(query.WriteResult, a, result.blocks[0].structured, .{});
    defer receipt.deinit();
    var saved = try store.loadNote(a, .{ .library_id = library_id, .note_id = receipt.value.note_id }, .active);
    defer saved.deinit();
    try std.testing.expectEqualStrings("正文", saved.value.body_md);

    // The fixed buffer also fits the largest representable revision.
    var maximum = try PreparedWriteResult.init(a, invocation);
    var maximum_result = maximum.finish(.{ .library_id = library_id, .note_id = receipt.value.note_id, .revision = std.math.maxInt(u64) });
    defer maximum_result.deinit(a);
    const max_receipt = try std.json.parseFromSlice(query.WriteResult, a, maximum_result.blocks[0].structured, .{});
    defer max_receipt.deinit();
    try std.testing.expectEqual(std.math.maxInt(u64), max_receipt.value.revision);
}
