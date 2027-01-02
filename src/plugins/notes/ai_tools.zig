//! Built-in notes capabilities, restricted to each library's explicit assistant
//! permissions. Assistant mutations only create or update note contents.
const std = @import("std");
const host = @import("../../ai/host_tools.zig");
const assets = @import("assets.zig");
const model = @import("model.zig");
const images = @import("../../ai/image_attachments.zig");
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
    tool(.edit, "Apply exact, nonoverlapping text edits to an existing note in a writable library without resending the entire body. Read the note first and pass its exact expected_revision. Each item in edits replaces old_text with new_text (default occurrence=1; pass occurrence when old_text appears multiple times). Optionally pass title to rename at the same time. Read-only notes cannot be edited.", object ++ library ++ "," ++ note ++ "," ++ revision ++ ",\"title\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":120},\"edits\":{\"type\":\"array\",\"minItems\":1,\"maxItems\":64,\"items\":{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"old_text\":{\"type\":\"string\",\"minLength\":1},\"new_text\":{\"type\":\"string\"},\"occurrence\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":1000000}},\"required\":[\"old_text\",\"new_text\"]}}},\"required\":[\"library_id\",\"note_id\",\"expected_revision\",\"edits\"]}"),
    tool(.import_image, "Import an image into a writable note library's assets directory and return its relative asset_ref (assets/<sha256>.png or .jpg) for Markdown ![alt](asset_ref). Supply library_id and EITHER image_ref (image:sha256:... from an attached image in this conversation) OR local_path (a path inside the authorized local workspace). Optionally supply note_id and expected_revision (plus optional alt) to also append the image Markdown to an existing writable note. Cannot write to read-only libraries or local external Markdown files.", object ++ library ++ ",\"image_ref\":{\"type\":\"string\",\"minLength\":77,\"maxLength\":77,\"description\":\"image:sha256:<64-hex> from an attached image in this conversation.\"},\"local_path\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":4095,\"description\":\"Path inside the authorized local workspace.\"},\"alt\":{\"type\":\"string\",\"maxLength\":200}," ++ note ++ "," ++ revision ++ "},\"required\":[\"library_id\"]}"),
    tool(.list_versions, "List saved version snapshots for an authorized note in a built-in library, newest first. Does not support deleting versions or local external Markdown files.", object ++ library ++ "," ++ note ++ "},\"required\":[\"library_id\",\"note_id\"]}"),
    tool(.read_version, "Read Markdown content from a specific saved version snapshot of an authorized note (supports byte pagination with start_byte and max_bytes).", object ++ library ++ "," ++ note ++ ",\"version_id\":" ++ id_schema ++ ",\"start_byte\":{\"type\":\"integer\",\"minimum\":0},\"max_bytes\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":32768}},\"required\":[\"library_id\",\"note_id\",\"version_id\"]}"),
    tool(.create_version, "Create a manual version snapshot of an existing note in a writable built-in library. Cannot delete versions or modify libraries.", object ++ library ++ "," ++ note ++ ",\"label\":{\"type\":\"string\",\"maxLength\":80}},\"required\":[\"library_id\",\"note_id\"]}"),
    tool(.restore_version, "Restore an existing note in a writable built-in library to a previous version snapshot. Read the note first and pass expected_revision. Always archives an auto_backup snapshot of the current note before restoring and returns backup_version_id.", object ++ library ++ "," ++ note ++ "," ++ revision ++ ",\"version_id\":" ++ id_schema ++ "},\"required\":[\"library_id\",\"note_id\",\"expected_revision\",\"version_id\"]}"),
};

const text_contributions = contributions[0..3].* ++ contributions[4..].*;
const readonly_vision_contributions = contributions[0..4].* ++ contributions[8..10].*;
const readonly_text_contributions = contributions[0..3].* ++ contributions[8..10].*;

const Kind = enum {
    list,
    search,
    read,
    read_image,
    create,
    update,
    edit,
    import_image,
    list_versions,
    read_version,
    create_version,
    restore_version,

    fn mutates(self: Kind) bool {
        return self == .create or self == .update or self == .edit or self == .import_image or self == .create_version or self == .restore_version;
    }
};

pub const AutoBackupPolicy = struct {
    enabled: bool = true,
    ratio: f64 = 0.25,
    bytes: usize = 2048,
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
    return if (vision) &readonly_vision_contributions else &readonly_text_contributions;
}

pub const Validate = struct {
    context: *anyopaque,
    run: *const fn (*anyopaque) anyerror!void,
};

pub const LocalImage = struct {
    absolute_path: []u8,
    bytes: []u8,

    pub fn deinit(self: *LocalImage, a: Allocator) void {
        a.free(self.absolute_path);
        a.free(self.bytes);
        self.* = undefined;
    }
};

pub const ImageSource = struct {
    context: *anyopaque,
    resolve_conversation: *const fn (*anyopaque, image_ref: []const u8) anyerror!images.ContentRef,
    resolve_local: ?*const fn (*anyopaque, a: Allocator, local_path: []const u8, cancel: ?*const query.CancelToken) anyerror!LocalImage = null,
};

const TextEdit = struct {
    old_text: []const u8,
    new_text: []const u8,
    occurrence: usize = 1,
};

const EditArgs = struct {
    library_id: model.LibraryId,
    note_id: model.NoteId,
    expected_revision: u64,
    title: ?[]const u8 = null,
    edits: []const TextEdit,
};

const LocatedEdit = struct {
    start: usize,
    end: usize,
    old_text: []const u8,
    new_text: []const u8,
};

fn locateAndSortEdits(a: Allocator, original: []const u8, edits: []const TextEdit) ![]LocatedEdit {
    if (edits.len == 0 or edits.len > 64) return error.InvalidArguments;
    const located = try a.alloc(LocatedEdit, edits.len);
    errdefer a.free(located);
    for (edits, located) |edit, *slot| {
        if (edit.old_text.len == 0 or edit.occurrence == 0) return error.InvalidArguments;
        if (!std.unicode.utf8ValidateSlice(edit.old_text) or !std.unicode.utf8ValidateSlice(edit.new_text)) return error.InvalidBody;
        var search_from: usize = 0;
        var seen: usize = 0;
        var found: ?usize = null;
        while (std.mem.indexOfPos(u8, original, search_from, edit.old_text)) |pos| {
            seen += 1;
            if (seen == edit.occurrence) {
                found = pos;
                break;
            }
            search_from = pos + 1;
        }
        const start = found orelse return error.EditTargetNotFound;
        slot.* = .{ .start = start, .end = start + edit.old_text.len, .old_text = edit.old_text, .new_text = edit.new_text };
    }
    const Less = struct {
        fn cmp(_: void, lhs: LocatedEdit, rhs: LocatedEdit) bool {
            if (lhs.start != rhs.start) return lhs.start < rhs.start;
            return lhs.end < rhs.end;
        }
    };
    std.mem.sort(LocatedEdit, located, {}, Less.cmp);
    var prev_end: usize = 0;
    for (located, 0..) |item, i| {
        if (i > 0 and prev_end > item.start) return error.OverlappingEdits;
        prev_end = item.end;
    }
    return located;
}

fn applyEdits(a: Allocator, original: []const u8, edits: []const TextEdit) ![]u8 {
    const located = try locateAndSortEdits(a, original, edits);
    defer a.free(located);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var offset: usize = 0;
    for (located) |item| {
        try out.appendSlice(a, original[offset..item.start]);
        try out.appendSlice(a, item.new_text);
        offset = item.end;
        if (out.items.len > @import("store.zig").max_note_bytes) return error.RecordTooLarge;
    }
    try out.appendSlice(a, original[offset..]);
    if (out.items.len > @import("store.zig").max_note_bytes) return error.RecordTooLarge;
    return out.toOwnedSlice(a);
}

