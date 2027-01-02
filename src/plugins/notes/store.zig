//! One application-owned repository for committed note records. The data
//! scope lock serializes processes; this mutex serializes in-process callers.
const std = @import("std");
const model = @import("model.zig");
const local_files = @import("local_files.zig");
const md_config = @import("../markdown_file/config.zig");
const md_file_io = @import("../markdown_file/file_io.zig");
const identity = @import("../../host/identity.zig");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const CancelToken = @import("../../ai/provider.zig").CancelToken;

const library_file = "library.json";
const documents_dir = "documents";
const versions_dir = "versions";
const private_dir: Dir.Permissions = @fromBackingInt(0o700);
const private_file: std.Io.File.Permissions = @fromBackingInt(0o600);
const max_library_bytes = 1024 * 1024;
pub const max_note_bytes = 8 * 1024 * 1024;
const max_version_bytes = max_note_bytes + 64 * 1024;

pub const Visibility = enum { active, include_deleted };

pub const LibraryChange = union(enum) {
    rename: []const u8,
    ai_readable: bool,
    ai_writable: bool,
    delete,
    restore: ?[]const u8,
};

pub const FolderChange = union(enum) {
    rename: []const u8,
    move: ?model.FolderId,
    delete,
    restore: ?[]const u8,
};

pub const NoteChange = union(enum) {
    save: Draft,
    lock: Draft,
    unlock,
    move: ?model.FolderId,
    delete,
    restore,
};

pub const Draft = struct {
    title: []const u8,
    body_md: []const u8,
    append: bool = false,
};

pub const AssistantWriteReceipt = struct {
    key: model.NoteKey,
    revision: u64,
};

pub const QueryAccess = enum { user, assistant };

pub const QueryScope = struct {
    access: QueryAccess,
    library_ids: []const model.LibraryId = &.{},
    folder_id: ?model.FolderId = null,
    documents: union(enum) { none, children, descendants, one: model.NoteId },
};

pub const QueryFence = struct {
    library_id: model.LibraryId,
    library_revision: u64,
    access_revision: u64,
    documents_revision: ?u64,
    note_revision: ?u64 = null,
};

pub const QueryLibrary = struct {
    library: model.Library,
    notes: []const model.Note,
    fence: QueryFence,
};

const CachedNote = struct {
    record: std.json.Parsed(model.Note),
    cost: usize,
    last_used: u64,
};

const max_query_cache_bytes = 32 * 1024 * 1024;

