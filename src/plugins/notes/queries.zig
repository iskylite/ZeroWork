//! Authorized queries over immutable captures of committed notes.
const std = @import("std");
const model = @import("model.zig");
const local_files = @import("local_files.zig");
const storage = @import("store.zig");
const assets = @import("assets.zig");
const casefold = @import("markdown_casefold.zig");
const Allocator = std.mem.Allocator;
pub const CancelToken = @import("../../ai/provider.zig").CancelToken;
pub const Access = storage.QueryAccess;

const max_page = 20;
const max_query_bytes = 256;
const max_library_filter = 64;
const excerpt_bytes = 384;
const excerpt_context = 72;

pub const Range = struct {
    start_byte: usize,
    end_byte: usize,
};

pub const SourceRef = struct {
    key: model.NoteKey,
    revision: u64,
    range: Range,

    pub fn format(self: SourceRef, a: Allocator) ![]const u8 {
        return std.fmt.allocPrint(a, "notes:{s}:{s}:{d}:{d}:{d}", .{
            std.fmt.bytesToHex(self.key.library_id.bytes, .lower),
            std.fmt.bytesToHex(self.key.note_id.bytes, .lower),
            self.revision,
            self.range.start_byte,
            self.range.end_byte,
        });
    }

    pub fn parse(text: []const u8) !SourceRef {
        var fields = std.mem.splitScalar(u8, text, ':');
        if (!std.mem.eql(u8, fields.next() orelse "", "notes")) return error.InvalidArguments;
        const library_id = model.LibraryId.parse(fields.next() orelse "") catch return error.InvalidArguments;
        const note_id = model.NoteId.parse(fields.next() orelse "") catch return error.InvalidArguments;
        const revision = try decimal(u64, fields.next());
        const start = try decimal(usize, fields.next());
        const end = try decimal(usize, fields.next());
        if (fields.next() != null or revision == 0 or start > end) return error.InvalidArguments;
        return .{ .key = .{ .library_id = library_id, .note_id = note_id }, .revision = revision, .range = .{ .start_byte = start, .end_byte = end } };
    }
};

pub const SourceResolution = struct {
    state: enum { current, updated, deleted },
    key: model.NoteKey,
    revision: ?u64 = null,
    range: ?Range = null,
};

pub const Guard = struct {
    access: Access,
    fences: []const storage.QueryFence,
    target: ?model.NoteKey = null,
};

pub fn Checked(comptime Value: type) type {
    return struct {
        value: Value,
        guard: Guard,
    };
}

pub fn Page(comptime Entry: type) type {
    return struct {
        entries: []const Entry,
        next_cursor: ?[]const u8,
    };
}

pub const ListArgs = struct {
    library_id: ?model.LibraryId = null,
    folder_id: ?model.FolderId = null,
    cursor: ?[]const u8 = null,
};

pub const ListEntry = struct {
    kind: enum { library, folder, note },
    library_id: model.LibraryId,
    folder_id: ?model.FolderId = null,
    note_id: ?model.NoteId = null,
    name: []const u8,
    revision: ?u64 = null,
    ai_writable: bool = false,
    read_only: ?bool = null,
};

pub const SearchArgs = struct {
    query: []const u8,
    library_ids: []const model.LibraryId = &.{},
    folder_id: ?model.FolderId = null,
    limit: usize = 6,
    cursor: ?[]const u8 = null,
};

pub const Hit = struct {
    library_id: model.LibraryId,
    note_id: model.NoteId,
    title: []const u8,
    path: []const []const u8,
    revision: u64,
    start_byte: usize,
    end_byte: usize,
    excerpt: []const u8,
    source_ref: []const u8,
};

pub const ReadArgs = struct {
    library_id: ?model.LibraryId = null,
    note_id: model.NoteId,
    expected_revision: ?u64 = null,
    start_byte: usize = 0,
    max_bytes: usize = 8 * 1024,
};

pub const Heading = struct {
    level: u8,
    number: []const u8,
    text: []const u8,
    start_byte: usize,
};

pub const ReadResult = struct {
    library_id: model.LibraryId,
    note_id: model.NoteId,
    title: []const u8,
    path: []const []const u8,
    revision: u64,
    ai_writable: bool,
    read_only: bool,
    body_md: []const u8,
    start_byte: usize,
    end_byte: usize,
    next_byte: ?usize,
    image_refs: []const []const u8,
    outline: []const Heading = &.{},
    source_ref: []const u8,
};

