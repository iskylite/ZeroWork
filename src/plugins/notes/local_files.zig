//! Persistent manifest for the virtual「本地目录」library.
//! External Markdown files remain on disk at their original paths and are edited
//! in place; removing an entry only unregisters it from this list.
const std = @import("std");
const model = @import("model.zig");
const md_config = @import("../markdown_file/config.zig");

pub const library_id: model.LibraryId = .{
    .bytes = .{ 0x4c, 0x4f, 0x43, 0x41, 0x4c, 0x4d, 0x44, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01 },
};
pub const library_name = "本地目录";
pub const manifest_filename = "local-files.json";
pub const schema_version: u32 = 1;
pub const max_manifest_bytes: usize = 2 * 1024 * 1024;
pub const max_entries: usize = 512;

pub fn isLocalLibrary(id: model.LibraryId) bool {
    return id.eql(library_id);
}

pub fn libraryIdHex() [32]u8 {
    return std.fmt.bytesToHex(library_id.bytes, .lower);
}

pub const Entry = struct {
    id: model.NoteId,
    path: []const u8,
    added_at: i64,
    last_opened_at: i64,
    revision: u64 = 1,
};

pub const State = struct {
    schema_version: u32 = schema_version,
    ai_readable: bool = true,
    ai_writable: bool = false,
    revision: u64 = 1,
    access_revision: u64 = 1,
    entries: []const Entry = &.{},

    pub fn entryIndex(self: State, note_id: model.NoteId) ?usize {
        for (self.entries, 0..) |entry, i| {
            if (entry.id.eql(note_id)) return i;
        }
        return null;
    }

    pub fn pathIndex(self: State, abs_path: []const u8) ?usize {
        for (self.entries, 0..) |entry, i| {
            if (std.mem.eql(u8, entry.path, abs_path)) return i;
        }
        return null;
    }

    pub fn validate(self: State) !void {
        if (self.schema_version != schema_version or self.revision == 0 or self.access_revision == 0) {
            return error.InvalidLocalFilesState;
        }
        if (self.entries.len > max_entries) return error.TooManyLocalFiles;
        for (self.entries, 0..) |entry, i| {
            if (!entry.id.valid() or entry.revision == 0) return error.InvalidLocalFilesState;
            try md_config.validatePath(entry.path);
            for (self.entries[0..i]) |prev| {
                if (entry.id.eql(prev.id) or std.mem.eql(u8, entry.path, prev.path)) {
                    return error.DuplicateLocalFile;
                }
            }
        }
    }
};

/// Returns a valid canonical display title derived from `abs_path`'s basename,
/// clamped to `model.max_title` UTF-8 codepoints and stripped of control chars.
pub fn titleFromPath(abs_path: []const u8, buf: *[model.max_title * 4]u8) []const u8 {
    const raw = std.fs.path.basename(abs_path);
    var len: usize = 0;
    var chars: usize = 0;
    if (std.unicode.Utf8View.init(raw)) |uv| {
        var it = uv.iterator();
        while (it.nextCodepointSlice()) |slice| {
            const cp = std.unicode.utf8Decode(slice) catch break;
            if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) continue;
            if (chars >= model.max_title or len + slice.len > buf.len) break;
            @memcpy(buf[len..][0..slice.len], slice);
            len += slice.len;
            chars += 1;
        }
    } else |_| {}
    const normalized = model.normalizeName(buf[0..len], model.max_title) catch return "Markdown 文档";
    return normalized;
}

pub fn synthesizeLibrary(state: State) model.Library {
    return .{
        .id = library_id,
        .name = library_name,
        .ai_readable = state.ai_readable,
        .ai_writable = state.ai_writable,
        .access_revision = state.access_revision,
        .revision = state.revision,
        .folders = &.{},
        .deleted_at = null,
    };
}

pub fn timestampMsFromNs(mtime_ns: i96) i64 {
    const ms = @divFloor(mtime_ns, std.time.ns_per_ms);
    if (ms > std.math.maxInt(i64)) return std.math.maxInt(i64);
    if (ms < std.math.minInt(i64)) return std.math.minInt(i64);
    return @intCast(ms);
}