pub const Store = struct {
    allocator: Allocator,
    io: std.Io,
    notes_dir: Dir,
    libraries: Dir,
    mutex: std.Io.Mutex = .init,
    cached_notes: std.AutoHashMapUnmanaged(model.NoteKey, CachedNote) = .empty,
    cached_note_bytes: usize = 0,
    cache_clock: u64 = 0,
    document_revisions: std.AutoHashMapUnmanaged(model.LibraryId, u64) = .empty,
    query_cursor_key: [32]u8,

    /// The composition root supplies an already-open private app data root and
    /// holds its process lock until this repository and its workers close.
    pub fn init(allocator: Allocator, io: std.Io, application_data: Dir) !Store {
        const notes = try ensureDir(io, application_data, "notes", false);
        errdefer notes.close(io);
        var query_cursor_key: [32]u8 = undefined;
        std.c.arc4random_buf(&query_cursor_key, query_cursor_key.len);
        return .{
            .allocator = allocator,
            .io = io,
            .notes_dir = notes,
            .libraries = try ensureDir(io, notes, "libraries", true),
            .query_cursor_key = query_cursor_key,
        };
    }

    pub fn deinit(self: *Store) void {
        self.clearCachedNotes();
        self.cached_notes.deinit(self.allocator);
        self.document_revisions.deinit(self.allocator);
        self.libraries.close(self.io);
        self.notes_dir.close(self.io);
        self.* = undefined;
    }

    /// Presentation preference, separate from document revisions and contents.
    pub fn rememberNote(self: *Store, key: model.NoteKey) !void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        try self.writeRecord(self.libraries, "last-document.json", key, 1024, true);
    }

    pub fn lastNote(self: *Store) ?model.NoteKey {
        const record = self.readRecord(model.NoteKey, self.allocator, self.libraries, "last-document.json", 1024) catch return null;
        defer record.deinit();
        var note = self.loadNote(self.allocator, record.value, .active) catch return null;
        defer note.deinit();
        return record.value;
    }

    /// Old installations may contain documents without a presentation record.
    /// Read existing metadata only; never create a library during restoration.
    pub fn openingNote(self: *Store) ?model.NoteKey {
        if (self.lastNote()) |key| return key;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const libraries = self.listLibraryIds(a, .active) catch return null;
        var latest: ?model.NoteKey = null;
        var updated: i64 = std.math.minInt(i64);
        for (libraries) |library| {
            const notes = self.listNoteSummaries(a, library, .active) catch continue;
            for (notes) |note| {
                const key: model.NoteKey = .{ .library_id = library, .note_id = note.id };
                const before = if (latest) |old| std.mem.order(u8, &key.library_id.bytes, &old.library_id.bytes) == .lt or
                    (key.library_id.eql(old.library_id) and std.mem.order(u8, &key.note_id.bytes, &old.note_id.bytes) == .lt) else true;
                if (note.updated_at > updated or (note.updated_at == updated and before)) {
                    latest = key;
                    updated = note.updated_at;
                }
            }
        }
        return latest;
    }

    pub fn createLibrary(self: *Store, raw_name: []const u8) !model.LibraryId {
        const name = try model.normalizeName(raw_name, model.max_directory_name);
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        try self.requireUniqueLibraryName(name, null);
        const id = model.LibraryId.generate();
        const component = idComponent(id);
        try self.libraries.createDir(self.io, &component, private_dir);
        errdefer self.libraries.deleteDir(self.io, &component) catch {};
        const directory = try self.openLibrary(id);
        defer directory.close(self.io);
        const library: model.Library = .{ .id = id, .name = name };
        try self.writeRecord(directory, library_file, library, max_library_bytes, false);
        return id;
    }

    pub fn loadLocalLibraryState(self: *Store, a: Allocator) !std.json.Parsed(local_files.State) {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        return self.readLocalStateLocked(a);
    }

    pub fn registerLocalFile(self: *Store, abs_path: []const u8) !model.NoteKey {
        try md_config.validatePath(abs_path);
        const canonical = self.canonicalizeLocalPath(self.allocator, abs_path) catch try self.allocator.dupe(u8, abs_path);
        defer self.allocator.free(canonical);
        try md_config.validatePath(canonical);

        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        var parsed = try self.readLocalStateLocked(self.allocator);
        defer parsed.deinit();
        var state = parsed.value;
        const ts = self.now();
        if (state.pathIndex(canonical)) |idx| {
            const entries = try self.allocator.dupe(local_files.Entry, state.entries);
            defer self.allocator.free(entries);
            entries[idx].last_opened_at = ts;
            state.entries = entries;
            try self.writeLocalStateLocked(state);
            return .{ .library_id = local_files.library_id, .note_id = entries[idx].id };
        }
        if (state.entries.len >= local_files.max_entries) return error.TooManyLocalFiles;
        const new_id = model.NoteId.generate();
        const entries = try self.allocator.alloc(local_files.Entry, state.entries.len + 1);
        defer self.allocator.free(entries);
        @memcpy(entries[0..state.entries.len], state.entries);
        entries[state.entries.len] = .{
            .id = new_id,
            .path = canonical,
            .added_at = ts,
            .last_opened_at = ts,
            .revision = 1,
        };
        state.entries = entries;
        state.revision = try identity.advance(state.revision);
        state.access_revision = try identity.advance(state.access_revision);
        try self.writeLocalStateLocked(state);
        return .{ .library_id = local_files.library_id, .note_id = new_id };
    }

    pub fn removeLocalFile(self: *Store, note_id: model.NoteId) !void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        var parsed = try self.readLocalStateLocked(self.allocator);
        defer parsed.deinit();
        var state = parsed.value;
        const idx = state.entryIndex(note_id) orelse return;
        const entries = try self.allocator.alloc(local_files.Entry, state.entries.len - 1);
        defer self.allocator.free(entries);
        @memcpy(entries[0..idx], state.entries[0..idx]);
        @memcpy(entries[idx..], state.entries[idx + 1 ..]);
        state.entries = entries;
        state.revision = try identity.advance(state.revision);
        state.access_revision = try identity.advance(state.access_revision);
        try self.writeLocalStateLocked(state);
    }

    pub fn clearLocalFiles(self: *Store) !void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        var parsed = try self.readLocalStateLocked(self.allocator);
        defer parsed.deinit();
        var state = parsed.value;
        if (state.entries.len == 0) return;
        state.entries = &.{};
        state.revision = try identity.advance(state.revision);
        state.access_revision = try identity.advance(state.access_revision);
        try self.writeLocalStateLocked(state);
    }

    pub fn resolveLocalFilePath(self: *Store, a: Allocator, note_id: model.NoteId) ![]u8 {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        var parsed = try self.readLocalStateLocked(self.allocator);
        defer parsed.deinit();
        const idx = parsed.value.entryIndex(note_id) orelse return error.Unavailable;
        return a.dupe(u8, parsed.value.entries[idx].path);
    }

    pub fn bumpLocalFileRevision(self: *Store, note_id: model.NoteId) !u64 {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        var parsed = try self.readLocalStateLocked(self.allocator);
        defer parsed.deinit();
        var state = parsed.value;
        const idx = state.entryIndex(note_id) orelse return error.Unavailable;
        const entries = try self.allocator.dupe(local_files.Entry, state.entries);
        defer self.allocator.free(entries);
        entries[idx].revision = try identity.advance(entries[idx].revision);
        entries[idx].last_opened_at = self.now();
        state.entries = entries;
        state.revision = try identity.advance(state.revision);
        try self.writeLocalStateLocked(state);
        return entries[idx].revision;
    }

    fn canonicalizeLocalPath(self: *Store, a: Allocator, abs_path: []const u8) ![]u8 {
        const parent_path = std.fs.path.dirname(abs_path) orelse "/";
        const base = std.fs.path.basename(abs_path);
        if (base.len == 0) return error.InvalidMarkdownPath;
        var parent = try Dir.openDirAbsolute(self.io, parent_path, .{ .follow_symlinks = true });
        defer parent.close(self.io);
        var buf: [Dir.max_path_bytes]u8 = undefined;
        const n = try parent.realPathFile(self.io, base, &buf);
        return a.dupe(u8, buf[0..n]);
    }

    fn readLocalStateLocked(self: *Store, a: Allocator) !std.json.Parsed(local_files.State) {
        const parsed = self.readRecord(local_files.State, a, self.notes_dir, local_files.manifest_filename, local_files.max_manifest_bytes) catch |err| switch (err) {
            error.FileNotFound => return std.json.parseFromSlice(local_files.State, a, "{}", .{ .allocate = .alloc_always }),
            else => return err,
        };
        errdefer parsed.deinit();
        try parsed.value.validate();
        return parsed;
    }

    fn writeLocalStateLocked(self: *Store, state: local_files.State) !void {
        try state.validate();
        try self.writeRecord(self.notes_dir, local_files.manifest_filename, state, local_files.max_manifest_bytes, true);
    }

    pub fn loadLibrary(self: *Store, a: Allocator, id: model.LibraryId, visibility: Visibility) !std.json.Parsed(model.Library) {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        if (local_files.isLocalLibrary(id)) {
            var state = try self.readLocalStateLocked(self.allocator);
            defer state.deinit();
            const encoded = try std.json.Stringify.valueAlloc(self.allocator, local_files.synthesizeLibrary(state.value), .{});
            defer self.allocator.free(encoded);
            return std.json.parseFromSlice(model.Library, a, encoded, .{ .allocate = .alloc_always });
        }
        const directory = try self.openLibrary(id);
        defer directory.close(self.io);
        const library = try self.readLibrary(a, directory, id);
        errdefer library.deinit();
        if (visibility == .active and library.value.deleted_at != null) return error.Unavailable;
        return library;
    }

    /// IDs are stable across changes. The caller owns the returned slice.
    pub fn listLibraryIds(self: *Store, a: Allocator, visibility: Visibility) ![]model.LibraryId {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        var ids: std.ArrayList(model.LibraryId) = .empty;
        errdefer ids.deinit(a);
        var entries = self.libraries.iterate();
        while (try entries.next(self.io)) |entry| {
            const id = entryLibraryId(entry.name) orelse continue;
            const directory = try self.openLibrary(id);
            defer directory.close(self.io);
            const library = self.readLibrary(self.allocator, directory, id) catch |err| switch (err) {
                // A process can stop between creating the directory and
                // committing its first library record.
                error.FileNotFound => continue,
                else => return err,
            };
            defer library.deinit();
            if (visibility == .active and library.value.deleted_at != null) continue;
            try ids.append(a, id);
        }
        return ids.toOwnedSlice(a);
    }

    pub fn changeLibrary(self: *Store, id: model.LibraryId, expected_revision: u64, change: LibraryChange) !u64 {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        if (local_files.isLocalLibrary(id)) {
            var parsed = try self.readLocalStateLocked(self.allocator);
            defer parsed.deinit();
            var state = parsed.value;
            try checkRevision(state.revision, expected_revision);
            switch (change) {
                .ai_readable => |enabled| {
                    if (state.ai_readable == enabled and (enabled or !state.ai_writable)) return state.revision;
                    state.ai_readable = enabled;
                    if (!enabled) state.ai_writable = false;
                },
                .ai_writable => |enabled| {
                    if (state.ai_writable == enabled and (!enabled or state.ai_readable)) return state.revision;
                    state.ai_writable = enabled;
                    if (enabled) state.ai_readable = true;
                },
                .rename, .delete, .restore => return error.Unavailable,
            }
            state.access_revision = try identity.advance(state.access_revision);
            state.revision = try identity.advance(state.revision);
            try self.writeLocalStateLocked(state);
            return state.revision;
        }
        const directory = try self.openLibrary(id);
        defer directory.close(self.io);
        var record = try self.readLibrary(self.allocator, directory, id);
        defer record.deinit();
        const library = &record.value;
        try checkRevision(library.revision, expected_revision);
        if (library.deleted_at != null and change != .restore) return error.Unavailable;
        switch (change) {
            .rename => |raw_name| {
                const name = try model.normalizeName(raw_name, model.max_directory_name);
                if (std.mem.eql(u8, name, library.name)) return library.revision;
                try self.requireUniqueLibraryName(name, library.id);
                try self.requireNoProtectedNotes(directory, library.*, null);
                library.name = name;
            },
            .ai_readable => |enabled| {
                if (library.ai_readable == enabled and (enabled or !library.ai_writable)) return library.revision;
                library.ai_readable = enabled;
                if (!enabled) library.ai_writable = false;
                library.access_revision = try identity.advance(library.access_revision);
            },
            .ai_writable => |enabled| {
                if (library.ai_writable == enabled and (!enabled or library.ai_readable)) return library.revision;
                library.ai_writable = enabled;
                if (enabled) library.ai_readable = true;
                library.access_revision = try identity.advance(library.access_revision);
            },
            .delete => {
                try self.requireNoProtectedNotes(directory, library.*, null);
                library.deleted_at = self.now();
                library.access_revision = try identity.advance(library.access_revision);
            },
            .restore => |new_name| {
                if (library.deleted_at == null) return error.NotDeleted;
                const name = if (new_name) |raw| try model.normalizeName(raw, model.max_directory_name) else library.name;
                try self.requireUniqueLibraryName(name, library.id);
                if (!std.mem.eql(u8, name, library.name)) try self.requireNoProtectedNotes(directory, library.*, null);
                library.name = name;
                library.deleted_at = null;
                library.access_revision = try identity.advance(library.access_revision);
            },
        }
        return self.commitLibrary(directory, library);
    }

    pub fn createFolder(self: *Store, library_id: model.LibraryId, parent: ?model.FolderId, raw_name: []const u8, expected_revision: u64) !model.FolderId {
        if (local_files.isLocalLibrary(library_id)) return error.Unavailable;
        const name = try model.normalizeName(raw_name, model.max_directory_name);
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        const directory = try self.openLibrary(library_id);
        defer directory.close(self.io);
        var record = try self.readLibrary(self.allocator, directory, library_id);
        defer record.deinit();
        const library = &record.value;
        try checkRevision(library.revision, expected_revision);
        try requireVisibleFolder(library.*, parent);
        const id = model.FolderId.generate();
        const folders = try self.allocator.alloc(model.Folder, library.folders.len + 1);
        defer self.allocator.free(folders);
        @memcpy(folders[0..library.folders.len], library.folders);
        folders[folders.len - 1] = .{ .id = id, .parent_id = parent, .name = name, .sort_order = folders.len - 1 };
        library.folders = folders;
        _ = try self.commitLibrary(directory, library);
        return id;
    }

    pub fn changeFolder(self: *Store, library_id: model.LibraryId, id: model.FolderId, expected_revision: u64, change: FolderChange) !u64 {
        if (local_files.isLocalLibrary(library_id)) return error.Unavailable;
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        const directory = try self.openLibrary(library_id);
        defer directory.close(self.io);
        var record = try self.readLibrary(self.allocator, directory, library_id);
        defer record.deinit();
        const library = &record.value;
        try checkRevision(library.revision, expected_revision);
        const i = library.folderIndex(id) orelse return error.Unavailable;
        const folders = try self.allocator.dupe(model.Folder, library.folders);
        defer self.allocator.free(folders);
        library.folders = folders;
        const folder = &folders[i];
        if (change != .restore) try requireVisibleFolder(library.*, id);
        switch (change) {
            .rename => |raw_name| {
                const name = try model.normalizeName(raw_name, model.max_directory_name);
                if (std.mem.eql(u8, name, folder.name)) return library.revision;
                try self.requireNoProtectedNotes(directory, library.*, id);
                folder.name = name;
            },
            .move => |target| {
                try requireVisibleFolder(library.*, target);
                if (std.meta.eql(folder.parent_id, target)) return library.revision;
                if (library.containsFolder(id, target)) return error.FolderDepthExceeded;
                try self.requireNoProtectedNotes(directory, library.*, id);
                folder.parent_id = target;
            },
            .delete => {
                try self.requireNoProtectedNotes(directory, library.*, id);
                folder.deleted_at = self.now();
            },
            .restore => |new_name| {
                if (folder.deleted_at == null) return error.NotDeleted;
                if (!library.folderVisible(folder.parent_id)) return error.ParentDeleted;
                if (new_name) |raw_name| {
                    const name = try model.normalizeName(raw_name, model.max_directory_name);
                    if (!std.mem.eql(u8, name, folder.name)) try self.requireNoProtectedNotes(directory, library.*, id);
                    folder.name = name;
                }
                folder.deleted_at = null;
            },
        }
        return self.commitLibrary(directory, library);
    }

    pub fn createNote(self: *Store, library_id: model.LibraryId, folder_id: ?model.FolderId, raw_title: []const u8) !model.NoteKey {
        if (local_files.isLocalLibrary(library_id)) return error.Unavailable;
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        return (try self.createNoteLocked(library_id, folder_id, .{ .title = raw_title, .body_md = "" }, false, null)).key;
    }

    /// Assistant writes can only create or save notes inside an explicitly
    /// authorized existing library. The permission check and commit share a lock.
    pub fn createAssistantNote(self: *Store, library_id: model.LibraryId, folder_id: ?model.FolderId, draft: Draft, cancel: ?*const CancelToken) !AssistantWriteReceipt {
        if (local_files.isLocalLibrary(library_id)) return error.Unavailable;
        try checkQueryCancel(cancel);
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        return self.createNoteLocked(library_id, folder_id, draft, true, cancel);
    }

    fn createNoteLocked(self: *Store, library_id: model.LibraryId, folder_id: ?model.FolderId, draft: Draft, assistant: bool, cancel: ?*const CancelToken) !AssistantWriteReceipt {
        try checkQueryCancel(cancel);
        const directory = try self.openLibrary(library_id);
        defer directory.close(self.io);
        const library = try self.readLibrary(self.allocator, directory, library_id);
        defer library.deinit();
        if (assistant) try requireAssistantWrite(library.value);
        try requireVisibleFolder(library.value, folder_id);
        if (draft.body_md.len > max_note_bytes) return error.RecordTooLarge;
        const created_at = self.now();
        const note: model.Note = .{
            .id = model.NoteId.generate(),
            .library_id = library_id,
            .folder_id = folder_id,
            .title = try model.normalizeName(draft.title, model.max_title),
            .body_md = draft.body_md,
            .created_at = created_at,
            .updated_at = created_at,
        };
        try note.validate(library.value);
        try checkQueryCancel(cancel);
        const documents = try ensureDir(self.io, directory, documents_dir, false);
        defer documents.close(self.io);
        const filename = noteFilename(note.id);
        const query_revision = try self.nextDocumentRevision(library_id);
        try checkQueryCancel(cancel);
        try self.writeRecord(documents, &filename, note, max_note_bytes, false);
        self.documentCommitted(note.key(), query_revision);
        return .{ .key = note.key(), .revision = note.revision };
    }

    pub fn loadNote(self: *Store, a: Allocator, key: model.NoteKey, visibility: Visibility) !std.json.Parsed(model.Note) {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        if (local_files.isLocalLibrary(key.library_id)) {
            var state = try self.readLocalStateLocked(self.allocator);
            defer state.deinit();
            const idx = state.value.entryIndex(key.note_id) orelse return error.Unavailable;
            const entry = state.value.entries[idx];
            const arena = try a.create(std.heap.ArenaAllocator);
            arena.* = .init(a);
            errdefer {
                arena.deinit();
                a.destroy(arena);
            }
            const aa = arena.allocator();
            const loaded = try md_file_io.loadFile(self.io, aa, entry.path);
            var title_buf: [model.max_title * 4]u8 = undefined;
            const title = try aa.dupe(u8, local_files.titleFromPath(entry.path, &title_buf));
            const note: model.Note = .{
                .id = entry.id,
                .library_id = local_files.library_id,
                .folder_id = null,
                .title = title,
                .body_md = loaded.body,
                .read_only = loaded.read_only,
                .revision = entry.revision,
                .created_at = entry.added_at,
                .updated_at = local_files.timestampMsFromNs(loaded.stamp.mtime_ns),
            };
            return .{ .arena = arena, .value = note };
        }
        const directory = try self.openLibrary(key.library_id);
        defer directory.close(self.io);
        const library = try self.readLibrary(self.allocator, directory, key.library_id);
        defer library.deinit();
        const documents = try self.openDocuments(directory, false);
        defer documents.close(self.io);
        const note = try self.readNote(a, documents, key.note_id, library.value);
        errdefer note.deinit();
        if (visibility == .active and !note.value.visible(library.value)) return error.Unavailable;
        return note;
    }

    pub const NoteSummary = struct {
        id: model.NoteId,
        library_id: model.LibraryId,
        folder_id: ?model.FolderId,
        title: []const u8,
        schema_version: u32 = model.schema_version,
        read_only: bool = false,
        revision: u64 = 1,
        deleted_at: ?i64 = null,
        updated_at: i64,

        fn metadata(self: NoteSummary) model.Note {
            var note: model.Note = undefined;
            inline for (@typeInfo(model.Note).@"struct".field_names) |field| {
                @field(note, field) = if (@hasField(NoteSummary, field))
                    @field(self, field)
                else if (comptime std.mem.eql(u8, field, "body_md"))
                    ""
                else
                    null;
            }
            return note;
        }
    };

    /// Lists metadata in one pass without keeping or parsing Markdown into
    /// allocated strings. Opening a document still validates its full record.
    pub fn listNoteSummaries(self: *Store, a: Allocator, library_id: model.LibraryId, visibility: Visibility) ![]NoteSummary {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        if (local_files.isLocalLibrary(library_id)) {
            var state = try self.readLocalStateLocked(self.allocator);
            defer state.deinit();
            var summaries = try a.alloc(NoteSummary, state.value.entries.len);
            errdefer {
                for (summaries) |s| a.free(s.title);
                a.free(summaries);
            }
            var built: usize = 0;
            errdefer for (summaries[0..built]) |s| a.free(s.title);
            var title_buf: [model.max_title * 4]u8 = undefined;
            for (state.value.entries, 0..) |entry, i| {
                summaries[i] = .{
                    .id = entry.id,
                    .library_id = local_files.library_id,
                    .folder_id = null,
                    .title = try a.dupe(u8, local_files.titleFromPath(entry.path, &title_buf)),
                    .read_only = false,
                    .revision = entry.revision,
                    .updated_at = entry.last_opened_at,
                };
                built = i + 1;
            }
            return summaries;
        }
        const directory = try self.openLibrary(library_id);
        defer directory.close(self.io);
        const library = try self.readLibrary(self.allocator, directory, library_id);
        defer library.deinit();
        if (visibility == .active and library.value.deleted_at != null) return error.Unavailable;
        const documents = self.openDocuments(directory, true) catch |err| switch (err) {
            error.FileNotFound => return a.alloc(NoteSummary, 0),
            else => return err,
        };
        defer documents.close(self.io);
        var summaries: std.ArrayList(NoteSummary) = .empty;
        errdefer {
            for (summaries.items) |summary| a.free(summary.title);
            summaries.deinit(a);
        }
        var entries = documents.iterate();
        while (try entries.next(self.io)) |entry| {
            const id = entryNoteId(entry.name) orelse continue;
            const file = try self.openRecord(documents, entry.name, max_note_bytes);
            defer file.close(self.io);
            var buffer: [4096]u8 = undefined;
            var stream = file.reader(self.io, &buffer);
            var tokens = std.json.Reader.init(self.allocator, &stream.interface);
            defer tokens.deinit();
            const parsed = try std.json.parseFromTokenSource(NoteSummary, self.allocator, &tokens, .{ .ignore_unknown_fields = true, .max_value_len = max_note_bytes });
            defer parsed.deinit();
            var summary = parsed.value;
            if (!summary.id.eql(id)) return error.InvalidNote;
            const note = summary.metadata();
            try note.validate(library.value);
            if (visibility == .active and !note.visible(library.value)) continue;
            try summaries.ensureUnusedCapacity(a, 1);
            summary.title = try a.dupe(u8, summary.title);
            summaries.appendAssumeCapacity(summary);
        }
        return summaries.toOwnedSlice(a);
    }

    /// IDs are scoped to the requested library. The caller owns the result.
    pub fn listNoteIds(self: *Store, a: Allocator, library_id: model.LibraryId, visibility: Visibility) ![]model.NoteId {
        const summaries = try self.listNoteSummaries(self.allocator, library_id, visibility);
        defer {
            for (summaries) |summary| self.allocator.free(summary.title);
            self.allocator.free(summaries);
        }
        const ids = try a.alloc(model.NoteId, summaries.len);
        for (ids, summaries) |*id, summary| id.* = summary.id;
        return ids;
    }

    pub const NoteVersionSummary = struct {
        id: [32]u8,
        version_number: u64,
        label: []u8,
        auto_backup: bool,
        source_revision: u64,
        title: []u8,
        created_at: i64,
        body_bytes: usize,

        pub fn deinit(self: NoteVersionSummary, a: Allocator) void {
            a.free(self.label);
            a.free(self.title);
        }
    };

    pub fn archiveNoteVersion(self: *Store, a: Allocator, key: model.NoteKey, raw_label: []const u8, auto_backup: bool) !NoteVersionSummary {
        if (local_files.isLocalLibrary(key.library_id)) return error.UnsupportedLibrary;
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        const lib_dir = try self.openLibrary(key.library_id);
        defer lib_dir.close(self.io);
        const library = try self.readLibrary(self.allocator, lib_dir, key.library_id);
        defer library.deinit();
        if (library.value.deleted_at != null) return error.Unavailable;
        const documents = try self.openDocuments(lib_dir, false);
        defer documents.close(self.io);
        const note = try self.readNote(self.allocator, documents, key.note_id, library.value);
        defer note.deinit();
        if (!note.value.visible(library.value)) return error.Unavailable;

        const versions_root = try ensureDir(self.io, lib_dir, versions_dir, false);
        defer versions_root.close(self.io);
        const note_comp = idComponent(key.note_id);
        const note_versions_dir = try ensureDir(self.io, versions_root, &note_comp, true);
        defer note_versions_dir.close(self.io);

        var count: usize = 0;
        var max_num: u64 = 0;
        var entries = note_versions_dir.iterate();
        while (try entries.next(self.io)) |entry| {
            if (!entryVersionId(entry.name)) continue;
            count += 1;
            const rec = self.readVersionRecord(self.allocator, note_versions_dir, entry.name, key) catch continue;
            defer rec.deinit();
            if (rec.value.version_number > max_num) max_num = rec.value.version_number;
        }
        if (count >= model.max_versions_per_note) return error.VersionLimitReached;
        const next_num: u64 = if (max_num == 0) 1 else try identity.advance(max_num);

        var default_label_buf: [32]u8 = undefined;
        const clean_label = model.normalizeName(raw_label, model.max_version_label) catch |err| switch (err) {
            error.NameTooLong => blk: {
                const trimmed_src = std.mem.trim(u8, raw_label, " \t\r\n");
                var iter = (std.unicode.Utf8View.init(trimmed_src) catch break :blk try std.fmt.bufPrint(&default_label_buf, "V{d}", .{next_num})).iterator();
                var chars: usize = 0;
                var end: usize = 0;
                while (iter.nextCodepointSlice()) |_| {
                    if (chars >= model.max_version_label) break;
                    chars += 1;
                    end = iter.i;
                }
                break :blk model.normalizeName(trimmed_src[0..end], model.max_version_label) catch try std.fmt.bufPrint(&default_label_buf, "V{d}", .{next_num});
            },
            else => try std.fmt.bufPrint(&default_label_buf, "V{d}", .{next_num}),
        };

        const ver_id = idComponent(model.NoteId.generate());
        const filename = ver_id ++ ".json".*;
        const created_at = self.now();
        const version: model.NoteVersion = .{
            .id = &ver_id,
            .note_id = key.note_id,
            .library_id = key.library_id,
            .version_number = next_num,
            .label = clean_label,
            .auto_backup = auto_backup,
            .source_revision = note.value.revision,
            .title = note.value.title,
            .body_md = note.value.body_md,
            .created_at = created_at,
        };
        try version.validate(key);
        try self.writeRecord(note_versions_dir, &filename, version, max_version_bytes, false);

        const label_dup = try a.dupe(u8, clean_label);
        errdefer a.free(label_dup);
        const title_dup = try a.dupe(u8, note.value.title);
        return .{
            .id = ver_id,
            .version_number = next_num,
            .label = label_dup,
            .auto_backup = auto_backup,
            .source_revision = note.value.revision,
            .title = title_dup,
            .created_at = created_at,
            .body_bytes = note.value.body_md.len,
        };
    }

    pub fn listNoteVersions(self: *Store, a: Allocator, key: model.NoteKey) ![]NoteVersionSummary {
        if (local_files.isLocalLibrary(key.library_id)) return error.UnsupportedLibrary;
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        const lib_dir = try self.openLibrary(key.library_id);
        defer lib_dir.close(self.io);
        const versions_root = lib_dir.openDir(self.io, versions_dir, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return try a.alloc(NoteVersionSummary, 0),
            else => return err,
        };
        defer versions_root.close(self.io);
        const note_comp = idComponent(key.note_id);
        const note_versions_dir = versions_root.openDir(self.io, &note_comp, .{ .follow_symlinks = false, .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return try a.alloc(NoteVersionSummary, 0),
            else => return err,
        };
        defer note_versions_dir.close(self.io);

        var items: std.ArrayList(NoteVersionSummary) = .empty;
        errdefer {
            for (items.items) |it| it.deinit(a);
            items.deinit(a);
        }
        var entries = note_versions_dir.iterate();
        while (try entries.next(self.io)) |entry| {
            if (!entryVersionId(entry.name)) continue;
            const rec = self.readVersionRecord(self.allocator, note_versions_dir, entry.name, key) catch continue;
            defer rec.deinit();
            var id_buf: [32]u8 = undefined;
            @memcpy(&id_buf, rec.value.id[0..32]);
            const label_dup = try a.dupe(u8, rec.value.label);
            errdefer a.free(label_dup);
            const title_dup = try a.dupe(u8, rec.value.title);
            errdefer a.free(title_dup);
            try items.append(a, .{
                .id = id_buf,
                .version_number = rec.value.version_number,
                .label = label_dup,
                .auto_backup = rec.value.auto_backup,
                .source_revision = rec.value.source_revision,
                .title = title_dup,
                .created_at = rec.value.created_at,
                .body_bytes = rec.value.body_md.len,
            });
        }
        std.mem.sort(NoteVersionSummary, items.items, {}, struct {
            fn less(_: void, lhs: NoteVersionSummary, rhs: NoteVersionSummary) bool {
                if (lhs.version_number != rhs.version_number) return lhs.version_number > rhs.version_number;
                return lhs.created_at > rhs.created_at;
            }
        }.less);
        return items.toOwnedSlice(a);
    }

    pub fn loadNoteVersion(self: *Store, a: Allocator, key: model.NoteKey, version_id: []const u8) !std.json.Parsed(model.NoteVersion) {
        if (local_files.isLocalLibrary(key.library_id)) return error.UnsupportedLibrary;
        if (!model.validVersionId(version_id)) return error.InvalidVersionId;
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        const lib_dir = try self.openLibrary(key.library_id);
        defer lib_dir.close(self.io);
        const versions_root = try lib_dir.openDir(self.io, versions_dir, .{ .follow_symlinks = false });
        defer versions_root.close(self.io);
        const note_comp = idComponent(key.note_id);
        const note_versions_dir = try versions_root.openDir(self.io, &note_comp, .{ .follow_symlinks = false });
        defer note_versions_dir.close(self.io);
        var filename: [37]u8 = undefined;
        @memcpy(filename[0..32], version_id);
        @memcpy(filename[32..37], ".json");
        const rec = try self.readVersionRecord(a, note_versions_dir, &filename, key);
        errdefer rec.deinit();
        if (!std.mem.eql(u8, rec.value.id, version_id)) return error.InvalidVersionId;
        return rec;
    }

    pub fn deleteNoteVersion(self: *Store, key: model.NoteKey, version_id: []const u8) !void {
        if (local_files.isLocalLibrary(key.library_id)) return error.UnsupportedLibrary;
        if (!model.validVersionId(version_id)) return error.InvalidVersionId;
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        const lib_dir = try self.openLibrary(key.library_id);
        defer lib_dir.close(self.io);
        const versions_root = try lib_dir.openDir(self.io, versions_dir, .{ .follow_symlinks = false });
        defer versions_root.close(self.io);
        const note_comp = idComponent(key.note_id);
        const note_versions_dir = try versions_root.openDir(self.io, &note_comp, .{ .follow_symlinks = false });
        defer note_versions_dir.close(self.io);
        var filename: [37]u8 = undefined;
        @memcpy(filename[0..32], version_id);
        @memcpy(filename[32..37], ".json");
        try note_versions_dir.deleteFile(self.io, &filename);
    }

    fn readVersionRecord(self: *Store, a: Allocator, directory: Dir, filename: []const u8, key: model.NoteKey) !std.json.Parsed(model.NoteVersion) {
        const record = try self.readRecord(model.NoteVersion, a, directory, filename, max_version_bytes);
        errdefer record.deinit();
        try record.value.validate(key);
        return record;
    }

    pub fn changeNote(self: *Store, key: model.NoteKey, expected_revision: u64, change: NoteChange) !u64 {
        return (try self.commitNote(key, expected_revision, change)).revision;
    }

    pub const NoteCommit = struct {
        revision: u64,
        timestamps: model.Timestamps,
    };

    /// Lock commits the full draft and protected state in the same record.
    pub fn commitNote(self: *Store, key: model.NoteKey, expected_revision: u64, change: NoteChange) !NoteCommit {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        return self.commitNoteLocked(key, expected_revision, change, false, null);
    }

    pub fn updateAssistantNote(self: *Store, key: model.NoteKey, expected_revision: u64, draft: Draft, cancel: ?*const CancelToken) !AssistantWriteReceipt {
        try checkQueryCancel(cancel);
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        if (local_files.isLocalLibrary(key.library_id)) {
            var parsed = try self.readLocalStateLocked(self.allocator);
            defer parsed.deinit();
            var state = parsed.value;
            if (!state.ai_readable or !state.ai_writable) return error.Unavailable;
            const idx = state.entryIndex(key.note_id) orelse return error.Unavailable;
            const entry = state.entries[idx];
            try checkRevision(entry.revision, expected_revision);
            const loaded = md_file_io.loadFile(self.io, self.allocator, entry.path) catch |err| switch (err) {
                error.FileNotFound => return error.Unavailable,
                error.AccessDenied => return error.ReadOnly,
                else => return err,
            };
            defer self.allocator.free(loaded.body);
            if (loaded.read_only) return error.ReadOnly;
            var joined: ?[]u8 = null;
            defer if (joined) |buf| self.allocator.free(buf);
            const next_body: []const u8 = if (draft.append and loaded.body.len != 0 and draft.body_md.len != 0) blk: {
                const sep: []const u8 = if (std.mem.endsWith(u8, loaded.body, "\n")) "\n" else "\n\n";
                if (loaded.body.len + sep.len + draft.body_md.len > max_note_bytes) return error.RecordTooLarge;
                joined = try std.mem.concat(self.allocator, u8, &.{ loaded.body, sep, draft.body_md });
                break :blk joined.?;
            } else if (!draft.append or loaded.body.len == 0) blk: {
                if (draft.body_md.len > max_note_bytes) return error.RecordTooLarge;
                break :blk draft.body_md;
            } else loaded.body;
            if (!std.unicode.utf8ValidateSlice(next_body)) return error.InvalidBody;
            try checkQueryCancel(cancel);
            _ = try md_file_io.saveFileAtomic(self.io, self.allocator, entry.path, next_body, loaded.stamp, false);
            const entries = try self.allocator.dupe(local_files.Entry, state.entries);
            defer self.allocator.free(entries);
            entries[idx].revision = try identity.advance(entries[idx].revision);
            entries[idx].last_opened_at = self.now();
            state.entries = entries;
            state.revision = try identity.advance(state.revision);
            try self.writeLocalStateLocked(state);
            return .{ .key = key, .revision = entries[idx].revision };
        }
        const committed = try self.commitNoteLocked(key, expected_revision, .{ .save = draft }, true, cancel);
        return .{ .key = key, .revision = committed.revision };
    }

    fn commitNoteLocked(self: *Store, key: model.NoteKey, expected_revision: u64, change: NoteChange, assistant: bool, cancel: ?*const CancelToken) !NoteCommit {
        try checkQueryCancel(cancel);
        const directory = try self.openLibrary(key.library_id);
        defer directory.close(self.io);
        const library = try self.readLibrary(self.allocator, directory, key.library_id);
        defer library.deinit();
        if (assistant) try requireAssistantWrite(library.value);
        const documents = try self.openDocuments(directory, false);
        defer documents.close(self.io);
        var record = try self.readNote(self.allocator, documents, key.note_id, library.value);
        defer record.deinit();
        const note = &record.value;
        try checkRevision(note.revision, expected_revision);
        if (change != .restore) {
            if (!note.visible(library.value)) return error.Unavailable;
            if (note.read_only and change != .unlock) return error.ReadOnly;
        }
        var appended_body: ?[]u8 = null;
        defer if (appended_body) |buf| self.allocator.free(buf);
        switch (change) {
            .save, .lock => |draft| {
                if (draft.body_md.len > max_note_bytes) return error.RecordTooLarge;
                note.title = try model.normalizeName(draft.title, model.max_title);
                if (draft.append and note.body_md.len != 0 and draft.body_md.len != 0) {
                    const sep: []const u8 = if (std.mem.endsWith(u8, note.body_md, "\n")) "\n" else "\n\n";
                    if (note.body_md.len + sep.len + draft.body_md.len > max_note_bytes) return error.RecordTooLarge;
                    const joined = try std.mem.concat(self.allocator, u8, &.{ note.body_md, sep, draft.body_md });
                    appended_body = joined;
                    note.body_md = joined;
                } else if (!draft.append or note.body_md.len == 0) {
                    note.body_md = draft.body_md;
                }
                note.read_only = change == .lock;
            },
            .unlock => {
                if (!note.read_only) return .{ .revision = note.revision, .timestamps = note.timestamps() };
                note.read_only = false;
            },
            .move => |folder_id| {
                try requireVisibleFolder(library.value, folder_id);
                if (std.meta.eql(note.folder_id, folder_id)) return .{ .revision = note.revision, .timestamps = note.timestamps() };
                note.folder_id = folder_id;
            },
            .delete => note.deleted_at = self.now(),
            .restore => {
                if (note.deleted_at == null) return error.NotDeleted;
                if (!library.value.folderVisible(note.folder_id)) return error.ParentDeleted;
                note.deleted_at = null;
            },
        }
        note.created_at = note.timestamps().created_at;
        note.revision = try identity.advance(note.revision);
        note.updated_at = self.now();
        try note.validate(library.value);
        const filename = noteFilename(note.id);
        const query_revision = try self.nextDocumentRevision(key.library_id);
        try checkQueryCancel(cancel);
        try self.writeRecord(documents, &filename, note.*, max_note_bytes, true);
        self.documentCommitted(key, query_revision);
        return .{ .revision = note.revision, .timestamps = note.timestamps() };
    }

    /// Capture only the caller's current scope. Callers allocate in a query
    /// arena, then rank/format on their worker after the storage lock is released.
    pub fn captureQuery(self: *Store, a: Allocator, scope: QueryScope, cancel: ?*const CancelToken) ![]const QueryLibrary {
        try checkQueryCancel(cancel);
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        var libraries: std.ArrayList(QueryLibrary) = .empty;
        if (scope.library_ids.len != 0) {
            for (scope.library_ids) |id| {
                if (local_files.isLocalLibrary(id)) {
                    if (try self.captureLocalLibraryLocked(a, scope, cancel)) |local_lib| try libraries.append(a, local_lib);
                } else if (try self.captureLibrary(a, id, scope, cancel)) |library| try libraries.append(a, library);
            }
        } else {
            if (try self.captureLocalLibraryLocked(a, scope, cancel)) |local_lib| try libraries.append(a, local_lib);
            var entries = self.libraries.iterate();
            while (try entries.next(self.io)) |entry| {
                try checkQueryCancel(cancel);
                const id = entryLibraryId(entry.name) orelse continue;
                if (try self.captureLibrary(a, id, scope, cancel)) |library| try libraries.append(a, library);
            }
        }
        try checkQueryCancel(cancel);
        std.mem.sort(QueryLibrary, libraries.items, {}, struct {
            fn less(_: void, lhs: QueryLibrary, rhs: QueryLibrary) bool {
                return std.mem.order(u8, &lhs.library.id.bytes, &rhs.library.id.bytes) == .lt;
            }
        }.less);
        return libraries.toOwnedSlice(a);
    }

    /// Recheck current authorization before the caller publishes a result.
    /// Permission failures take precedence over stale-revision diagnostics.
    pub fn revalidateQuery(self: *Store, access: QueryAccess, fences: []const QueryFence, target: ?model.NoteKey, cancel: ?*const CancelToken) !void {
        try checkQueryCancel(cancel);
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        var changed = false;
        for (fences) |fence| {
            try checkQueryCancel(cancel);
            if (local_files.isLocalLibrary(fence.library_id)) {
                var parsed = self.readLocalStateLocked(self.allocator) catch return error.Unavailable;
                defer parsed.deinit();
                const state = parsed.value;
                if (state.entries.len == 0 or (access == .assistant and !state.ai_readable)) return error.Unavailable;
                if (target) |key| if (local_files.isLocalLibrary(key.library_id)) {
                    const idx = state.entryIndex(key.note_id) orelse return error.Unavailable;
                    changed = changed or fence.note_revision != state.entries[idx].revision;
                };
                changed = changed or fence.library_revision != state.revision or fence.access_revision != state.access_revision;
                if (fence.documents_revision) |revision| {
                    changed = changed or revision != state.revision;
                }
                continue;
            }
            const directory = self.openLibrary(fence.library_id) catch |err| switch (err) {
                error.FileNotFound => return error.Unavailable,
                else => return err,
            };
            defer directory.close(self.io);
            const record = self.readLibrary(self.allocator, directory, fence.library_id) catch |err| switch (err) {
                error.FileNotFound => return error.Unavailable,
                else => return err,
            };
            defer record.deinit();
            const library = record.value;
            if (!queryAllowed(library, access)) return error.Unavailable;
            if (target) |key| if (key.library_id.eql(library.id)) {
                const documents = self.openDocuments(directory, false) catch |err| switch (err) {
                    error.FileNotFound => return error.Unavailable,
                    else => return err,
                };
                defer documents.close(self.io);
                const note = self.readNote(self.allocator, documents, key.note_id, library) catch |err| switch (err) {
                    error.FileNotFound => return error.Unavailable,
                    else => return err,
                };
                defer note.deinit();
                if (!note.value.visible(library)) return error.Unavailable;
                changed = changed or fence.note_revision != note.value.revision;
            };
            changed = changed or fence.library_revision != library.revision or fence.access_revision != library.access_revision;
            if (fence.documents_revision) |revision| {
                changed = changed or revision != self.document_revisions.get(library.id);
            }
        }
        try checkQueryCancel(cancel);
        if (changed) return error.RevisionChanged;
    }

    fn captureLocalLibraryLocked(self: *Store, a: Allocator, scope: QueryScope, cancel: ?*const CancelToken) !?QueryLibrary {
        try checkQueryCancel(cancel);
        if (scope.folder_id != null) return null;
        var parsed = self.readLocalStateLocked(self.allocator) catch return null;
        defer parsed.deinit();
        const state = parsed.value;
        if (state.entries.len == 0) return null;
        if (scope.access == .assistant and !state.ai_readable) return null;

        var notes: std.ArrayList(model.Note) = .empty;
        var title_buf: [model.max_title * 4]u8 = undefined;
        if (scope.documents == .one) {
            const idx = state.entryIndex(scope.documents.one) orelse return null;
            const entry = state.entries[idx];
            const loaded = md_file_io.loadFile(self.io, a, entry.path) catch return null;
            if (loaded.body.len > max_note_bytes) return null;
            const title = try a.dupe(u8, local_files.titleFromPath(entry.path, &title_buf));
            try notes.append(a, .{
                .id = entry.id,
                .library_id = local_files.library_id,
                .folder_id = null,
                .title = title,
                .body_md = loaded.body,
                .read_only = loaded.read_only,
                .revision = entry.revision,
                .created_at = entry.added_at,
                .updated_at = local_files.timestampMsFromNs(loaded.stamp.mtime_ns),
            });
        } else if (scope.documents != .none) {
            for (state.entries) |entry| {
                try checkQueryCancel(cancel);
                const loaded = md_file_io.loadFile(self.io, self.allocator, entry.path) catch continue;
                defer self.allocator.free(loaded.body);
                if (loaded.body.len > max_note_bytes) continue;
                const title = try a.dupe(u8, local_files.titleFromPath(entry.path, &title_buf));
                const body = if (scope.documents == .descendants) try a.dupe(u8, loaded.body) else "";
                try notes.append(a, .{
                    .id = entry.id,
                    .library_id = local_files.library_id,
                    .folder_id = null,
                    .title = title,
                    .body_md = body,
                    .read_only = loaded.read_only,
                    .revision = entry.revision,
                    .created_at = entry.added_at,
                    .updated_at = local_files.timestampMsFromNs(loaded.stamp.mtime_ns),
                });
            }
        }
        const synth = local_files.synthesizeLibrary(state);
        const owned_notes = try notes.toOwnedSlice(a);
        return .{
            .library = synth,
            .notes = owned_notes,
            .fence = .{
                .library_id = local_files.library_id,
                .library_revision = state.revision,
                .access_revision = state.access_revision,
                .documents_revision = if (scope.documents == .none or scope.documents == .one) null else state.revision,
                .note_revision = if (scope.documents == .one) owned_notes[0].revision else null,
            },
        };
    }

    fn captureLibrary(self: *Store, a: Allocator, id: model.LibraryId, scope: QueryScope, cancel: ?*const CancelToken) !?QueryLibrary {
        try checkQueryCancel(cancel);
        const directory = self.openLibrary(id) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer directory.close(self.io);
        const record = self.readLibrary(self.allocator, directory, id) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer record.deinit();
        const library = record.value;
        if (!queryAllowed(library, scope.access) or !library.folderVisible(scope.folder_id)) return null;

        var notes: []const model.Note = &.{};
        var document_revision: ?u64 = null;
        if (scope.documents == .one) {
            notes = try self.captureDocuments(a, directory, library, scope, cancel);
            if (notes.len == 0) return null;
        } else if (scope.documents != .none) {
            const revision = try self.document_revisions.getOrPut(self.allocator, id);
            if (!revision.found_existing) revision.value_ptr.* = 1;
            document_revision = revision.value_ptr.*;
            notes = try self.captureDocuments(a, directory, library, scope, cancel);
        }

        const folders = try a.dupe(model.Folder, library.folders);
        for (folders) |*folder| folder.name = try a.dupe(u8, folder.name);
        var copy = library;
        copy.folders = folders;
        copy.name = try a.dupe(u8, copy.name);
        return .{
            .library = copy,
            .notes = notes,
            .fence = .{
                .library_id = id,
                .library_revision = library.revision,
                .access_revision = library.access_revision,
                .documents_revision = document_revision,
                .note_revision = if (scope.documents == .one) notes[0].revision else null,
            },
        };
    }

    fn captureDocuments(self: *Store, a: Allocator, directory: Dir, library: model.Library, scope: QueryScope, cancel: ?*const CancelToken) ![]const model.Note {
        const documents = self.openDocuments(directory, scope.documents != .one) catch |err| switch (err) {
            error.FileNotFound => return &.{},
            else => return err,
        };
        defer documents.close(self.io);
        var notes: std.ArrayList(model.Note) = .empty;
        if (scope.documents == .one) {
            const record = self.readNote(a, documents, scope.documents.one, library) catch |err| switch (err) {
                error.FileNotFound => return &.{},
                else => return err,
            };
            defer record.deinit();
            if (record.value.visible(library)) try notes.append(a, try copyQueryNote(a, record.value, true));
            return notes.toOwnedSlice(a);
        }
        var entries = documents.iterate();
        while (try entries.next(self.io)) |entry| {
            try checkQueryCancel(cancel);
            const id = entryNoteId(entry.name) orelse continue;
            const note = try self.cachedNote(documents, id, library);
            if (!note.visible(library) or !inQueryFolder(note, library, scope)) continue;
            try notes.append(a, try copyQueryNote(a, note, scope.documents == .descendants));
        }
        return notes.toOwnedSlice(a);
    }

    fn cachedNote(self: *Store, directory: Dir, id: model.NoteId, library: model.Library) !model.Note {
        const key: model.NoteKey = .{ .library_id = library.id, .note_id = id };
        self.cache_clock +%= 1;
        if (self.cached_notes.getPtr(key)) |cached| {
            cached.last_used = self.cache_clock;
            return cached.record.value;
        }
        const record = try self.readNote(self.allocator, directory, id, library);
        errdefer record.deinit();
        const cost = record.value.body_md.len + record.value.title.len + 1024;
        // True LRU eviction instead of dropping the entire 32 MiB cache at once.
        while (self.cached_note_bytes + cost > max_query_cache_bytes and self.cached_notes.count() > 0) {
            var oldest_key: ?model.NoteKey = null;
            var oldest_tick: u64 = std.math.maxInt(u64);
            var it = self.cached_notes.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.last_used < oldest_tick) {
                    oldest_tick = entry.value_ptr.last_used;
                    oldest_key = entry.key_ptr.*;
                }
            }
            const evict_key = oldest_key orelse break;
            if (self.cached_notes.fetchRemove(evict_key)) |removed| {
                self.cached_note_bytes -|= removed.value.cost;
                removed.value.record.deinit();
            } else break;
        }
        try self.cached_notes.put(self.allocator, key, .{ .record = record, .cost = cost, .last_used = self.cache_clock });
        self.cached_note_bytes += cost;
        return record.value;
    }

    /// Drops cached note records and advances tracked library document revisions
    /// after an out-of-band backup restore commits while holding `self.mutex`.
    pub fn invalidateAfterRestoreLocked(self: *Store) void {
        self.clearCachedNotes();
        var iter = self.document_revisions.valueIterator();
        while (iter.next()) |rev| {
            rev.* = rev.* +% 1;
            if (rev.* == 0) rev.* = 1;
        }
    }

    fn clearCachedNotes(self: *Store) void {
        var entries = self.cached_notes.valueIterator();
        while (entries.next()) |entry| entry.record.deinit();
        self.cached_notes.clearRetainingCapacity();
        self.cached_note_bytes = 0;
    }

    fn nextDocumentRevision(self: *Store, id: model.LibraryId) !?u64 {
        return if (self.document_revisions.get(id)) |current| try identity.advance(current) else null;
    }

    fn documentCommitted(self: *Store, key: model.NoteKey, revision: ?u64) void {
        if (revision) |value| self.document_revisions.getPtr(key.library_id).?.* = value;
        if (self.cached_notes.fetchRemove(key)) |removed| {
            self.cached_note_bytes -= removed.value.cost;
            removed.value.record.deinit();
        }
    }

    fn now(self: *const Store) i64 {
        return std.Io.Clock.real.now(self.io).toMilliseconds();
    }

    pub fn openLibrary(self: *Store, id: model.LibraryId) !Dir {
        if (!id.valid()) return error.InvalidLibrary;
        const component = idComponent(id);
        return self.libraries.openDir(self.io, &component, .{ .follow_symlinks = false });
    }

    fn openDocuments(self: *Store, library: Dir, iterate: bool) !Dir {
        return library.openDir(self.io, documents_dir, .{ .follow_symlinks = false, .iterate = iterate });
    }

    fn readLibrary(self: *Store, a: Allocator, directory: Dir, id: model.LibraryId) !std.json.Parsed(model.Library) {
        const record = try self.readRecord(model.Library, a, directory, library_file, max_library_bytes);
        errdefer record.deinit();
        if (!record.value.id.eql(id)) return error.InvalidLibrary;
        try record.value.validate();
        return record;
    }

    fn readNote(self: *Store, a: Allocator, directory: Dir, id: model.NoteId, library: model.Library) !std.json.Parsed(model.Note) {
        if (!id.valid()) return error.InvalidNote;
        const filename = noteFilename(id);
        const record = try self.readRecord(model.Note, a, directory, &filename, max_note_bytes);
        errdefer record.deinit();
        if (!record.value.id.eql(id)) return error.InvalidNote;
        try record.value.validate(library);
        return record;
    }

    fn openRecord(self: *Store, directory: Dir, filename: []const u8, limit: usize) !std.Io.File {
        const info = try directory.statFile(self.io, filename, .{ .follow_symlinks = false });
        if (info.kind != .file or info.nlink != 1) return error.InvalidRecordFile;
        if (info.size > limit) return error.RecordTooLarge;
        const file = try directory.openFile(self.io, filename, .{ .allow_directory = false, .follow_symlinks = false });
        errdefer file.close(self.io);
        const opened = try file.stat(self.io);
        if (opened.kind != .file or opened.nlink != 1 or opened.inode != info.inode) return error.InvalidRecordFile;
        if (opened.size > limit) return error.RecordTooLarge;
        return file;
    }

    fn readRecord(self: *Store, comptime T: type, a: Allocator, directory: Dir, filename: []const u8, limit: usize) !std.json.Parsed(T) {
        const file = try self.openRecord(directory, filename, limit);
        defer file.close(self.io);
        var buffer: [4096]u8 = undefined;
        var reader = file.reader(self.io, &buffer);
        const bytes = reader.interface.allocRemaining(a, .limited(limit + 1)) catch |err| switch (err) {
            error.StreamTooLong => return error.RecordTooLarge,
            error.ReadFailed => return reader.err orelse err,
            else => return err,
        };
        defer a.free(bytes);
        if (bytes.len > limit) return error.RecordTooLarge;
        return std.json.parseFromSlice(T, a, bytes, .{ .allocate = .alloc_always });
    }

    fn writeRecord(self: *Store, directory: Dir, filename: []const u8, value: anytype, limit: usize, replace: bool) !void {
        const encoded = try std.json.Stringify.valueAlloc(self.allocator, value, .{});
        defer self.allocator.free(encoded);
        if (encoded.len > limit) return error.RecordTooLarge;
        var atomic = try directory.createFileAtomic(self.io, filename, .{ .replace = replace, .permissions = private_file });
        defer atomic.deinit(self.io);
        var buffer: [4096]u8 = undefined;
        var writer = atomic.file.writer(self.io, &buffer);
        try writer.interface.writeAll(encoded);
        try writer.interface.flush();
        try atomic.file.sync(self.io);
        if (replace) {
            try atomic.replace(self.io);
        } else {
            try atomic.link(self.io);
        }
    }

    fn commitLibrary(self: *Store, directory: Dir, library: *model.Library) !u64 {
        library.revision = try identity.advance(library.revision);
        try library.validate();
        try self.writeRecord(directory, library_file, library.*, max_library_bytes, true);
        return library.revision;
    }

    fn requireUniqueLibraryName(self: *Store, name: []const u8, exclude: ?model.LibraryId) !void {
        var entries = self.libraries.iterate();
        while (try entries.next(self.io)) |entry| {
            const id = entryLibraryId(entry.name) orelse continue;
            if (exclude != null and id.eql(exclude.?)) continue;
            const directory = try self.openLibrary(id);
            defer directory.close(self.io);
            const record = self.readLibrary(self.allocator, directory, id) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            defer record.deinit();
            if (record.value.deleted_at == null and std.mem.eql(u8, record.value.name, name)) return error.NameConflict;
        }
    }

    fn requireNoProtectedNotes(self: *Store, directory: Dir, library: model.Library, subtree: ?model.FolderId) !void {
        const documents = self.openDocuments(directory, true) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer documents.close(self.io);
        var entries = documents.iterate();
        while (try entries.next(self.io)) |entry| {
            const id = entryNoteId(entry.name) orelse continue;
            const note = try self.readNote(self.allocator, documents, id, library);
            defer note.deinit();
            if (!note.value.read_only) continue;
            const target = subtree orelse return error.ProtectedDocument;
            const folder = note.value.folder_id orelse continue;
            if (library.containsFolder(target, folder)) return error.ProtectedDocument;
        }
    }
};