pub const ImageArgs = struct {
    note_id: model.NoteId,
    expected_revision: u64,
    asset_ref: []const u8,
};

pub const CreateArgs = struct {
    library_id: model.LibraryId,
    folder_id: ?model.FolderId = null,
    title: []const u8,
    body_md: []const u8 = "",
};

pub const UpdateMode = enum { replace, append };

pub const UpdateArgs = struct {
    library_id: model.LibraryId,
    note_id: model.NoteId,
    expected_revision: u64,
    title: []const u8,
    body_md: []const u8,
    mode: UpdateMode = .replace,
};

/// Mutation acknowledgements deliberately contain no document content. Once
/// committed, later revocation must not turn the completed write into a failure.
pub const WriteResult = struct {
    library_id: model.LibraryId,
    note_id: model.NoteId,
    revision: u64,
};

/// Pass this exact document revision to the asset loader, then revalidate the
/// guard before returning the loaded bytes to the caller.
pub const PreparedImage = struct {
    key: model.NoteKey,
    body_md: []const u8,
    asset_ref: []const u8,
};

pub const Queries = struct {
    store: *storage.Store,

    /// The allocator is the caller's query arena. The guard borrows it through
    /// the last handoff; serialized tool responses contain only value.
    pub fn list(self: Queries, a: Allocator, access: Access, args: ListArgs, cancel: ?*const CancelToken) !Checked(Page(ListEntry)) {
        if (args.folder_id != null and args.library_id == null) return error.InvalidArguments;
        const ids: []const model.LibraryId = if (args.library_id) |id| &.{id} else &.{};
        try validateScope(ids, args.folder_id);
        const captured = try self.store.captureQuery(a, .{
            .access = access,
            .library_ids = ids,
            .folder_id = args.folder_id,
            .documents = if (ids.len == 0) .none else .children,
        }, cancel);
        if (ids.len != 0 and captured.len == 0) return error.Unavailable;
        const guard = try guardFor(a, access, captured);
        const paging = self.pagination(guard, .list, ids, args.folder_id, "", max_page);
        const offset = try paging.offset(args.cursor);
        var entries: std.ArrayList(ListEntry) = .empty;
        for (captured) |snapshot| {
            const library = snapshot.library;
            if (ids.len == 0) {
                try entries.append(a, .{ .kind = .library, .library_id = library.id, .name = library.name, .revision = library.revision, .ai_writable = library.ai_readable and library.ai_writable });
                continue;
            }
            for (library.folders) |folder| {
                if (!std.meta.eql(folder.parent_id, args.folder_id) or folder.deleted_at != null) continue;
                try entries.append(a, .{ .kind = .folder, .library_id = library.id, .folder_id = folder.id, .name = folder.name, .ai_writable = library.ai_readable and library.ai_writable });
            }
            for (snapshot.notes) |note| {
                try entries.append(a, .{ .kind = .note, .library_id = library.id, .note_id = note.id, .folder_id = note.folder_id, .name = note.title, .revision = note.revision, .ai_writable = library.ai_readable and library.ai_writable and !note.read_only, .read_only = note.read_only });
            }
        }
        std.mem.sort(ListEntry, entries.items, {}, lessEntry);
        const end = try pageEnd(entries.items.len, offset, max_page);
        try self.revalidate(access, guard, cancel);
        return .{ .value = .{
            .entries = entries.items[offset..end],
            .next_cursor = if (end < entries.items.len) try paging.format(a, end) else null,
        }, .guard = guard };
    }

    pub fn search(self: Queries, a: Allocator, access: Access, args: SearchArgs, cancel: ?*const CancelToken) !Checked(Page(Hit)) {
        try validateScope(args.library_ids, args.folder_id);
        if (args.limit == 0 or args.limit > max_page or args.query.len > max_query_bytes or !std.unicode.utf8ValidateSlice(args.query)) return error.InvalidArguments;
        const query = std.mem.trim(u8, args.query, whitespace);
        if (query.len == 0) return error.InvalidArguments;

        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const work = scratch.allocator();
        const captured = try self.store.captureQuery(work, .{
            .access = access,
            .library_ids = args.library_ids,
            .folder_id = args.folder_id,
            .documents = .descendants,
        }, cancel);
        const guard = try guardFor(a, access, captured);
        const paging = self.pagination(guard, .search, args.library_ids, args.folder_id, query, args.limit);
        const offset = try paging.offset(args.cursor);

        var matches: std.ArrayList(Ranked) = .empty;
        for (captured) |snapshot| for (snapshot.notes) |note| {
            try checkCancel(cancel);
            const path = pathOf(snapshot.library, note.folder_id);
            if (try rank(note, path.slice(), query, cancel)) |match| {
                try matches.append(work, .{ .note = note, .path = path, .match = match });
            }
        };
        std.mem.sort(Ranked, matches.items, {}, lessMatch);
        const end = try pageEnd(matches.items.len, offset, args.limit);
        const page = try a.alloc(Hit, end - offset);
        for (page, matches.items[offset..end]) |*hit, match| {
            const note = match.note;
            const range = excerptRange(note.body_md, match.match.body_position);
            const hit_path = if (local_files.isLocalLibrary(note.library_id)) blk: {
                const disk_path = self.store.resolveLocalFilePath(work, note.id) catch note.title;
                const pair = try a.alloc([]const u8, 2);
                pair[0] = try a.dupe(u8, local_files.library_name);
                pair[1] = try a.dupe(u8, disk_path);
                break :blk pair;
            } else try copyPath(a, match.path);
            hit.* = .{
                .library_id = note.library_id,
                .note_id = note.id,
                .title = try a.dupe(u8, note.title),
                .path = hit_path,
                .revision = note.revision,
                .start_byte = range.start_byte,
                .end_byte = range.end_byte,
                .excerpt = try a.dupe(u8, note.body_md[range.start_byte..range.end_byte]),
                .source_ref = try (SourceRef{ .key = note.key(), .revision = note.revision, .range = range }).format(a),
            };
        }
        try self.revalidate(access, guard, cancel);
        return .{ .value = .{ .entries = page, .next_cursor = if (end < matches.items.len) try paging.format(a, end) else null }, .guard = guard };
    }

    pub fn read(self: Queries, a: Allocator, access: Access, args: ReadArgs, cancel: ?*const CancelToken) !Checked(ReadResult) {
        if (args.max_bytes == 0 or args.max_bytes > 32 * 1024 or (args.start_byte != 0 and args.expected_revision == null)) return error.InvalidArguments;
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const work = scratch.allocator();
        const captured = try self.locateScoped(work, access, args.library_id, args.note_id, cancel);
        const note = captured.notes[0];
        try requireRevision(note, args.expected_revision);
        const start = args.start_byte;
        if (!validBoundary(note.body_md, start)) return error.InvalidArguments;
        const end = previousBoundary(note.body_md, start + @min(note.body_md.len - start, args.max_bytes));
        if (end == start and start != note.body_md.len) return error.ResultLimit;
        const guard = try documentGuard(a, access, captured.fence, note.key());
        const range: Range = .{ .start_byte = start, .end_byte = end };
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var refs: std.ArrayList([]const u8) = .empty;
        var images = assets.ReferenceIterator.init(note.body_md);
        while (images.next()) |image| {
            try checkCancel(cancel);
            const asset = image.relative_path;
            const position = @intFromPtr(asset.ptr) - @intFromPtr(note.body_md.ptr);
            if (position < start or position + asset.len > end) continue;
            const entry = try seen.getOrPut(work, asset);
            if (!entry.found_existing) try refs.append(a, try a.dupe(u8, asset));
        }
        const read_path = if (local_files.isLocalLibrary(captured.library.id)) blk: {
            const disk_path = self.store.resolveLocalFilePath(work, note.id) catch note.title;
            const pair = try a.alloc([]const u8, 2);
            pair[0] = try a.dupe(u8, local_files.library_name);
            pair[1] = try a.dupe(u8, disk_path);
            break :blk pair;
        } else try copyPath(a, pathOf(captured.library, note.folder_id));
        const value: ReadResult = .{
            .library_id = note.library_id,
            .note_id = note.id,
            .title = try a.dupe(u8, note.title),
            .path = read_path,
            .revision = note.revision,
            .ai_writable = captured.library.ai_readable and captured.library.ai_writable and !note.read_only,
            .read_only = note.read_only,
            .body_md = try a.dupe(u8, note.body_md[start..end]),
            .start_byte = start,
            .end_byte = end,
            .next_byte = if (end < note.body_md.len) end else null,
            .image_refs = try refs.toOwnedSlice(a),
            .outline = if (start == 0) try extractOutline(a, note.body_md, cancel) else &.{},
            .source_ref = try (SourceRef{ .key = note.key(), .revision = note.revision, .range = range }).format(a),
        };
        try self.revalidate(access, guard, cancel);
        return .{ .value = value, .guard = guard };
    }

    pub fn prepareImage(self: Queries, a: Allocator, access: Access, args: ImageArgs, cancel: ?*const CancelToken) !Checked(PreparedImage) {
        if (args.expected_revision == 0 or args.asset_ref.len == 0 or args.asset_ref.len > 128) return error.InvalidArguments;
        const captured = try self.locate(a, access, args.note_id, cancel);
        const note = captured.notes[0];
        try requireRevision(note, args.expected_revision);
        if (local_files.isLocalLibrary(note.library_id)) {
            if (std.mem.indexOf(u8, note.body_md, args.asset_ref) == null) return error.Unavailable;
        } else if (!assets.isReferenced(note.body_md, args.asset_ref)) return error.Unavailable;
        const guard = try documentGuard(a, access, captured.fence, note.key());
        const value: PreparedImage = .{ .key = note.key(), .body_md = note.body_md, .asset_ref = try a.dupe(u8, args.asset_ref) };
        try self.revalidate(access, guard, cancel);
        return .{ .value = value, .guard = guard };
    }

    pub fn resolveSource(self: Queries, a: Allocator, source: SourceRef, cancel: ?*const CancelToken) !SourceResolution {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const captured = try self.store.captureQuery(scratch.allocator(), .{ .access = .user, .library_ids = &.{source.key.library_id}, .documents = .{ .one = source.key.note_id } }, cancel);
        if (captured.len == 0) return .{ .state = .deleted, .key = source.key };
        const note = captured[0].notes[0];
        if (note.revision != source.revision) return .{ .state = .updated, .key = source.key, .revision = note.revision };
        if (source.range.start_byte > source.range.end_byte or !validBoundary(note.body_md, source.range.start_byte) or !validBoundary(note.body_md, source.range.end_byte)) return error.InvalidArguments;
        return .{ .state = .current, .key = source.key, .revision = note.revision, .range = source.range };
    }

    pub fn hasReadableLibrary(self: Queries, a: Allocator, cancel: ?*const CancelToken) !bool {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const libraries = try self.store.captureQuery(scratch.allocator(), .{ .access = .assistant, .documents = .none }, cancel);
        return libraries.len != 0;
    }

    pub fn hasWritableLibrary(self: Queries, a: Allocator, cancel: ?*const CancelToken) !bool {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const libraries = try self.store.captureQuery(scratch.allocator(), .{ .access = .assistant, .documents = .none }, cancel);
        for (libraries) |library| if (library.library.ai_writable) return true;
        return false;
    }

    pub fn create(self: Queries, args: CreateArgs, cancel: ?*const CancelToken) !WriteResult {
        if (!args.library_id.valid()) return error.InvalidArguments;
        if (args.folder_id) |id| if (!id.valid()) return error.InvalidArguments;
        const receipt = try self.store.createAssistantNote(args.library_id, args.folder_id, .{ .title = args.title, .body_md = args.body_md }, cancel);
        return .{ .library_id = receipt.key.library_id, .note_id = receipt.key.note_id, .revision = receipt.revision };
    }

    pub fn update(self: Queries, args: UpdateArgs, cancel: ?*const CancelToken) !WriteResult {
        if (!args.library_id.valid() or !args.note_id.valid() or args.expected_revision == 0) return error.InvalidArguments;
        const receipt = try self.store.updateAssistantNote(.{ .library_id = args.library_id, .note_id = args.note_id }, args.expected_revision, .{ .title = args.title, .body_md = args.body_md, .append = args.mode == .append }, cancel);
        return .{ .library_id = receipt.key.library_id, .note_id = receipt.key.note_id, .revision = receipt.revision };
    }

    pub fn revalidate(self: Queries, access: Access, guard: Guard, cancel: ?*const CancelToken) !void {
        if (access != guard.access) return error.Unavailable;
        return self.store.revalidateQuery(access, guard.fences, guard.target, cancel);
    }

    fn locate(self: Queries, a: Allocator, access: Access, id: model.NoteId, cancel: ?*const CancelToken) !storage.QueryLibrary {
        return self.locateScoped(a, access, null, id, cancel);
    }

    fn locateScoped(self: Queries, a: Allocator, access: Access, library_id: ?model.LibraryId, id: model.NoteId, cancel: ?*const CancelToken) !storage.QueryLibrary {
        if (!id.valid() or (library_id != null and !library_id.?.valid())) return error.InvalidArguments;
        const captured = try self.store.captureQuery(a, .{ .access = access, .library_ids = if (library_id) |lib| &.{lib} else &.{}, .documents = .{ .one = id } }, cancel);
        if (captured.len == 0) return error.Unavailable;
        if (captured.len != 1) return error.InvalidRecordFile;
        return captured[0];
    }

    fn pagination(self: Queries, guard: Guard, operation: enum { list, search }, ids: []const model.LibraryId, folder: ?model.FolderId, query: []const u8, limit: usize) Pagination {
        var auth = Mac.init(&self.store.query_cursor_key);
        auth.update(@tagName(operation));
        auth.update(@tagName(guard.access));
        hashInt(&auth, query.len);
        auth.update(query);
        hashInt(&auth, limit);
        hashInt(&auth, ids.len);
        for (ids) |id| auth.update(&id.bytes);
        const folder_id = folder orelse model.FolderId{};
        auth.update(&folder_id.bytes);
        for (guard.fences) |fence| {
            auth.update(&fence.library_id.bytes);
            hashInt(&auth, fence.library_revision);
            hashInt(&auth, fence.access_revision);
            hashInt(&auth, fence.documents_revision orelse 0);
        }
        return .{ .auth = auth };
    }
};