test "local_files library id is valid and titleFromPath clamps UTF-8 safely" {
    try std.testing.expect(library_id.valid());
    try std.testing.expect(isLocalLibrary(library_id));
    try std.testing.expect(!isLocalLibrary(model.LibraryId.generate()));

    var buf: [model.max_title * 4]u8 = undefined;
    try std.testing.expectEqualStrings("README.md", titleFromPath("/Users/test/docs/README.md", &buf));
    try std.testing.expectEqualStrings("设计说明.md", titleFromPath("/tmp/设计说明.md", &buf));
    try std.testing.expectEqualStrings("Markdown 文档", titleFromPath("/", &buf));

    const valid_state: State = .{
        .entries = &.{.{
            .id = model.NoteId.generate(),
            .path = "/tmp/a.md",
            .added_at = 1,
            .last_opened_at = 2,
            .revision = 1,
        }},
    };
    try valid_state.validate();

    const bad_state: State = .{
        .entries = &.{.{
            .id = model.NoteId.generate(),
            .path = "/tmp/../a.md",
            .added_at = 1,
            .last_opened_at = 2,
            .revision = 1,
        }},
    };
    try std.testing.expectError(error.PathTraversal, bad_state.validate());
}

test "Store registers, dedupes, persists, updates, and removes local markdown files without deleting source" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const Store = @import("store.zig").Store;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "appdata", .default_dir);
    try tmp.dir.createDir(io, "docs", .default_dir);
    var appdata = try tmp.dir.openDir(io, "appdata", .{});
    defer appdata.close(io);

    try tmp.dir.writeFile(io, .{ .sub_path = "docs/guide.md", .data = "# 指南\n初版内容\n" });
    const guide_path = try tmp.dir.realPathFileAlloc(io, "docs/guide.md", a);
    defer a.free(guide_path);

    {
        var store = try Store.init(a, io, appdata);
        defer store.deinit();

        // Managed library list never includes virtual local_files library.
        const managed = try store.listLibraryIds(a, .active);
        defer a.free(managed);
        try std.testing.expectEqual(@as(usize, 0), managed.len);

        // Invalid path rejected.
        try std.testing.expectError(error.UnsupportedMarkdownExtension, store.registerLocalFile("/tmp/nope.txt"));

        const key1 = try store.registerLocalFile(guide_path);
        const key2 = try store.registerLocalFile(guide_path);
        try std.testing.expect(isLocalLibrary(key1.library_id));
        try std.testing.expect(key1.note_id.eql(key2.note_id));

        var loaded = try store.loadNote(a, key1, .active);
        defer loaded.deinit();
        try std.testing.expectEqualStrings("guide.md", loaded.value.title);
        try std.testing.expectEqualStrings("# 指南\n初版内容\n", loaded.value.body_md);

        // AI read enabled by default once files exist; AI write off by default.
        var lib = try store.loadLibrary(a, library_id, .active);
        defer lib.deinit();
        try std.testing.expect(lib.value.ai_readable);
        try std.testing.expect(!lib.value.ai_writable);

        try std.testing.expectError(error.Unavailable, store.createNote(library_id, null, "禁止"));
        try std.testing.expectError(error.Unavailable, store.updateAssistantNote(key1, 1, .{ .title = "guide.md", .body_md = "nope" }, null));

        const rev = try store.changeLibrary(library_id, lib.value.revision, .{ .ai_writable = true });
        try std.testing.expect(rev > lib.value.revision);

        const receipt = try store.updateAssistantNote(key1, 1, .{ .title = "guide.md", .body_md = "追加段落", .append = true }, null);
        try std.testing.expectEqual(@as(u64, 2), receipt.revision);

        var reloaded = try store.loadNote(a, key1, .active);
        defer reloaded.deinit();
        try std.testing.expect(std.mem.indexOf(u8, reloaded.value.body_md, "初版内容") != null);
        try std.testing.expect(std.mem.indexOf(u8, reloaded.value.body_md, "追加段落") != null);
    }

    // Reopen store to confirm persistence of local-files.json and permissions.
    {
        var store = try Store.init(a, io, appdata);
        defer store.deinit();
        var state = try store.loadLocalLibraryState(a);
        defer state.deinit();
        try std.testing.expectEqual(@as(usize, 1), state.value.entries.len);
        try std.testing.expect(state.value.ai_writable);
        const nid = state.value.entries[0].id;

        try store.removeLocalFile(nid);
        var after = try store.loadLocalLibraryState(a);
        defer after.deinit();
        try std.testing.expectEqual(@as(usize, 0), after.value.entries.len);

        // Removing from「本地目录」never deletes the source file on disk.
        const disk_bytes = try tmp.dir.readFileAlloc(io, "docs/guide.md", a, .limited(4096));
        defer a.free(disk_bytes);
        try std.testing.expect(std.mem.indexOf(u8, disk_bytes, "追加段落") != null);
    }
}