fn formatEditDiff(a: Allocator, original: []const u8, edits: []const TextEdit, old_title: []const u8, new_title: []const u8) ![]u8 {
    const max_diff_bytes = 24 * 1024;
    const located = try locateAndSortEdits(a, original, edits);
    defer a.free(located);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var truncated = false;
    if (!std.mem.eql(u8, old_title, new_title)) {
        try out.writer.print("标题：{s} -> {s}\n\n", .{ old_title, new_title });
    }
    for (located, 0..) |item, idx| {
        if (idx > 0) {
            if (out.written().len >= max_diff_bytes) {
                truncated = true;
                break;
            }
            try out.writer.writeByte('\n');
        }
        const start_line = 1 + std.mem.count(u8, original[0..item.start], "\n");
        var old_lines = std.mem.splitScalar(u8, item.old_text, '\n');
        var old_ln = start_line;
        while (old_lines.next()) |raw| {
            if (out.written().len >= max_diff_bytes) {
                truncated = true;
                break;
            }
            try out.writer.print("−{d}  {s}\n", .{ old_ln, std.mem.trimEnd(u8, raw, "\r") });
            old_ln += 1;
        }
        if (truncated) break;
        var new_lines = std.mem.splitScalar(u8, item.new_text, '\n');
        var new_ln = start_line;
        while (new_lines.next()) |raw| {
            if (out.written().len >= max_diff_bytes) {
                truncated = true;
                break;
            }
            try out.writer.print("+{d}  {s}\n", .{ new_ln, std.mem.trimEnd(u8, raw, "\r") });
            new_ln += 1;
        }
        if (truncated) break;
    }
    if (truncated) try out.writer.writeAll("\n（差异较长，部分内容未显示）");
    return out.toOwnedSlice();
}

const ImportImageArgs = struct {
    library_id: model.LibraryId,
    image_ref: ?[]const u8 = null,
    local_path: ?[]const u8 = null,
    alt: ?[]const u8 = null,
    note_id: ?model.NoteId = null,
    expected_revision: ?u64 = null,
};

fn sanitizeAlt(a: Allocator, raw: ?[]const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, raw orelse "", " \t\r\n");
    if (trimmed.len == 0) return a.dupe(u8, "图片");
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(a);
    for (trimmed) |ch| {
        if (ch < 0x20 or ch == 0x7f) continue;
        switch (ch) {
            '[' => try buf.append(a, '('),
            ']' => try buf.append(a, ')'),
            else => try buf.append(a, ch),
        }
    }
    const clean = std.mem.trim(u8, buf.items, " ");
    if (clean.len == 0) {
        buf.deinit(a);
        return a.dupe(u8, "图片");
    }
    if (clean.len != buf.items.len) {
        const owned = try a.dupe(u8, clean);
        buf.deinit(a);
        return owned;
    }
    return buf.toOwnedSlice(a);
}

fn validateImportArgs(args: ImportImageArgs) !void {
    if (!args.library_id.valid()) return error.InvalidArguments;
    if (local_files.isLocalLibrary(args.library_id)) return error.Unavailable;
    if ((args.image_ref != null) == (args.local_path != null)) return error.InvalidArguments;
    if (args.note_id) |note_id| {
        if (!note_id.valid() or args.expected_revision == null or args.expected_revision.? == 0) return error.InvalidArguments;
    } else if (args.expected_revision != null) {
        return error.InvalidArguments;
    }
}

const ListVersionsArgs = struct {
    library_id: model.LibraryId,
    note_id: model.NoteId,
};

const ReadVersionArgs = struct {
    library_id: model.LibraryId,
    note_id: model.NoteId,
    version_id: []const u8,
    start_byte: usize = 0,
    max_bytes: usize = 8192,
};

const CreateVersionArgs = struct {
    library_id: model.LibraryId,
    note_id: model.NoteId,
    label: ?[]const u8 = null,
};

const RestoreVersionArgs = struct {
    library_id: model.LibraryId,
    note_id: model.NoteId,
    expected_revision: u64,
    version_id: []const u8,
};

fn shouldBackupEdit(policy: AutoBackupPolicy, old_title: []const u8, new_title: []const u8, old_body: []const u8, edits: []const TextEdit) bool {
    if (!policy.enabled) return false;
    if (!std.mem.eql(u8, old_title, new_title)) return true;
    var changed_bytes: usize = 0;
    for (edits) |edit| {
        changed_bytes +|= @max(edit.old_text.len, edit.new_text.len);
    }
    if (changed_bytes >= policy.bytes) return true;
    if (old_body.len == 0) return false;
    const ratio = @as(f64, @floatFromInt(changed_bytes)) / @as(f64, @floatFromInt(old_body.len));
    return ratio >= policy.ratio;
}

fn shouldBackupUpdate(policy: AutoBackupPolicy, old_title: []const u8, new_title: []const u8, old_body: []const u8, new_body: []const u8, mode: query.UpdateMode) bool {
    if (!policy.enabled) return false;
    if (!std.mem.eql(u8, old_title, new_title)) return true;
    if (mode == .replace and old_body.len > 0 and !std.mem.eql(u8, old_body, new_body)) return true;
    return false;
}

fn requireReadableNote(queries: query.Queries, scratch: Allocator, library_id: model.LibraryId, note_id: model.NoteId) !void {
    if (!library_id.valid() or !note_id.valid()) return error.InvalidArguments;
    if (local_files.isLocalLibrary(library_id)) return error.UnsupportedLibrary;
    var library_record = try queries.store.loadLibrary(scratch, library_id, .active);
    defer library_record.deinit();
    if (!library_record.value.ai_readable) return error.Unavailable;
    var record = try queries.store.loadNote(scratch, .{ .library_id = library_id, .note_id = note_id }, .active);
    defer record.deinit();
    if (!record.value.visible(library_record.value)) return error.Unavailable;
}

fn sliceUtf8Page(body: []const u8, start_byte: usize, max_bytes: usize) !struct { slice: []const u8, start: usize, end: usize, next: ?usize } {
    if (max_bytes == 0 or max_bytes > 32768) return error.InvalidArguments;
    if (start_byte > body.len) return error.InvalidArguments;
    var start = start_byte;
    while (start < body.len and (body[start] & 0xc0) == 0x80) start += 1;
    var end = @min(body.len, start + max_bytes);
    while (end < body.len and end > start and (body[end] & 0xc0) == 0x80) end -= 1;
    const next: ?usize = if (end < body.len) end else null;
    return .{ .slice = body[start..end], .start = start, .end = end, .next = next };
}

/// Uses the caller's operation arena for target and detail. This preflight only
/// prepares review text; the Store repeats every permission check at commit.
pub fn prepareWrite(queries: query.Queries, invocation: host.Invocation, a: Allocator) !@import("../../ai/host_approval.zig").Subject {
    return prepareWriteWithImages(queries, invocation, a, null);
}