const Mac = std.crypto.auth.hmac.sha2.HmacSha256;
const whitespace = " \t\r\n";

const Pagination = struct {
    auth: Mac,

    fn token(self: Pagination, start: usize, buffer: []u8) ![]const u8 {
        var auth = self.auth;
        hashInt(&auth, start);
        var mac: [Mac.mac_length]u8 = undefined;
        auth.final(&mac);
        return std.fmt.bufPrint(buffer, "n1:{d}:{s}", .{ start, std.fmt.bytesToHex(mac[0..16].*, .lower) });
    }

    fn format(self: Pagination, a: Allocator, start: usize) ![]const u8 {
        var buffer: [64]u8 = undefined;
        return a.dupe(u8, try self.token(start, &buffer));
    }

    fn offset(self: Pagination, input: ?[]const u8) !usize {
        const text = input orelse return 0;
        if (text.len > 64) return error.InvalidArguments;
        var fields = std.mem.splitScalar(u8, text, ':');
        if (!std.mem.eql(u8, fields.next() orelse "", "n1")) return error.InvalidArguments;
        const start = try decimal(usize, fields.next());
        const signature = fields.next() orelse return error.InvalidArguments;
        if (start == 0 or signature.len != 32 or fields.next() != null) return error.InvalidArguments;
        var buffer: [64]u8 = undefined;
        if (!std.mem.eql(u8, try self.token(start, &buffer), text)) return error.RevisionChanged;
        return start;
    }
};