fn checkQueryCancel(cancel: ?*const CancelToken) !void {
    if (cancel) |token| if (token.isCancelled()) return error.Cancelled;
}

fn queryAllowed(library: model.Library, access: QueryAccess) bool {
    return library.deleted_at == null and (access == .user or library.ai_readable);
}

fn requireAssistantWrite(library: model.Library) !void {
    if (library.deleted_at != null or !library.ai_readable or !library.ai_writable) return error.Unavailable;
}

fn inQueryFolder(note: model.Note, library: model.Library, scope: QueryScope) bool {
    if (scope.documents == .children) return std.meta.eql(note.folder_id, scope.folder_id);
    const root = scope.folder_id orelse return true;
    const id = note.folder_id orelse return false;
    return library.containsFolder(root, id);
}

fn copyQueryNote(a: Allocator, source: model.Note, include_body: bool) !model.Note {
    var note = source;
    note.title = try a.dupe(u8, source.title);
    note.body_md = if (include_body) try a.dupe(u8, source.body_md) else "";
    return note;
}

fn ensureDir(io: std.Io, parent: Dir, name: []const u8, iterate: bool) !Dir {
    parent.createDir(io, name, private_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    return parent.openDir(io, name, .{ .follow_symlinks = false, .iterate = iterate });
}

fn checkRevision(actual: u64, expected: u64) !void {
    if (actual != expected) return error.RevisionChanged;
}

fn requireVisibleFolder(library: model.Library, folder_id: ?model.FolderId) !void {
    if (!library.folderVisible(folder_id)) return error.Unavailable;
}

fn idComponent(id: anytype) [32]u8 {
    return std.fmt.bytesToHex(id.bytes, .lower);
}

fn noteFilename(id: model.NoteId) [37]u8 {
    return idComponent(id) ++ ".json".*;
}

fn entryLibraryId(name: []const u8) ?model.LibraryId {
    const id = model.LibraryId.parse(name) catch return null;
    if (!std.mem.eql(u8, &idComponent(id), name)) return null;
    return id;
}

fn entryNoteId(name: []const u8) ?model.NoteId {
    if (!std.mem.endsWith(u8, name, ".json")) return null;
    const id = model.NoteId.parse(name[0 .. name.len - ".json".len]) catch return null;
    if (!std.mem.eql(u8, &noteFilename(id), name)) return null;
    return id;
}

fn entryVersionId(name: []const u8) bool {
    if (name.len != 37 or !std.mem.endsWith(u8, name, ".json")) return false;
    return model.validVersionId(name[0..32]);
}