pub fn prepareWriteWithImages(queries: query.Queries, invocation: host.Invocation, a: Allocator, image_source: ?ImageSource) !@import("../../ai/host_approval.zig").Subject {
    if (invocation.authority != .conversation_context) return error.InvalidHostAuthority;
    const kind = kindFor(invocation.tool_id) orelse return error.ToolNotAvailable;
    if (!kind.mutates()) return error.ToolNotAvailable;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    if (kind == .create_version) {
        const args = try parse(CreateVersionArgs, scratch, invocation.arguments);
        if (!args.library_id.valid() or !args.note_id.valid()) return error.InvalidArguments;
        if (local_files.isLocalLibrary(args.library_id)) return error.UnsupportedLibrary;
        var library_record = try queries.store.loadLibrary(scratch, args.library_id, .active);
        defer library_record.deinit();
        if (!library_record.value.ai_readable or !library_record.value.ai_writable) return error.Unavailable;
        var record = try queries.store.loadNote(scratch, .{ .library_id = args.library_id, .note_id = args.note_id }, .active);
        defer record.deinit();
        if (record.value.read_only) return error.ReadOnly;
        const target = try std.fmt.allocPrint(a, "{s} / {s}", .{ library_record.value.name, record.value.title });
        errdefer a.free(target);
        const detail = try std.fmt.allocPrint(a, "为笔记创建手动版本快照。\n标签：{s}\n当前修订：{d}", .{ args.label orelse "（自动编号）", record.value.revision });
        return .{ .kind = .notes, .target = target, .detail = detail, .impact = "将保存当前笔记正文的历史快照，不影响现有内容。" };
    }
    if (kind == .restore_version) {
        const args = try parse(RestoreVersionArgs, scratch, invocation.arguments);
        if (!args.library_id.valid() or !args.note_id.valid() or args.expected_revision == 0) return error.InvalidArguments;
        if (local_files.isLocalLibrary(args.library_id)) return error.UnsupportedLibrary;
        if (!model.validVersionId(args.version_id)) return error.InvalidArguments;
        var library_record = try queries.store.loadLibrary(scratch, args.library_id, .active);
        defer library_record.deinit();
        if (!library_record.value.ai_readable or !library_record.value.ai_writable) return error.Unavailable;
        var record = try queries.store.loadNote(scratch, .{ .library_id = args.library_id, .note_id = args.note_id }, .active);
        defer record.deinit();
        if (record.value.read_only) return error.ReadOnly;
        if (record.value.revision != args.expected_revision) return error.RevisionChanged;
        var ver = try queries.store.loadNoteVersion(scratch, .{ .library_id = args.library_id, .note_id = args.note_id }, args.version_id);
        defer ver.deinit();
        const target = try std.fmt.allocPrint(a, "{s} / {s}", .{ library_record.value.name, record.value.title });
        errdefer a.free(target);
        const detail = try std.fmt.allocPrint(a, "恢复至版本 V{d}（{s}）\n版本标题：{s}\n正文大小：{d} 字节", .{ ver.value.version_number, ver.value.label, ver.value.title, ver.value.body_md.len });
        return .{ .kind = .notes, .target = target, .detail = detail, .impact = "恢复前会自动备份当前笔记版本，然后将正文与标题恢复为选定历史快照。" };
    }
    if (kind == .edit) {
        const args = try parse(EditArgs, scratch, invocation.arguments);
        if (!args.library_id.valid() or !args.note_id.valid() or args.expected_revision == 0) return error.InvalidArguments;
        var library_record = try queries.store.loadLibrary(scratch, args.library_id, .active);
        defer library_record.deinit();
        const metadata = library_record.value;
        if (!metadata.ai_readable or !metadata.ai_writable) return error.Unavailable;
        var record = try queries.store.loadNote(scratch, .{ .library_id = args.library_id, .note_id = args.note_id }, .active);
        defer record.deinit();
        if (record.value.read_only) return error.ReadOnly;
        if (record.value.revision != args.expected_revision) return error.RevisionChanged;
        const next_title = if (args.title) |draft_title| try model.normalizeName(draft_title, model.max_title) else record.value.title;
        _ = try applyEdits(scratch, record.value.body_md, args.edits);
        const target = try std.fmt.allocPrint(a, "{s} / {s}", .{ metadata.name, record.value.title });
        errdefer a.free(target);
        const detail = try formatEditDiff(a, record.value.body_md, args.edits, record.value.title, next_title);
        return .{
            .kind = .notes,
            .target = target,
            .detail = detail,
            .impact = "将按以上差异局部修改此笔记内容。",
        };
    }
    if (kind == .import_image) {
        const source = image_source orelse return error.ToolNotAvailable;
        const args = try parse(ImportImageArgs, scratch, invocation.arguments);
        try validateImportArgs(args);
        var library_record = try queries.store.loadLibrary(scratch, args.library_id, .active);
        defer library_record.deinit();
        const metadata = library_record.value;
        if (!metadata.ai_readable or !metadata.ai_writable) return error.Unavailable;
        const safe_alt = try sanitizeAlt(scratch, args.alt);
        const target = if (args.note_id) |note_id| blk: {
            var record = try queries.store.loadNote(scratch, .{ .library_id = args.library_id, .note_id = note_id }, .active);
            defer record.deinit();
            if (record.value.read_only) return error.ReadOnly;
            if (record.value.revision != args.expected_revision.?) return error.RevisionChanged;
            break :blk try std.fmt.allocPrint(a, "{s} / {s}", .{ metadata.name, record.value.title });
        } else try a.dupe(u8, metadata.name);
        errdefer a.free(target);
        const detail = if (args.image_ref) |image_ref| blk: {
            const ref = try source.resolve_conversation(source.context, image_ref);
            const content = ref.content() orelse return error.EmptyAttachmentResult;
            break :blk try std.fmt.allocPrint(a, "来源：当前对话图片\n引用：{s}\n格式：{s} ({d}×{d})\n替代文本：{s}", .{ image_ref, content.mime.name(), content.width, content.height, safe_alt });
        } else blk: {
            const resolve_local = source.resolve_local orelse return error.ToolExecutionDenied;
            var local = try resolve_local(source.context, scratch, args.local_path.?, null);
            defer local.deinit(scratch);
            images.validateClipboard(local.bytes) catch |err| {
                if (!assets.isNativeRasterContainer(local.bytes)) return err;
            };
            break :blk try std.fmt.allocPrint(a, "来源：本地工作区文件\n路径：{s}\n大小：{d} 字节\n替代文本：{s}", .{ local.absolute_path, local.bytes.len, safe_alt });
        };
        return .{
            .kind = .notes,
            .target = target,
            .detail = detail,
            .impact = if (args.note_id != null)
                "将把该图片导入此笔记库 assets 目录，并追加 Markdown 图片引用到目标笔记末尾。"
            else
                "将把该图片导入此笔记库 assets 目录，并返回可供 Markdown 引用的 asset_ref。",
        };
    }
    const create_args = if (kind == .create) try parse(query.CreateArgs, scratch, invocation.arguments) else null;
    const update_args = if (kind == .update) try parse(query.UpdateArgs, scratch, invocation.arguments) else null;
    const library_id = if (create_args) |args| args.library_id else update_args.?.library_id;
    const draft_title = if (create_args) |args| args.title else update_args.?.title;
    const body_md = if (create_args) |args| args.body_md else update_args.?.body_md;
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
    return executeWithOptions(queries, invocation, a, cancel, validate, null, .{});
}

pub fn executeWithImages(queries: query.Queries, invocation: host.Invocation, a: Allocator, cancel: ?*const query.CancelToken, validate: ?Validate, image_source: ?ImageSource) !host.Result {
    return executeWithOptions(queries, invocation, a, cancel, validate, image_source, .{});
}