fn hashInt(auth: *Mac, value: u64) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, value, .little);
    auth.update(&bytes);
}

fn decimal(comptime T: type, text: ?[]const u8) !T {
    const value = text orelse return error.InvalidArguments;
    if (value.len == 0 or value.len > 20) return error.InvalidArguments;
    for (value) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidArguments;
    return std.fmt.parseInt(T, value, 10) catch error.InvalidArguments;
}

fn pageEnd(count: usize, offset: usize, limit: usize) !usize {
    if (offset > count) return error.RevisionChanged;
    return offset + @min(count - offset, limit);
}

fn validateScope(ids: []const model.LibraryId, folder_id: ?model.FolderId) !void {
    if (ids.len > max_library_filter) return error.InvalidArguments;
    if (folder_id) |id| if (!id.valid()) return error.InvalidArguments;
    for (ids, 0..) |id, i| {
        if (!id.valid()) return error.InvalidArguments;
        for (ids[0..i]) |earlier| if (id.eql(earlier)) return error.InvalidArguments;
    }
}

fn guardFor(a: Allocator, access: Access, captured: []const storage.QueryLibrary) !Guard {
    const fences = try a.alloc(storage.QueryFence, captured.len);
    for (fences, captured) |*fence, snapshot| fence.* = snapshot.fence;
    return .{ .access = access, .fences = fences };
}