test "local_files integrates with queries, choices, and AI tools while keeping empty store hidden" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const Store = @import("store.zig").Store;
    const query = @import("queries.zig");
    const ai_tools = @import("ai_tools.zig");
    const choices = @import("choices.zig");
    const host = @import("../../ai/host_tools.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "appdata", .default_dir);
    try tmp.dir.createDir(io, "docs", .default_dir);
    var appdata = try tmp.dir.openDir(io, "appdata", .{});
    defer appdata.close(io);
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/spec.md", .data = "# Redis 配置\nclusconf save redis\n" });
    const spec_path = try tmp.dir.realPathFileAlloc(io, "docs/spec.md", a);
    defer a.free(spec_path);

    var store = try Store.init(a, io, appdata);
    defer store.deinit();
    const queries: query.Queries = .{ .store = &store };

    // Empty「本地目录」exposes zero AI tools (preserves zero-library contract).
    try std.testing.expectEqual(@as(usize, 0), (try ai_tools.available(queries, a, true)).len);

    const key = try store.registerLocalFile(spec_path);

    // Readable by default once opened.
    try std.testing.expectEqual(@as(usize, 6), (try ai_tools.available(queries, a, true)).len);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    // Appears in @ note reference choices with full path.
    const list_choices = try choices.load(&store, aa);
    try std.testing.expectEqual(@as(usize, 1), list_choices.len);
    try std.testing.expect(std.mem.indexOf(u8, list_choices[0].path, spec_path) != null);

    // Searchable and readable via Queries.
    const hits = try queries.search(aa, .assistant, .{ .query = "clusconf" }, null);
    try std.testing.expectEqual(@as(usize, 1), hits.value.entries.len);
    try std.testing.expectEqualStrings(spec_path, hits.value.entries[0].path[1]);

    const read_res = try queries.read(aa, .assistant, .{ .library_id = library_id, .note_id = key.note_id }, null);
    try std.testing.expectEqualStrings(spec_path, read_res.value.path[1]);
    try std.testing.expect(!read_res.value.ai_writable);

    // host.notes_create rejects virtual「本地目录」even when writable.
    var lib = try store.loadLibrary(a, library_id, .active);
    defer lib.deinit();
    const rev_w = try store.changeLibrary(library_id, lib.value.revision, .{ .ai_writable = true });
    try std.testing.expectEqual(@as(usize, 12), (try ai_tools.available(queries, a, true)).len);
    const create_payload = try std.json.Stringify.valueAlloc(aa, query.CreateArgs{ .library_id = library_id, .title = "禁止" }, .{});
    const create_args = try std.json.parseFromSliceLeaky(std.json.Value, aa, create_payload, .{});
    const create_inv: host.Invocation = .{
        .context = .{ .conversation_id = .{ .bytes = @splat(1) }, .task_id = .{ .bytes = @splat(2) }, .binding = .{ .session = 1 }, .binding_revision = 1, .grant_revision = 1 },
        .authority = .conversation_context,
        .operation_id = 1,
        .turn_id = 1,
        .call_id = "c1",
        .tool_id = "host.notes_create",
        .arguments = create_args,
        .arguments_json = create_payload,
        .arguments_hash = @splat(0),
        .canonical_arguments_hash = @splat(0),
    };
    try std.testing.expectError(error.Unavailable, ai_tools.prepareWrite(queries, create_inv, aa));
    try std.testing.expectError(error.Unavailable, ai_tools.execute(queries, create_inv, a, null, null));

    // Disabling ai_readable hides「本地目录」from AI tools and revokes old guard.
    _ = try store.changeLibrary(library_id, rev_w, .{ .ai_readable = false });
    try std.testing.expectEqual(@as(usize, 0), (try ai_tools.available(queries, a, true)).len);
    try std.testing.expectError(error.Unavailable, queries.revalidate(.assistant, read_res.guard, null));
}