pub fn executeWithOptions(queries: query.Queries, invocation: host.Invocation, a: Allocator, cancel: ?*const query.CancelToken, validate: ?Validate, image_source: ?ImageSource, auto_backup: AutoBackupPolicy) !host.Result {
    if (invocation.authority != .conversation_context) return error.InvalidHostAuthority;
    const kind = kindFor(invocation.tool_id) orelse return error.ToolNotAvailable;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    if (kind == .list_versions) {
        const args = try parse(ListVersionsArgs, scratch, invocation.arguments);
        if (validate) |callback| try callback.run(callback.context);
        try requireReadableNote(queries, scratch, args.library_id, args.note_id);
        const versions = try queries.store.listNoteVersions(scratch, .{ .library_id = args.library_id, .note_id = args.note_id });
        const VersionItem = struct {
            version_id: []const u8,
            version_number: u64,
            label: []const u8,
            auto_backup: bool,
            source_revision: u64,
            title: []const u8,
            created_at: i64,
            body_bytes: usize,
        };
        const out_items = try scratch.alloc(VersionItem, versions.len);
        for (versions, out_items) |v, *dst| {
            dst.* = .{
                .version_id = try scratch.dupe(u8, &v.id),
                .version_number = v.version_number,
                .label = v.label,
                .auto_backup = v.auto_backup,
                .source_revision = v.source_revision,
                .title = v.title,
                .created_at = v.created_at,
                .body_bytes = v.body_bytes,
            };
        }
        const body = try std.json.Stringify.valueAlloc(a, .{
            .library_id = args.library_id,
            .note_id = args.note_id,
            .versions = out_items,
        }, .{});
        errdefer a.free(body);
        const blocks = try a.alloc(host.Block, 1);
        blocks[0] = .{ .structured = body };
        var result = success(invocation);
        result.blocks = blocks;
        return result;
    }
    if (kind == .read_version) {
        const args = try parse(ReadVersionArgs, scratch, invocation.arguments);
        if (!model.validVersionId(args.version_id)) return error.InvalidArguments;
        if (validate) |callback| try callback.run(callback.context);
        try requireReadableNote(queries, scratch, args.library_id, args.note_id);
        var ver = try queries.store.loadNoteVersion(scratch, .{ .library_id = args.library_id, .note_id = args.note_id }, args.version_id);
        defer ver.deinit();
        const page = try sliceUtf8Page(ver.value.body_md, args.start_byte, args.max_bytes);
        const body = try std.json.Stringify.valueAlloc(a, .{
            .library_id = args.library_id,
            .note_id = args.note_id,
            .version_id = ver.value.id,
            .version_number = ver.value.version_number,
            .label = ver.value.label,
            .auto_backup = ver.value.auto_backup,
            .source_revision = ver.value.source_revision,
            .title = ver.value.title,
            .created_at = ver.value.created_at,
            .body_md = page.slice,
            .start_byte = page.start,
            .end_byte = page.end,
            .total_bytes = ver.value.body_md.len,
            .next_byte = page.next,
        }, .{});
        errdefer a.free(body);
        const blocks = try a.alloc(host.Block, 1);
        blocks[0] = .{ .structured = body };
        var result = success(invocation);
        result.blocks = blocks;
        return result;
    }
    if (kind == .create_version) {
        const args = try parse(CreateVersionArgs, scratch, invocation.arguments);
        if (!args.library_id.valid() or !args.note_id.valid()) return error.InvalidArguments;
        if (local_files.isLocalLibrary(args.library_id)) return error.UnsupportedLibrary;
        if (validate) |callback| try callback.run(callback.context);
        var library_record = try queries.store.loadLibrary(scratch, args.library_id, .active);
        defer library_record.deinit();
        if (!library_record.value.ai_readable or !library_record.value.ai_writable) return error.Unavailable;
        var record = try queries.store.loadNote(scratch, .{ .library_id = args.library_id, .note_id = args.note_id }, .active);
        defer record.deinit();
        if (record.value.read_only) return error.ReadOnly;
        const summary = try queries.store.archiveNoteVersion(scratch, .{ .library_id = args.library_id, .note_id = args.note_id }, args.label orelse "", false);
        const body = try std.json.Stringify.valueAlloc(a, .{
            .library_id = args.library_id,
            .note_id = args.note_id,
            .version_id = summary.id[0..],
            .version_number = summary.version_number,
            .label = summary.label,
            .source_revision = summary.source_revision,
            .created_at = summary.created_at,
        }, .{});
        errdefer a.free(body);
        const blocks = try a.alloc(host.Block, 1);
        blocks[0] = .{ .structured = body };
        var result = success(invocation);
        result.blocks = blocks;
        result.receipt.side_effect_started = true;
        return result;
    }
    if (kind == .restore_version) {
        const args = try parse(RestoreVersionArgs, scratch, invocation.arguments);
        if (!args.library_id.valid() or !args.note_id.valid() or args.expected_revision == 0) return error.InvalidArguments;
        if (local_files.isLocalLibrary(args.library_id)) return error.UnsupportedLibrary;
        if (!model.validVersionId(args.version_id)) return error.InvalidArguments;
        if (validate) |callback| try callback.run(callback.context);
        var library_record = try queries.store.loadLibrary(scratch, args.library_id, .active);
        defer library_record.deinit();
        if (!library_record.value.ai_readable or !library_record.value.ai_writable) return error.Unavailable;
        var record = try queries.store.loadNote(scratch, .{ .library_id = args.library_id, .note_id = args.note_id }, .active);
        defer record.deinit();
        if (record.value.read_only) return error.ReadOnly;
        if (record.value.revision != args.expected_revision) return error.RevisionChanged;
        var ver = try queries.store.loadNoteVersion(scratch, .{ .library_id = args.library_id, .note_id = args.note_id }, args.version_id);
        defer ver.deinit();
        // Mandatory backup before restore; if backup fails, abort the restore.
        const backup = try queries.store.archiveNoteVersion(scratch, .{ .library_id = args.library_id, .note_id = args.note_id }, "恢复前自动备份", true);
        const receipt = try queries.update(.{
            .library_id = args.library_id,
            .note_id = args.note_id,
            .expected_revision = args.expected_revision,
            .title = ver.value.title,
            .body_md = ver.value.body_md,
            .mode = .replace,
        }, cancel);
        const body = try std.json.Stringify.valueAlloc(a, .{
            .library_id = receipt.library_id,
            .note_id = receipt.note_id,
            .revision = receipt.revision,
            .restored_version_id = args.version_id,
            .backup_version_id = backup.id[0..],
        }, .{});
        errdefer a.free(body);
        const blocks = try a.alloc(host.Block, 1);
        blocks[0] = .{ .structured = body };
        var result = success(invocation);
        result.blocks = blocks;
        result.receipt.side_effect_started = true;
        return result;
    }
    if (kind == .edit) {
        const args = try parse(EditArgs, scratch, invocation.arguments);
        if (!args.library_id.valid() or !args.note_id.valid() or args.expected_revision == 0) return error.InvalidArguments;
        if (args.edits.len == 0 or args.edits.len > 64) return error.InvalidArguments;
        var response = try PreparedWriteResult.init(a, invocation);
        errdefer response.result.deinit(a);
        if (validate) |callback| try callback.run(callback.context);
        var library_record = try queries.store.loadLibrary(scratch, args.library_id, .active);
        defer library_record.deinit();
        if (!library_record.value.ai_readable or !library_record.value.ai_writable) return error.Unavailable;
        var record = try queries.store.loadNote(scratch, .{ .library_id = args.library_id, .note_id = args.note_id }, .active);
        defer record.deinit();
        if (record.value.read_only) return error.ReadOnly;
        if (record.value.revision != args.expected_revision) return error.RevisionChanged;
        const next_title = if (args.title) |draft_title| try model.normalizeName(draft_title, model.max_title) else record.value.title;
        const next_body = try applyEdits(scratch, record.value.body_md, args.edits);
        var backup_id: ?[32]u8 = null;
        if (!local_files.isLocalLibrary(args.library_id) and shouldBackupEdit(auto_backup, record.value.title, next_title, record.value.body_md, args.edits)) {
            const summary = try queries.store.archiveNoteVersion(scratch, .{ .library_id = args.library_id, .note_id = args.note_id }, "大变动前自动备份", true);
            backup_id = summary.id;
        }
        const receipt = try queries.update(.{
            .library_id = args.library_id,
            .note_id = args.note_id,
            .expected_revision = args.expected_revision,
            .title = next_title,
            .body_md = next_body,
            .mode = .replace,
        }, cancel);
        return response.finishWithBackup(receipt, if (backup_id) |*id| id[0..] else null);
    }
    if (kind == .import_image) {
        const source = image_source orelse return error.ToolNotAvailable;
        const args = try parse(ImportImageArgs, scratch, invocation.arguments);
        try validateImportArgs(args);
        if (validate) |callback| try callback.run(callback.context);
        var library_record = try queries.store.loadLibrary(scratch, args.library_id, .active);
        defer library_record.deinit();
        if (!library_record.value.ai_readable or !library_record.value.ai_writable) return error.Unavailable;
        var note_title: ?[]const u8 = null;
        if (args.note_id) |note_id| {
            var record = try queries.store.loadNote(scratch, .{ .library_id = args.library_id, .note_id = note_id }, .active);
            defer record.deinit();
            if (record.value.read_only) return error.ReadOnly;
            if (record.value.revision != args.expected_revision.?) return error.RevisionChanged;
            note_title = try scratch.dupe(u8, record.value.title);
        }
        const safe_alt = try sanitizeAlt(scratch, args.alt);
        const never_cancel: query.CancelToken = .{};
        const token = cancel orelse &never_cancel;
        const imported = if (args.image_ref) |image_ref| blk: {
            const ref = try source.resolve_conversation(source.context, image_ref);
            const content = ref.content() orelse return error.EmptyAttachmentResult;
            break :blk try assets.importBytes(scratch, queries.store, args.library_id, content.bytes, token, .{});
        } else blk: {
            const resolve_local = source.resolve_local orelse return error.ToolExecutionDenied;
            var local = try resolve_local(source.context, scratch, args.local_path.?, cancel);
            defer local.deinit(scratch);
            break :blk try assets.importBytes(scratch, queries.store, args.library_id, local.bytes, token, .{});
        };
        const body = if (args.note_id) |note_id| blk: {
            const snippet = try std.fmt.allocPrint(scratch, "![{s}]({s})\n", .{ safe_alt, imported.relativePath() });
            const receipt = try queries.update(.{
                .library_id = args.library_id,
                .note_id = note_id,
                .expected_revision = args.expected_revision.?,
                .title = note_title.?,
                .body_md = snippet,
                .mode = .append,
            }, cancel);
            break :blk try std.json.Stringify.valueAlloc(a, .{
                .library_id = receipt.library_id,
                .asset_ref = imported.relativePath(),
                .width = imported.width,
                .height = imported.height,
                .note_id = receipt.note_id,
                .revision = receipt.revision,
            }, .{});
        } else try std.json.Stringify.valueAlloc(a, .{
            .library_id = args.library_id,
            .asset_ref = imported.relativePath(),
            .width = imported.width,
            .height = imported.height,
        }, .{});
        errdefer a.free(body);
        const blocks = try a.alloc(host.Block, 1);
        blocks[0] = .{ .structured = body };
        var result = success(invocation);
        result.blocks = blocks;
        result.receipt.side_effect_started = true;
        return result;
    }
    if (kind.mutates()) {
        // Validate the current host authority before any side effect. Storage
        // checks library authorization again under its commit lock.
        const create_args = if (kind == .create) try parse(query.CreateArgs, scratch, invocation.arguments) else null;
        const update_args = if (kind == .update) try parse(query.UpdateArgs, scratch, invocation.arguments) else null;
        var response = try PreparedWriteResult.init(a, invocation);
        errdefer response.result.deinit(a);
        if (validate) |callback| try callback.run(callback.context);
        var backup_id: ?[32]u8 = null;
        if (update_args) |args| {
            if (!local_files.isLocalLibrary(args.library_id)) {
                var lib_rec = try queries.store.loadLibrary(scratch, args.library_id, .active);
                defer lib_rec.deinit();
                if (!lib_rec.value.ai_readable or !lib_rec.value.ai_writable) return error.Unavailable;
                var note_rec = try queries.store.loadNote(scratch, .{ .library_id = args.library_id, .note_id = args.note_id }, .active);
                defer note_rec.deinit();
                if (note_rec.value.read_only) return error.ReadOnly;
                if (note_rec.value.revision != args.expected_revision) return error.RevisionChanged;
                const clean_title = try model.normalizeName(args.title, model.max_title);
                if (shouldBackupUpdate(auto_backup, note_rec.value.title, clean_title, note_rec.value.body_md, args.body_md, args.mode)) {
                    const summary = try queries.store.archiveNoteVersion(scratch, .{ .library_id = args.library_id, .note_id = args.note_id }, "大变动前自动备份", true);
                    backup_id = summary.id;
                }
            }
        }
        const receipt = if (create_args) |args| try queries.create(args, cancel) else try queries.update(update_args.?, cancel);
        return response.finishWithBackup(receipt, if (backup_id) |*id| id[0..] else null);
    }
    var guard: query.Guard = undefined;
    var result = switch (kind) {
        .list => try text(a, invocation, try queries.list(scratch, .assistant, try parse(query.ListArgs, scratch, invocation.arguments), cancel), &guard),
        .search => try text(a, invocation, try queries.search(scratch, .assistant, try parse(query.SearchArgs, scratch, invocation.arguments), cancel), &guard),
        .read => try text(a, invocation, try queries.read(scratch, .assistant, try parse(query.ReadArgs, scratch, invocation.arguments), cancel), &guard),
        .read_image => try image(queries, a, scratch, invocation, cancel, &guard),
        .create, .update, .edit, .import_image, .list_versions, .read_version, .create_version, .restore_version => unreachable,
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
        const buffer = try a.alloc(u8, "{\"library_id\":\"\",\"note_id\":\"\",\"revision\":,\"backup_version_id\":\"\"}".len + 32 + 32 + 20 + 32);
        blocks[0] = .{ .structured = buffer };
        var result = success(invocation);
        result.blocks = blocks;
        return .{ .result = result, .buffer = buffer };
    }

    fn finish(self: *PreparedWriteResult, receipt: query.WriteResult) host.Result {
        return self.finishWithBackup(receipt, null);
    }

    fn finishWithBackup(self: *PreparedWriteResult, receipt: query.WriteResult, backup_version_id: ?[]const u8) host.Result {
        // Keep the whole allocation in the owned block; trailing JSON
        // whitespace accounts for shorter decimal revisions without resizing.
        @memset(self.buffer, ' ');
        if (backup_version_id) |bid| {
            _ = std.fmt.bufPrint(self.buffer, "{{\"library_id\":\"{s}\",\"note_id\":\"{s}\",\"revision\":{d},\"backup_version_id\":\"{s}\"}}", .{
                std.fmt.bytesToHex(receipt.library_id.bytes, .lower),
                std.fmt.bytesToHex(receipt.note_id.bytes, .lower),
                receipt.revision,
                bid,
            }) catch unreachable;
        } else {
            _ = std.fmt.bufPrint(self.buffer, "{{\"library_id\":\"{s}\",\"note_id\":\"{s}\",\"revision\":{d}}}", .{
                std.fmt.bytesToHex(receipt.library_id.bytes, .lower),
                std.fmt.bytesToHex(receipt.note_id.bytes, .lower),
                receipt.revision,
            }) catch unreachable;
        }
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
    const img_slice = try a.alloc(@TypeOf(reference), 1);
    img_slice[0] = reference;
    guard.* = checked.guard;
    var result = success(invocation);
    result.images = img_slice;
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
    try std.testing.expectEqual(@as(usize, 5), (try available(queries, a, false)).len);
    try std.testing.expectEqual(@as(usize, 6), (try available(queries, a, true)).len);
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
    try std.testing.expectEqual(@as(usize, 12), (try available(queries, a, true)).len);
    const text_only = try available(queries, a, false);
    try std.testing.expectEqual(@as(usize, 11), text_only.len);
    var mutations: usize = 0;
    for (text_only) |entry| {
        try std.testing.expect(!std.mem.eql(u8, entry.definition.id, "host.notes_read_image"));
        if (entry.definition.effect == .resource_write) mutations += 1;
    }
    try std.testing.expectEqual(@as(usize, 6), mutations);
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
    try std.testing.expectEqual(@as(usize, 6), (try available(queries, a, true)).len);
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

test "notes_import_image imports conversation and local workspace images and enforces permissions" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try @import("store.zig").Store.init(a, std.testing.io, tmp.dir);
    defer store.deinit();
    const queries: query.Queries = .{ .store = &store };
    const png_bytes = &[_]u8{
        0x89, 'P',  'N',  'G',  0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 'I',  'H',  'D',  'R',
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1f, 0x15, 0xc4,
        0x89, 0x00, 0x00, 0x00, 0x0d, 'I',  'D',  'A',  'T',  0x78, 0x9c, 0x63, 0xf8, 0xcf, 0xc0, 0xf0,
        0x1f, 0x00, 0x05, 0x00, 0x01, 0xff, 0x89, 0x99, 0x3d, 0x1d, 0x00, 0x00, 0x00, 0x00, 'I',  'E',
        'N',  'D',  0xae, 0x42, 0x60, 0x82,
    };
    var conv_img = try images.ContentRef.create(a, "shot.png", png_bytes, 1, .{});
    defer conv_img.release();
    const conv_ref = try std.fmt.allocPrint(a, "image:sha256:{s}", .{std.fmt.bytesToHex(conv_img.content().?.sha256, .lower)});
    defer a.free(conv_ref);

    const FixtureSource = struct {
        img: images.ContentRef,
        expected_ref: []const u8,
        local_bytes: []const u8,

        fn resolveConv(raw: *anyopaque, ref: []const u8) !images.ContentRef {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (!std.mem.eql(u8, ref, self.expected_ref)) return error.ImageReferenceNotFound;
            return self.img;
        }

        fn resolveLocal(raw: *anyopaque, alloc: Allocator, path: []const u8, _: ?*const query.CancelToken) !LocalImage {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (!std.mem.eql(u8, path, "docs/shot.png")) return error.FileNotFound;
            return .{
                .absolute_path = try alloc.dupe(u8, "/workspace/docs/shot.png"),
                .bytes = try alloc.dupe(u8, self.local_bytes),
            };
        }
    };
    var fixture_src: FixtureSource = .{ .img = conv_img, .expected_ref = conv_ref, .local_bytes = png_bytes };
    const source: ImageSource = .{
        .context = &fixture_src,
        .resolve_conversation = FixtureSource.resolveConv,
        .resolve_local = FixtureSource.resolveLocal,
    };

    const lib_id = try store.createLibrary("资料");
    const note_key = try store.createNote(lib_id, null, "实验记录");
    _ = try store.changeNote(note_key, 1, .{ .save = .{ .title = "实验记录", .body_md = "正文" } });

    const conv_args = .{ .library_id = lib_id, .image_ref = conv_ref, .alt = "测试[截图]\n" };
    const conv_payload = try std.json.Stringify.valueAlloc(a, conv_args, .{});
    defer a.free(conv_payload);
    const conv_parsed = try std.json.parseFromSlice(std.json.Value, a, conv_payload, .{});
    defer conv_parsed.deinit();
    const conv_inv = fixtureInvocation("host.notes_import_image", conv_payload, conv_parsed.value);

    // Reject read-only library.
    try std.testing.expectError(error.Unavailable, prepareWriteWithImages(queries, conv_inv, a, source));
    try std.testing.expectError(error.Unavailable, executeWithImages(queries, conv_inv, a, null, null, source));

    // Reject virtual local library.
    const local_lib_payload = try std.json.Stringify.valueAlloc(a, .{ .library_id = local_files.library_id, .image_ref = conv_ref }, .{});
    defer a.free(local_lib_payload);
    const local_lib_parsed = try std.json.parseFromSlice(std.json.Value, a, local_lib_payload, .{});
    defer local_lib_parsed.deinit();
    try std.testing.expectError(error.Unavailable, executeWithImages(queries, fixtureInvocation("host.notes_import_image", local_lib_payload, local_lib_parsed.value), a, null, null, source));

    _ = try store.changeLibrary(lib_id, 1, .{ .ai_readable = true });
    _ = try store.changeLibrary(lib_id, 2, .{ .ai_writable = true });

    // Reject both / neither image_ref & local_path.
    for ([_][]const u8{
        try std.json.Stringify.valueAlloc(a, .{ .library_id = lib_id }, .{}),
        try std.json.Stringify.valueAlloc(a, .{ .library_id = lib_id, .image_ref = conv_ref, .local_path = "docs/shot.png" }, .{}),
    }) |bad_payload| {
        defer a.free(bad_payload);
        const bad_parsed = try std.json.parseFromSlice(std.json.Value, a, bad_payload, .{});
        defer bad_parsed.deinit();
        try std.testing.expectError(error.InvalidArguments, executeWithImages(queries, fixtureInvocation("host.notes_import_image", bad_payload, bad_parsed.value), a, null, null, source));
    }

    // Standalone import of conversation image.
    const subject = try prepareWriteWithImages(queries, conv_inv, a, source);
    defer a.free(subject.target);
    defer a.free(subject.detail);
    try std.testing.expect(std.mem.indexOf(u8, subject.detail, conv_ref) != null);
    var res1 = try executeWithImages(queries, conv_inv, a, null, null, source);
    defer res1.deinit(a);
    try std.testing.expect(res1.receipt.side_effect_started);
    const parsed1 = try std.json.parseFromSlice(struct { library_id: model.LibraryId, asset_ref: []const u8, width: u32, height: u32 }, a, res1.blocks[0].structured, .{});
    defer parsed1.deinit();
    try std.testing.expectEqual(@as(u32, 1), parsed1.value.width);
    const verified = try assets.readVerifiedAsset(a, &store, lib_id, parsed1.value.asset_ref, .{});
    defer a.free(verified.bytes);
    try std.testing.expectEqualSlices(u8, png_bytes, verified.bytes);

    // Import local image and append to note.
    const local_payload = try std.json.Stringify.valueAlloc(a, .{
        .library_id = lib_id,
        .local_path = "docs/shot.png",
        .alt = "架构图[v1]",
        .note_id = note_key.note_id,
        .expected_revision = @as(u64, 2),
    }, .{});
    defer a.free(local_payload);
    const local_parsed = try std.json.parseFromSlice(std.json.Value, a, local_payload, .{});
    defer local_parsed.deinit();
    const local_inv = fixtureInvocation("host.notes_import_image", local_payload, local_parsed.value);
    const local_subject = try prepareWriteWithImages(queries, local_inv, a, source);
    defer a.free(local_subject.target);
    defer a.free(local_subject.detail);
    try std.testing.expect(std.mem.indexOf(u8, local_subject.detail, "/workspace/docs/shot.png") != null);
    var res2 = try executeWithImages(queries, local_inv, a, null, null, source);
    defer res2.deinit(a);
    const parsed2 = try std.json.parseFromSlice(struct { library_id: model.LibraryId, asset_ref: []const u8, width: u32, height: u32, note_id: model.NoteId, revision: u64 }, a, res2.blocks[0].structured, .{});
    defer parsed2.deinit();
    try std.testing.expectEqual(@as(u64, 3), parsed2.value.revision);
    var saved = try store.loadNote(a, note_key, .active);
    defer saved.deinit();
    const expected_md = try std.fmt.allocPrint(a, "![架构图(v1)]({s})", .{parsed2.value.asset_ref});
    defer a.free(expected_md);
    try std.testing.expect(std.mem.indexOf(u8, saved.value.body_md, expected_md) != null);

    // Reject stale expected_revision and read-only note.
    try std.testing.expectError(error.RevisionChanged, executeWithImages(queries, local_inv, a, null, null, source));
    _ = try store.changeNote(note_key, 3, .{ .lock = .{ .title = "实验记录", .body_md = saved.value.body_md } });
    const ro_payload = try std.json.Stringify.valueAlloc(a, .{
        .library_id = lib_id,
        .local_path = "docs/shot.png",
        .note_id = note_key.note_id,
        .expected_revision = @as(u64, 4),
    }, .{});
    defer a.free(ro_payload);
    const ro_parsed = try std.json.parseFromSlice(std.json.Value, a, ro_payload, .{});
    defer ro_parsed.deinit();
    try std.testing.expectError(error.ReadOnly, executeWithImages(queries, fixtureInvocation("host.notes_import_image", ro_payload, ro_parsed.value), a, null, null, source));
}

test "notes_edit applies exact nonoverlapping edits with diff preview and enforces safety checks" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try @import("store.zig").Store.init(a, std.testing.io, tmp.dir);
    defer store.deinit();
    const queries: query.Queries = .{ .store = &store };

    const lib_id = try store.createLibrary("运维手册");
    const note_key = try store.createNote(lib_id, null, "集群规范");
    const initial =
        "# 集群规范\n" ++
        "节点数: 4\n" ++
        "超时: 30s\n" ++
        "重试: 3\n" ++
        "超时: 30s\n";
    _ = try store.changeNote(note_key, 1, .{ .save = .{ .title = "集群规范", .body_md = initial } });

    const edit_payload = try std.json.Stringify.valueAlloc(a, .{
        .library_id = lib_id,
        .note_id = note_key.note_id,
        .expected_revision = @as(u64, 2),
        .title = "集群规范 v2",
        .edits = [_]TextEdit{
            .{ .old_text = "超时: 30s", .new_text = "超时: 60s", .occurrence = 2 },
            .{ .old_text = "节点数: 4", .new_text = "节点数: 8" },
        },
    }, .{});
    defer a.free(edit_payload);
    const edit_parsed = try std.json.parseFromSlice(std.json.Value, a, edit_payload, .{});
    defer edit_parsed.deinit();
    const edit_inv = fixtureInvocation("host.notes_edit", edit_payload, edit_parsed.value);

    // Reject read-only library.
    try std.testing.expectError(error.Unavailable, prepareWrite(queries, edit_inv, a));
    try std.testing.expectError(error.Unavailable, execute(queries, edit_inv, a, null, null));

    _ = try store.changeLibrary(lib_id, 1, .{ .ai_readable = true });
    _ = try store.changeLibrary(lib_id, 2, .{ .ai_writable = true });

    // Diff preview shows title change and line diffs.
    const subject = try prepareWrite(queries, edit_inv, a);
    defer a.free(subject.target);
    defer a.free(subject.detail);
    try std.testing.expect(std.mem.indexOf(u8, subject.detail, "集群规范 -> 集群规范 v2") != null);
    try std.testing.expect(std.mem.indexOf(u8, subject.detail, "−2  节点数: 4") != null);
    try std.testing.expect(std.mem.indexOf(u8, subject.detail, "+2  节点数: 8") != null);
    try std.testing.expect(std.mem.indexOf(u8, subject.detail, "−5  超时: 30s") != null);
    try std.testing.expect(std.mem.indexOf(u8, subject.detail, "+5  超时: 60s") != null);

    var res = try execute(queries, edit_inv, a, null, null);
    defer res.deinit(a);
    try std.testing.expect(res.receipt.side_effect_started);
    const receipt = try std.json.parseFromSlice(query.WriteResult, a, res.blocks[0].structured, .{ .ignore_unknown_fields = true });
    defer receipt.deinit();
    try std.testing.expectEqual(@as(u64, 3), receipt.value.revision);
    var saved = try store.loadNote(a, note_key, .active);
    defer saved.deinit();
    try std.testing.expectEqualStrings("集群规范 v2", saved.value.title);
    try std.testing.expectEqualStrings(
        "# 集群规范\n节点数: 8\n超时: 30s\n重试: 3\n超时: 60s\n",
        saved.value.body_md,
    );

    // Reject stale revision.
    try std.testing.expectError(error.RevisionChanged, execute(queries, edit_inv, a, null, null));

    // Reject missing target and overlapping edits.
    const missing_payload = try std.json.Stringify.valueAlloc(a, .{
        .library_id = lib_id,
        .note_id = note_key.note_id,
        .expected_revision = @as(u64, 3),
        .edits = [_]TextEdit{.{ .old_text = "不存在", .new_text = "x" }},
    }, .{});
    defer a.free(missing_payload);
    const missing_parsed = try std.json.parseFromSlice(std.json.Value, a, missing_payload, .{});
    defer missing_parsed.deinit();
    try std.testing.expectError(error.EditTargetNotFound, execute(queries, fixtureInvocation("host.notes_edit", missing_payload, missing_parsed.value), a, null, null));

    const overlap_payload = try std.json.Stringify.valueAlloc(a, .{
        .library_id = lib_id,
        .note_id = note_key.note_id,
        .expected_revision = @as(u64, 3),
        .edits = [_]TextEdit{
            .{ .old_text = "超时: 30s\n重试: 3", .new_text = "a" },
            .{ .old_text = "重试: 3\n超时: 60s", .new_text = "b" },
        },
    }, .{});
    defer a.free(overlap_payload);
    const overlap_parsed = try std.json.parseFromSlice(std.json.Value, a, overlap_payload, .{});
    defer overlap_parsed.deinit();
    try std.testing.expectError(error.OverlappingEdits, execute(queries, fixtureInvocation("host.notes_edit", overlap_payload, overlap_parsed.value), a, null, null));

    // Reject read-only note.
    _ = try store.changeNote(note_key, 3, .{ .lock = .{ .title = "集群规范 v2", .body_md = saved.value.body_md } });
    const ro_payload = try std.json.Stringify.valueAlloc(a, .{
        .library_id = lib_id,
        .note_id = note_key.note_id,
        .expected_revision = @as(u64, 4),
        .edits = [_]TextEdit{.{ .old_text = "重试: 3", .new_text = "重试: 5" }},
    }, .{});
    defer a.free(ro_payload);
    const ro_parsed = try std.json.parseFromSlice(std.json.Value, a, ro_payload, .{});
    defer ro_parsed.deinit();
    try std.testing.expectError(error.ReadOnly, execute(queries, fixtureInvocation("host.notes_edit", ro_payload, ro_parsed.value), a, null, null));
}