fn documentGuard(a: Allocator, access: Access, fence: storage.QueryFence, key: model.NoteKey) !Guard {
    return .{ .access = access, .fences = try a.dupe(storage.QueryFence, &.{fence}), .target = key };
}

fn checkCancel(cancel: ?*const CancelToken) !void {
    if (cancel) |token| if (token.isCancelled()) return error.Cancelled;
}

fn requireRevision(note: model.Note, expected: ?u64) !void {
    if (expected) |revision| {
        if (revision == 0) return error.InvalidArguments;
        if (revision != note.revision) return error.RevisionChanged;
    }
}

fn lessEntry(_: void, lhs: ListEntry, rhs: ListEntry) bool {
    if (lhs.kind != rhs.kind) return @backingInt(lhs.kind) < @backingInt(rhs.kind);
    switch (std.ascii.orderIgnoreCase(lhs.name, rhs.name)) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    return switch (lhs.kind) {
        .library => idLess(lhs.library_id, rhs.library_id),
        .folder => idLess(lhs.folder_id.?, rhs.folder_id.?),
        .note => idLess(lhs.note_id.?, rhs.note_id.?),
    };
}

fn idLess(lhs: anytype, rhs: @TypeOf(lhs)) bool {
    return std.mem.order(u8, &lhs.bytes, &rhs.bytes) == .lt;
}

const Path = struct {
    parts: [model.max_folder_depth + 1][]const u8,
    len: usize,

    fn slice(self: *const Path) []const []const u8 {
        return self.parts[0..self.len];
    }
};

fn pathOf(library: model.Library, folder_id: ?model.FolderId) Path {
    var path: Path = .{ .parts = undefined, .len = 1 };
    path.parts[0] = library.name;
    var cursor = folder_id;
    var depth: usize = 0;
    while (cursor) |id| {
        if (1 + depth >= path.parts.len) break;
        const idx = library.folderIndex(id) orelse break;
        const folder = library.folders[idx];
        path.parts[1 + depth] = folder.name;
        depth += 1;
        cursor = folder.parent_id;
    }
    std.mem.reverse([]const u8, path.parts[1 .. 1 + depth]);
    path.len = 1 + depth;
    return path;
}

fn copyPath(a: Allocator, path: Path) ![]const []const u8 {
    const result = try a.alloc([]const u8, path.len);
    for (result, path.slice()) |*dst, part| dst.* = try a.dupe(u8, part);
    return result;
}

const Match = struct {
    quality: enum { title_exact, title, path, body },
    body_position: ?usize = null,
};

const Ranked = struct {
    note: model.Note,
    path: Path,
    match: Match,
};

fn rank(note: model.Note, path: []const []const u8, query: []const u8, cancel: ?*const CancelToken) !?Match {
    if (unicodeEqlIgnoreCase(note.title, query)) return .{ .quality = .title_exact };
    var terms = std.mem.tokenizeAny(u8, query, whitespace);
    var match: Match = .{ .quality = .title };
    while (terms.next()) |term| {
        try checkCancel(cancel);
        if (unicodeFindIgnoreCase(note.title, term) != null) continue;
        if (pathContains(path, term)) {
            if (match.quality == .title) match.quality = .path;
            continue;
        }
        const position = unicodeFindIgnoreCase(note.body_md, term) orelse return null;
        match.quality = .body;
        match.body_position = @min(match.body_position orelse position, position);
    }
    return match;
}

fn pathContains(path: []const []const u8, term: []const u8) bool {
    for (path) |part| if (unicodeFindIgnoreCase(part, term) != null) return true;
    return false;
}

fn isAsciiSlice(text: []const u8) bool {
    for (text) |byte| if (byte >= 0x80) return false;
    return true;
}

const FoldIter = struct {
    it: std.unicode.Utf8Iterator,
    buf: [3]u21 = .{ 0, 0, 0 },
    idx: usize = 0,
    len: usize = 0,

    fn init(text: []const u8) ?FoldIter {
        const view = std.unicode.Utf8View.init(text) catch return null;
        return .{ .it = view.iterator() };
    }

    fn fromValidated(text: []const u8) FoldIter {
        return .{ .it = std.unicode.Utf8View.initUnchecked(text).iterator() };
    }

    fn next(self: *FoldIter) ?u21 {
        if (self.idx < self.len) {
            const cp = self.buf[self.idx];
            self.idx += 1;
            return cp;
        }
        const raw = self.it.nextCodepoint() orelse return null;
        const folded = casefold.fold(raw);
        self.buf = folded.points;
        self.len = folded.len;
        self.idx = 1;
        return self.buf[0];
    }
};

fn unicodeEqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (isAsciiSlice(a) and isAsciiSlice(b)) return std.ascii.eqlIgnoreCase(a, b);
    var ia = FoldIter.init(a) orelse return std.ascii.eqlIgnoreCase(a, b);
    var ib = FoldIter.init(b) orelse return std.ascii.eqlIgnoreCase(a, b);
    while (true) {
        const ca = ia.next();
        const cb = ib.next();
        if (ca == null and cb == null) return true;
        if (ca == null or cb == null or ca.? != cb.?) return false;
    }
}