test "notes version tools and mandatory auto-backup protect major edits and restores" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try @import("store.zig").Store.init(a, std.testing.io, tmp.dir);
    defer store.deinit();
    const queries: query.Queries = .{ .store = &store };

    const lib_id = try store.createLibrary("版本库");
    _ = try store.changeLibrary(lib_id, 1, .{ .ai_readable = true });
    _ = try store.changeLibrary(lib_id, 2, .{ .ai_writable = true });
    const note_key = try store.createNote(lib_id, null, "运行手册");
    _ = try store.changeNote(note_key, 1, .{ .save = .{ .title = "运行手册", .body_md = "第一版内容 line1 line2 line3 line4" } });

    // 1. Replace update on non-empty note forces auto_backup and returns backup_version_id.
    const update_payload = try std.json.Stringify.valueAlloc(a, .{
        .library_id = lib_id,
        .note_id = note_key.note_id,
        .expected_revision = @as(u64, 2),
        .title = "运行手册",
        .body_md = "第二版全文替换内容",
        .mode = "replace",
    }, .{});
    defer a.free(update_payload);
    const update_parsed = try std.json.parseFromSlice(std.json.Value, a, update_payload, .{});
    defer update_parsed.deinit();
    var update_res = try execute(queries, fixtureInvocation("host.notes_update", update_payload, update_parsed.value), a, null, null);
    defer update_res.deinit(a);
    const update_receipt = try std.json.parseFromSlice(struct { library_id: model.LibraryId, note_id: model.NoteId, revision: u64, backup_version_id: []const u8 }, a, update_res.blocks[0].structured, .{});
    defer update_receipt.deinit();
    try std.testing.expectEqual(@as(u64, 3), update_receipt.value.revision);
    try std.testing.expectEqual(@as(usize, 32), update_receipt.value.backup_version_id.len);

    // 2. Append update does NOT trigger auto_backup when title is unchanged.
    const append_payload = try std.json.Stringify.valueAlloc(a, .{
        .library_id = lib_id,
        .note_id = note_key.note_id,
        .expected_revision = @as(u64, 3),
        .title = "运行手册",
        .body_md = "\n补充一行",
        .mode = "append",
    }, .{});
    defer a.free(append_payload);
    const append_parsed = try std.json.parseFromSlice(std.json.Value, a, append_payload, .{});
    defer append_parsed.deinit();
    var append_res = try execute(queries, fixtureInvocation("host.notes_update", append_payload, append_parsed.value), a, null, null);
    defer append_res.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, append_res.blocks[0].structured, "backup_version_id") == null);

    // 3. Small edit below ratio and byte thresholds does NOT trigger backup.
    const small_edit_payload = try std.json.Stringify.valueAlloc(a, .{
        .library_id = lib_id,
        .note_id = note_key.note_id,
        .expected_revision = @as(u64, 4),
        .edits = [_]TextEdit{.{ .old_text = "补充", .new_text = "新增" }},
    }, .{});
    defer a.free(small_edit_payload);
    const small_edit_parsed = try std.json.parseFromSlice(std.json.Value, a, small_edit_payload, .{});
    defer small_edit_parsed.deinit();
    var small_res = try executeWithOptions(queries, fixtureInvocation("host.notes_edit", small_edit_payload, small_edit_parsed.value), a, null, null, null, .{ .ratio = 0.50, .bytes = 2048 });
    defer small_res.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, small_res.blocks[0].structured, "backup_version_id") == null);

    // 4. Title-changing edit forces auto_backup.
    const title_edit_payload = try std.json.Stringify.valueAlloc(a, .{
        .library_id = lib_id,
        .note_id = note_key.note_id,
        .expected_revision = @as(u64, 5),
        .title = "运行手册 v2",
        .edits = [_]TextEdit{.{ .old_text = "新增", .new_text = "最终" }},
    }, .{});
    defer a.free(title_edit_payload);
    const title_edit_parsed = try std.json.parseFromSlice(std.json.Value, a, title_edit_payload, .{});
    defer title_edit_parsed.deinit();
    var title_res = try execute(queries, fixtureInvocation("host.notes_edit", title_edit_payload, title_edit_parsed.value), a, null, null);
    defer title_res.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, title_res.blocks[0].structured, "backup_version_id") != null);

    // 5. Manual create_version, list_versions, read_version.
    const cv_payload = try std.json.Stringify.valueAlloc(a, .{ .library_id = lib_id, .note_id = note_key.note_id, .label = "发布前快照" }, .{});
    defer a.free(cv_payload);
    const cv_parsed = try std.json.parseFromSlice(std.json.Value, a, cv_payload, .{});
    defer cv_parsed.deinit();
    var cv_res = try execute(queries, fixtureInvocation("host.notes_create_version", cv_payload, cv_parsed.value), a, null, null);
    defer cv_res.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, cv_res.blocks[0].structured, "发布前快照") != null);

    const lv_payload = try std.json.Stringify.valueAlloc(a, .{ .library_id = lib_id, .note_id = note_key.note_id }, .{});
    defer a.free(lv_payload);
    const lv_parsed = try std.json.parseFromSlice(std.json.Value, a, lv_payload, .{});
    defer lv_parsed.deinit();
    var lv_res = try execute(queries, fixtureInvocation("host.notes_list_versions", lv_payload, lv_parsed.value), a, null, null);
    defer lv_res.deinit(a);
    const lv_json = try std.json.parseFromSlice(std.json.Value, a, lv_res.blocks[0].structured, .{});
    defer lv_json.deinit();
    try std.testing.expectEqual(@as(usize, 3), lv_json.value.object.get("versions").?.array.items.len);

    const rv_payload = try std.json.Stringify.valueAlloc(a, .{ .library_id = lib_id, .note_id = note_key.note_id, .version_id = update_receipt.value.backup_version_id }, .{});
    defer a.free(rv_payload);
    const rv_parsed = try std.json.parseFromSlice(std.json.Value, a, rv_payload, .{});
    defer rv_parsed.deinit();
    var rv_res = try execute(queries, fixtureInvocation("host.notes_read_version", rv_payload, rv_parsed.value), a, null, null);
    defer rv_res.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, rv_res.blocks[0].structured, "第一版内容") != null);

    // 6. restore_version backs up current state before restoring first version.
    const rest_payload = try std.json.Stringify.valueAlloc(a, .{
        .library_id = lib_id,
        .note_id = note_key.note_id,
        .expected_revision = @as(u64, 6),
        .version_id = update_receipt.value.backup_version_id,
    }, .{});
    defer a.free(rest_payload);
    const rest_parsed = try std.json.parseFromSlice(std.json.Value, a, rest_payload, .{});
    defer rest_parsed.deinit();
    var rest_res = try execute(queries, fixtureInvocation("host.notes_restore_version", rest_payload, rest_parsed.value), a, null, null);
    defer rest_res.deinit(a);
    const rest_json = try std.json.parseFromSlice(struct { revision: u64, restored_version_id: []const u8, backup_version_id: []const u8 }, a, rest_res.blocks[0].structured, .{ .ignore_unknown_fields = true });
    defer rest_json.deinit();
    try std.testing.expectEqual(@as(u64, 7), rest_json.value.revision);
    try std.testing.expectEqualStrings(update_receipt.value.backup_version_id, rest_json.value.restored_version_id);
    try std.testing.expectEqual(@as(usize, 32), rest_json.value.backup_version_id.len);

    var restored = try store.loadNote(a, note_key, .active);
    defer restored.deinit();
    try std.testing.expectEqualStrings("运行手册", restored.value.title);
    try std.testing.expectEqualStrings("第一版内容 line1 line2 line3 line4", restored.value.body_md);

    const versions_after = try store.listNoteVersions(a, note_key);
    defer {
        for (versions_after) |v| v.deinit(a);
        a.free(versions_after);
    }
    try std.testing.expectEqual(@as(usize, 4), versions_after.len);
}