fn unicodeFindIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (isAsciiSlice(needle) and isAsciiSlice(haystack)) return std.ascii.findIgnoreCase(haystack, needle);
    var needle_folded: [max_query_bytes * 3]u21 = undefined;
    var needle_len: usize = 0;
    var nit = FoldIter.init(needle) orelse return std.ascii.findIgnoreCase(haystack, needle);
    while (nit.next()) |cp| {
        if (needle_len >= needle_folded.len) return std.ascii.findIgnoreCase(haystack, needle);
        needle_folded[needle_len] = cp;
        needle_len += 1;
    }
    if (needle_len == 0) return 0;
    const hview = std.unicode.Utf8View.init(haystack) catch return std.ascii.findIgnoreCase(haystack, needle);
    var outer = hview.iterator();
    while (true) {
        const start_byte = outer.i;
        if (outer.nextCodepoint() == null) break;
        var probe = FoldIter.fromValidated(haystack[start_byte..]);
        var matched: usize = 0;
        while (matched < needle_len) : (matched += 1) {
            const cp = probe.next() orelse break;
            if (cp != needle_folded[matched]) break;
        }
        if (matched == needle_len) return start_byte;
    }
    return null;
}

fn lessMatch(_: void, lhs: Ranked, rhs: Ranked) bool {
    if (lhs.match.quality != rhs.match.quality) return @backingInt(lhs.match.quality) < @backingInt(rhs.match.quality);
    if (lhs.note.updated_at != rhs.note.updated_at) return lhs.note.updated_at > rhs.note.updated_at;
    if (!lhs.note.library_id.eql(rhs.note.library_id)) return idLess(lhs.note.library_id, rhs.note.library_id);
    return idLess(lhs.note.id, rhs.note.id);
}

fn validBoundary(text: []const u8, index: usize) bool {
    return index <= text.len and (index == text.len or text[index] & 0xc0 != 0x80);
}

fn previousBoundary(text: []const u8, end: usize) usize {
    var index = end;
    while (!validBoundary(text, index)) index -= 1;
    return index;
}

fn excerptRange(body: []const u8, position: ?usize) Range {
    const start = previousBoundary(body, (position orelse 0) -| excerpt_context);
    return .{ .start_byte = start, .end_byte = previousBoundary(body, start + @min(body.len - start, excerpt_bytes)) };
}

fn extractOutline(a: Allocator, markdown: []const u8, cancel: ?*const CancelToken) ![]const Heading {
    const max_headings = 128;
    var headings: std.ArrayList(Heading) = .empty;
    errdefer {
        for (headings.items) |h| {
            a.free(h.number);
            a.free(h.text);
        }
        headings.deinit(a);
    }
    var counters: [6]u32 = @splat(0);
    var in_fence: ?struct { ch: u8, len: usize } = null;
    var offset: usize = 0;
    while (offset < markdown.len and headings.items.len < max_headings) {
        try checkCancel(cancel);
        const line_end = std.mem.indexOfScalarPos(u8, markdown, offset, '\n') orelse markdown.len;
        const raw_line = std.mem.trimEnd(u8, markdown[offset..line_end], "\r");
        const line_start = offset;
        offset = if (line_end < markdown.len) line_end + 1 else markdown.len;

        const trimmed = std.mem.trimStart(u8, raw_line, " ");
        if (raw_line.len - trimmed.len > 3) continue;

        if (trimmed.len >= 3 and (trimmed[0] == '`' or trimmed[0] == '~')) {
            const fence_ch = trimmed[0];
            var run: usize = 0;
            while (run < trimmed.len and trimmed[run] == fence_ch) : (run += 1) {}
            if (run >= 3) {
                if (in_fence) |active| {
                    if (active.ch == fence_ch and run >= active.len and std.mem.trim(u8, trimmed[run..], " \t").len == 0) {
                        in_fence = null;
                    }
                } else {
                    in_fence = .{ .ch = fence_ch, .len = run };
                }
                continue;
            }
        }
        if (in_fence != null) continue;

        if (trimmed.len < 2 or trimmed[0] != '#') continue;
        var level: usize = 0;
        while (level < trimmed.len and trimmed[level] == '#') : (level += 1) {}
        if (level == 0 or level > 6 or level >= trimmed.len) continue;
        if (trimmed[level] != ' ' and trimmed[level] != '\t') continue;

        var body = std.mem.trimStart(u8, trimmed[level..], " \t");
        body = std.mem.trimEnd(u8, body, " \t");
        if (body.len > 0 and body[body.len - 1] == '#') {
            var end = body.len;
            while (end > 0 and body[end - 1] == '#') : (end -= 1) {}
            if (end > 0 and (body[end - 1] == ' ' or body[end - 1] == '\t')) {
                body = std.mem.trimEnd(u8, body[0..end], " \t");
            }
        }
        counters[level - 1] += 1;
        for (counters[level..]) |*c| c.* = 0;

        var num_buf: [64]u8 = undefined;
        var num_stream = std.Io.Writer.fixed(&num_buf);
        var wrote: usize = 0;
        for (0..level) |k| {
            if (counters[k] > 0 or k == level - 1) {
                if (wrote > 0) num_stream.writeByte('.') catch break;
                num_stream.print("{d}", .{if (counters[k] > 0) counters[k] else 1}) catch break;
                wrote += 1;
            }
        }
        const number = try a.dupe(u8, num_stream.buffered());
        errdefer a.free(number);
        const text = try a.dupe(u8, body);
        errdefer a.free(text);
        try headings.append(a, .{
            .level = @intCast(level),
            .number = number,
            .text = text,
            .start_byte = line_start,
        });
    }
    return headings.toOwnedSlice(a);
}

test "notes unicode casefold search matches non-ASCII case variants" {
    try std.testing.expect(unicodeEqlIgnoreCase("Éclair", "éclair"));
    try std.testing.expect(unicodeEqlIgnoreCase("Straße", "STRASSE"));
    try std.testing.expect(unicodeFindIgnoreCase("Recipe for Éclair au chocolat", "éclair") != null);
    try std.testing.expect(unicodeFindIgnoreCase("Hauptstraße 12", "strasse") != null);
    try std.testing.expect(unicodeFindIgnoreCase("Greek Ωmega value", "ωmega") != null);
    try std.testing.expect(unicodeFindIgnoreCase("中文笔记标题", "笔记") != null);
}

test "notes read returns outline on first page, skips fenced code blocks, and omits outline on continuation" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try storage.Store.init(a, std.testing.io, tmp.dir);
    defer store.deinit();
    const lib = try store.createLibrary("手册");
    _ = try store.changeLibrary(lib, 1, .{ .ai_readable = true });
    const key = try store.createNote(lib, null, "测试手册");
    const md =
        "# 概览\n" ++
        "正文内容\n" ++
        "## 安装步骤 ##\n" ++
        "```bash\n" ++
        "# 不是标题\n" ++
        "```\n" ++
        "### 验证\n";
    _ = try store.changeNote(key, 1, .{ .save = .{ .title = "测试手册", .body_md = md } });
    const queries: Queries = .{ .store = &store };

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const first = try queries.read(arena.allocator(), .assistant, .{ .library_id = lib, .note_id = key.note_id, .max_bytes = 20 }, null);
    try std.testing.expectEqual(@as(usize, 3), first.value.outline.len);
    try std.testing.expectEqual(@as(u8, 1), first.value.outline[0].level);
    try std.testing.expectEqualStrings("1", first.value.outline[0].number);
    try std.testing.expectEqualStrings("概览", first.value.outline[0].text);
    try std.testing.expectEqual(@as(usize, 0), first.value.outline[0].start_byte);

    try std.testing.expectEqual(@as(u8, 2), first.value.outline[1].level);
    try std.testing.expectEqualStrings("1.1", first.value.outline[1].number);
    try std.testing.expectEqualStrings("安装步骤", first.value.outline[1].text);
    try std.testing.expectEqual(std.mem.indexOf(u8, md, "## 安装步骤").?, first.value.outline[1].start_byte);

    try std.testing.expectEqual(@as(u8, 3), first.value.outline[2].level);
    try std.testing.expectEqualStrings("1.1.1", first.value.outline[2].number);
    try std.testing.expectEqualStrings("验证", first.value.outline[2].text);
    try std.testing.expectEqual(std.mem.indexOf(u8, md, "### 验证").?, first.value.outline[2].start_byte);

    const cont = try queries.read(arena.allocator(), .assistant, .{
        .library_id = lib,
        .note_id = key.note_id,
        .expected_revision = first.value.revision,
        .start_byte = first.value.next_byte.?,
        .max_bytes = 20,
    }, null);
    try std.testing.expectEqual(@as(usize, 0), cont.value.outline.len);
}
