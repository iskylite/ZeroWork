//! Full notes backup & restore engine for cross-machine migration (`.zwnotes`).
//! Excludes the virtual `local-files.json` library (external paths) and enforces
//! draft flush checks, private-destination rejection, SHA-256 verification, and
//! atomic mutex-serialized commit.
const std = @import("std");
const model = @import("model.zig");
const Store = @import("store.zig").Store;
const Documents = @import("document_sessions.zig").Sessions;
const ScratchpadStore = @import("scratchpad_store.zig").ScratchpadStore;
const export_image = @import("export_image.zig");
const archive = @import("backup_archive.zig");
const identity = @import("../../host/identity.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const File = std.Io.File;

pub const schema_version: u32 = 1;
pub const app_version = "0.9.7";
const meta_filename = "backup-meta.json";
const private_dir: Dir.Permissions = @fromBackingInt(0o700);
const private_file: File.Permissions = @fromBackingInt(0o600);

pub const ConflictStrategy = enum {
    smart_merge,
    as_new_libraries,
    overwrite_matching_ids,
};

pub const ExportOptions = struct {
    /// Empty slice means all active libraries (plus deleted libraries when `include_deleted`).
    selected_libraries: []const model.LibraryId = &.{},
    include_versions: bool = true,
    include_scratchpad: bool = true,
    include_deleted: bool = false,
};

pub const LibrarySummary = struct {
    id: model.LibraryId,
    name: []u8,
    note_count: usize = 0,
    byte_size: u64 = 0,
    deleted: bool = false,

    pub fn deinit(self: LibrarySummary, allocator: Allocator) void {
        allocator.free(self.name);
    }
};

pub const Stats = struct {
    libraries: usize = 0,
    notes: usize = 0,
    images: usize = 0,
    versions: usize = 0,
    deleted_notes: usize = 0,
    scratchpad_slots: usize = 0,
    total_bytes: u64 = 0,
    versions_bytes: u64 = 0,
    deleted_bytes: u64 = 0,
    scratchpad_bytes: u64 = 0,
    last_backup_at: i64 = 0,
    library_summaries: []LibrarySummary = &.{},

    pub fn deinit(self: *Stats, allocator: Allocator) void {
        for (self.library_summaries) |lib| lib.deinit(allocator);
        if (self.library_summaries.len > 0) allocator.free(self.library_summaries);
        self.library_summaries = &.{};
    }
};

pub const Progress = struct {
    context: *anyopaque,
    report: *const fn (*anyopaque, []const u8, usize, usize, u8) void,

    pub fn emit(self: Progress, phase: []const u8, done: usize, total: usize, percent: u8) void {
        self.report(self.context, phase, done, total, percent);
    }
};

pub const ManifestCounts = struct {
    libraries: usize = 0,
    notes: usize = 0,
    images: usize = 0,
    versions: usize = 0,
    scratchpad_slots: usize = 0,
};

pub const ManifestOptions = struct {
    include_versions: bool = true,
    include_scratchpad: bool = true,
    include_deleted: bool = false,
};

pub const ExportResult = struct {
    libraries: usize = 0,
    notes: usize = 0,
    images: usize = 0,
    versions: usize = 0,
    scratchpad_slots: usize = 0,
    bytes_written: u64 = 0,
    exported_at_ms: i64 = 0,
};

pub const ImportPreview = struct {
    allocator: Allocator,
    archive_path: []u8,
    archive_name: []u8,
    staging_name: []u8,
    exported_at_ms: i64,
    archive_bytes: u64,
    app_version: []u8,
    counts: ManifestCounts,
    options: ManifestOptions,
    conflicting_libraries: usize,
    conflicting_notes: usize,
    has_scratchpad: bool,
    extracted_paths: [][]u8,

    pub fn deinit(self: *ImportPreview, store: ?*Store) void {
        if (store) |s| {
            s.notes_dir.deleteTree(s.io, self.staging_name) catch {};
        }
        for (self.extracted_paths) |p| self.allocator.free(p);
        self.allocator.free(self.extracted_paths);
        self.allocator.free(self.app_version);
        self.allocator.free(self.staging_name);
        self.allocator.free(self.archive_name);
        self.allocator.free(self.archive_path);
        self.* = undefined;
    }
};

pub const ImportResult = struct {
    added_libraries: usize = 0,
    added_notes: usize = 0,
    copied_notes: usize = 0,
    overwritten_notes: usize = 0,
    skipped_notes: usize = 0,
    added_images: usize = 0,
    added_versions: usize = 0,
    scratchpad_imported: usize = 0,
};

const BackupMeta = struct {
    last_backup_at: i64 = 0,
};

const PersistedScratchpadSlot = struct {
    body_md: []const u8 = "",
    updated_at: i64 = 0,
};

const PersistedScratchpad = struct {
    schema_version: u32 = 1,
    active_slot: u8 = 0,
    window_mode: u8 = 1,
    slots: []const PersistedScratchpadSlot = &.{},
};

const FileDigest = struct {
    path: []u8,
    size: u64,
    sha256: [64]u8,
};

fn checkCancelled(cancel: ?*const std.atomic.Value(bool)) !void {
    if (cancel) |flag| if (flag.load(.acquire)) return error.BackupCancelled;
}

fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn nowMs(io: std.Io) i64 {
    return std.Io.Clock.real.now(io).toMilliseconds();
}

pub fn defaultBackupFilename(io: std.Io, out: *[64]u8) ![]const u8 {
    const epoch_s: u64 = @intCast(@max(@as(i64, 0), @divFloor(nowMs(io), 1000)));
    const es = std.time.epoch.EpochSeconds{ .secs = epoch_s };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(out, "ZeroWork-Notes-Backup-{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}.zwnotes", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
    });
}

fn formatDateOnly(ms: i64, out: *[10]u8) ![]const u8 {
    const epoch_s: u64 = @intCast(@max(@as(i64, 0), @divFloor(ms, 1000)));
    const es = std.time.epoch.EpochSeconds{ .secs = epoch_s };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    return std.fmt.bufPrint(out, "{d:0>4}-{d:0>2}-{d:0>2}", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
    });
}

pub fn readLastBackupAt(store: *Store) i64 {
    const file = store.notes_dir.openFile(store.io, meta_filename, .{ .follow_symlinks = false }) catch return 0;
    defer file.close(store.io);
    var buf: [512]u8 = undefined;
    var reader = file.reader(store.io, &buf);
    const bytes = reader.interface.allocRemaining(store.allocator, .limited(4096)) catch return 0;
    defer store.allocator.free(bytes);
    const parsed = std.json.parseFromSlice(BackupMeta, store.allocator, bytes, .{ .ignore_unknown_fields = true }) catch return 0;
    defer parsed.deinit();
    return parsed.value.last_backup_at;
}

fn writeLastBackupAt(store: *Store, ts_ms: i64) !void {
    const encoded = try std.json.Stringify.valueAlloc(store.allocator, BackupMeta{ .last_backup_at = ts_ms }, .{});
    defer store.allocator.free(encoded);
    var atomic = try store.notes_dir.createFileAtomic(store.io, meta_filename, .{ .replace = true, .permissions = private_file });
    defer atomic.deinit(store.io);
    var buf: [512]u8 = undefined;
    var writer = atomic.file.writer(store.io, &buf);
    try writer.interface.writeAll(encoded);
    try writer.interface.flush();
    try atomic.file.sync(store.io);
    try atomic.replace(store.io);
}

fn readRegularFileBounded(allocator: Allocator, io: std.Io, dir: Dir, rel_path: []const u8, limit: usize) ![]u8 {
    const info = try dir.statFile(io, rel_path, .{ .follow_symlinks = false });
    if (info.kind != .file or info.nlink != 1) return error.InvalidRecordFile;
    if (info.size > limit) return error.BackupEntryTooLarge;
    const file = try dir.openFile(io, rel_path, .{ .allow_directory = false, .follow_symlinks = false });
    defer file.close(io);
    var buf: [8192]u8 = undefined;
    var reader = file.reader(io, &buf);
    return reader.interface.allocRemaining(allocator, .limited(limit + 1)) catch |err| switch (err) {
        error.StreamTooLong => error.BackupEntryTooLarge,
        error.ReadFailed => reader.err orelse err,
        else => err,
    };
}

fn writeFileAtomicBytes(io: std.Io, dir: Dir, name: []const u8, bytes: []const u8, replace: bool) !void {
    var atomic = try dir.createFileAtomic(io, name, .{ .replace = replace, .permissions = private_file });
    defer atomic.deinit(io);
    var buf: [8192]u8 = undefined;
    var writer = atomic.file.writer(io, &buf);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
    try atomic.file.sync(io);
    if (replace) {
        try atomic.replace(io);
    } else {
        try atomic.link(io);
    }
}

fn ensureDir(io: std.Io, parent: Dir, name: []const u8, iterate: bool) !Dir {
    parent.createDir(io, name, private_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    return parent.openDir(io, name, .{ .follow_symlinks = false, .iterate = iterate });
}

fn within(path: []const u8, root: []const u8) bool {
    return std.mem.eql(u8, path, root) or (path.len > root.len and path[root.len] == '/' and std.mem.startsWith(u8, path, root));
}

pub fn outsidePrivate(store: *Store, selected: Dir) !void {
    const io = store.io;
    const private = try store.libraries.openDir(io, "../..", .{ .follow_symlinks = false });
    defer private.close(io);
    const private_id = (try private.stat(io)).inode;
    var private_buf: [4096]u8 = undefined;
    const protected = private_buf[0..try private.realPath(io, &private_buf)];
    var selected_buf: [4096]u8 = undefined;
    const resolved = selected_buf[0..try selected.realPath(io, &selected_buf)];
    if (within(resolved, protected)) return error.ExportPrivateDestination;

    var ancestor = try selected.openDir(io, ".", .{ .follow_symlinks = false });
    defer ancestor.close(io);
    for (0..128) |_| {
        if ((try ancestor.stat(io)).inode == private_id) return error.ExportPrivateDestination;
        var buffer: [4096]u8 = undefined;
        const name = buffer[0..try ancestor.realPath(io, &buffer)];
        if (std.mem.eql(u8, name, "/")) return;
        const upper = try ancestor.openDir(io, "..", .{ .follow_symlinks = false });
        ancestor.close(io);
        ancestor = upper;
    }
    return error.ExportPrivateDestination;
}

/// Refuses export when any open DocumentSession has unsaved edits, in-flight
/// saves, pending imports, or active preedit text.
pub fn checkUnsavedDrafts(docs_opt: ?*Documents) !void {
    const docs = docs_opt orelse return;
    if (!docs.allSaved()) return error.UnsavedDraftsPending;
}

fn isLowerHex(s: []const u8) bool {
    for (s) |c| if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    return true;
}

fn parseLibIdDir(name: []const u8) ?model.LibraryId {
    if (name.len != 32 or !isLowerHex(name)) return null;
    const id = model.LibraryId.parse(name) catch return null;
    if (!id.valid()) return null;
    return id;
}

fn parseNoteIdJson(name: []const u8) ?model.NoteId {
    if (name.len != 37 or !std.mem.endsWith(u8, name, ".json") or !isLowerHex(name[0..32])) return null;
    const id = model.NoteId.parse(name[0..32]) catch return null;
    if (!id.valid()) return null;
    return id;
}

pub fn collectStats(allocator: Allocator, store: *Store, scratchpad_opt: ?*ScratchpadStore) !Stats {
    try store.mutex.lock(store.io);
    defer store.mutex.unlock(store.io);

    var stats: Stats = .{ .last_backup_at = readLastBackupAt(store) };
    var libs: std.ArrayList(LibrarySummary) = .empty;
    errdefer {
        for (libs.items) |l| l.deinit(allocator);
        libs.deinit(allocator);
    }

    var lib_iter = store.libraries.iterate();
    while (try lib_iter.next(store.io)) |entry| {
        const lib_id = parseLibIdDir(entry.name) orelse continue;
        var lib_dir = store.libraries.openDir(store.io, entry.name, .{ .follow_symlinks = false }) catch continue;
        defer lib_dir.close(store.io);
        const lib_bytes = readRegularFileBounded(allocator, store.io, lib_dir, "library.json", archive.max_library_bytes) catch continue;
        defer allocator.free(lib_bytes);
        const lib_parsed = std.json.parseFromSlice(model.Library, allocator, lib_bytes, .{ .allocate = .alloc_always }) catch continue;
        defer lib_parsed.deinit();
        if (!lib_parsed.value.id.eql(lib_id)) continue;

        var summary: LibrarySummary = .{
            .id = lib_id,
            .name = try allocator.dupe(u8, lib_parsed.value.name),
            .deleted = lib_parsed.value.deleted_at != null,
        };
        errdefer summary.deinit(allocator);
        if (!summary.deleted) stats.libraries += 1;

        var lib_size: u64 = lib_bytes.len;
        if (lib_dir.openDir(store.io, "documents", .{ .follow_symlinks = false, .iterate = true })) |docs_dir_val| {
            var docs_dir = docs_dir_val;
            defer docs_dir.close(store.io);
            var doc_iter = docs_dir.iterate();
            while (try doc_iter.next(store.io)) |doc_entry| {
                const note_id = parseNoteIdJson(doc_entry.name) orelse continue;
                const doc_stat = docs_dir.statFile(store.io, doc_entry.name, .{ .follow_symlinks = false }) catch continue;
                if (doc_stat.kind != .file) continue;
                const doc_bytes = readRegularFileBounded(allocator, store.io, docs_dir, doc_entry.name, archive.max_note_bytes) catch continue;
                defer allocator.free(doc_bytes);
                const doc_parsed = std.json.parseFromSlice(model.Note, allocator, doc_bytes, .{ .allocate = .alloc_always }) catch continue;
                defer doc_parsed.deinit();
                if (!doc_parsed.value.id.eql(note_id)) continue;
                const is_deleted = summary.deleted or doc_parsed.value.deleted_at != null or !lib_parsed.value.folderVisible(doc_parsed.value.folder_id);
                if (is_deleted) {
                    stats.deleted_notes += 1;
                    stats.deleted_bytes += doc_stat.size;
                } else {
                    stats.notes += 1;
                    summary.note_count += 1;
                    lib_size += doc_stat.size;
                    stats.total_bytes += doc_stat.size;
                }
            }
        } else |_| {}

        if (lib_dir.openDir(store.io, "assets", .{ .follow_symlinks = false, .iterate = true })) |assets_dir_val| {
            var assets_dir = assets_dir_val;
            defer assets_dir.close(store.io);
            var asset_iter = assets_dir.iterate();
            while (try asset_iter.next(store.io)) |asset_entry| {
                if (asset_entry.name.len != 68 or !std.mem.endsWith(u8, asset_entry.name, ".png")) continue;
                const st = assets_dir.statFile(store.io, asset_entry.name, .{ .follow_symlinks = false }) catch continue;
                if (st.kind != .file) continue;
                stats.images += 1;
                lib_size += st.size;
                if (!summary.deleted) stats.total_bytes += st.size;
            }
        } else |_| {}

        if (lib_dir.openDir(store.io, "versions", .{ .follow_symlinks = false, .iterate = true })) |vers_root_val| {
            var vers_root = vers_root_val;
            defer vers_root.close(store.io);
            var note_ver_iter = vers_root.iterate();
            while (try note_ver_iter.next(store.io)) |nv_entry| {
                if (nv_entry.name.len != 32 or !isLowerHex(nv_entry.name)) continue;
                var nv_dir = vers_root.openDir(store.io, nv_entry.name, .{ .follow_symlinks = false, .iterate = true }) catch continue;
                defer nv_dir.close(store.io);
                var v_iter = nv_dir.iterate();
                while (try v_iter.next(store.io)) |v_entry| {
                    if (v_entry.name.len != 37 or !std.mem.endsWith(u8, v_entry.name, ".json")) continue;
                    const st = nv_dir.statFile(store.io, v_entry.name, .{ .follow_symlinks = false }) catch continue;
                    if (st.kind != .file) continue;
                    stats.versions += 1;
                    stats.versions_bytes += st.size;
                }
            }
        } else |_| {}

        summary.byte_size = lib_size;
        try libs.append(allocator, summary);
    }

    if (scratchpad_opt) |sp| {
        for (0..@import("scratchpad_store.zig").slot_count) |i| {
            const slot_body = sp.body(@intCast(i));
            if (std.mem.trim(u8, slot_body, " \t\r\n").len != 0) {
                stats.scratchpad_slots += 1;
                stats.scratchpad_bytes += slot_body.len;
            }
        }
    }

    stats.library_summaries = try libs.toOwnedSlice(allocator);
    return stats;
}

fn isLibrarySelected(selected: []const model.LibraryId, id: model.LibraryId) bool {
    if (selected.len == 0) return true;
    for (selected) |s| if (s.eql(id)) return true;
    return false;
}

fn encodeManifestJson(
    allocator: Allocator,
    exported_at_ms: i64,
    options: ManifestOptions,
    counts: ManifestCounts,
    digests: []const FileDigest,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("schema_version");
    try jw.write(schema_version);
    try jw.objectField("app_version");
    try jw.write(app_version);
    try jw.objectField("exported_at_ms");
    try jw.write(exported_at_ms);
    try jw.objectField("options");
    try jw.write(options);
    try jw.objectField("counts");
    try jw.write(counts);
    try jw.objectField("files");
    try jw.beginObject();
    for (digests) |d| {
        try jw.objectField(d.path);
        try jw.beginObject();
        try jw.objectField("size");
        try jw.write(d.size);
        try jw.objectField("sha256");
        try jw.write(&d.sha256);
        try jw.endObject();
    }
    try jw.endObject();
    try jw.endObject();
    return out.toOwnedSlice();
}

fn readScratchpadBytes(allocator: Allocator, store: *Store, scratchpad_opt: ?*ScratchpadStore) !?struct { bytes: []u8, active_slots: usize } {
    if (scratchpad_opt) |sp| {
        var slots: [@import("scratchpad_store.zig").slot_count]PersistedScratchpadSlot = undefined;
        var active: usize = 0;
        for (0..slots.len) |i| {
            const b = sp.body(@intCast(i));
            if (std.mem.trim(u8, b, " \t\r\n").len != 0) active += 1;
            slots[i] = .{ .body_md = b, .updated_at = sp.updatedAt(@intCast(i)) };
        }
        const payload = PersistedScratchpad{
            .schema_version = 1,
            .active_slot = sp.active_slot,
            .window_mode = @intFromEnum(sp.window_mode),
            .slots = &slots,
        };
        return .{ .bytes = try std.json.Stringify.valueAlloc(allocator, payload, .{}), .active_slots = active };
    }
    // Fallback: try reading `<app_data>/scratchpad/state.json` directly if present.
    const app_dir = store.notes_dir.openDir(store.io, "..", .{ .follow_symlinks = false }) catch return null;
    defer app_dir.close(store.io);
    const sp_dir = app_dir.openDir(store.io, "scratchpad", .{ .follow_symlinks = false }) catch return null;
    defer sp_dir.close(store.io);
    const bytes = readRegularFileBounded(allocator, store.io, sp_dir, "state.json", archive.max_scratchpad_bytes) catch return null;
    const parsed = std.json.parseFromSlice(PersistedScratchpad, allocator, bytes, .{ .ignore_unknown_fields = true }) catch {
        allocator.free(bytes);
        return null;
    };
    defer parsed.deinit();
    var active: usize = 0;
    for (parsed.value.slots) |s| {
        if (std.mem.trim(u8, s.body_md, " \t\r\n").len != 0) active += 1;
    }
    return .{ .bytes = bytes, .active_slots = active };
}

pub fn exportArchive(
    allocator: Allocator,
    store: *Store,
    scratchpad_opt: ?*ScratchpadStore,
    dest_path: []const u8,
    options: ExportOptions,
    progress_opt: ?Progress,
    cancel: ?*const std.atomic.Value(bool),
) !ExportResult {
    try checkCancelled(cancel);
    if (!std.fs.path.isAbsolute(dest_path) or !std.unicode.utf8ValidateSlice(dest_path) or std.mem.findScalar(u8, dest_path, 0) != null) {
        return error.InvalidBackupPath;
    }
    const parent_path = std.fs.path.dirname(dest_path) orelse return error.InvalidBackupPath;
    const leaf = std.fs.path.basename(dest_path);
    try archive.validateBackupExtension(leaf);

    var parent_dir = try Dir.openDirAbsolute(store.io, parent_path, .{ .follow_symlinks = false });
    defer parent_dir.close(store.io);
    try outsidePrivate(store, parent_dir);

    var writer = try archive.Writer.init(allocator, store.io, parent_dir, leaf, true);
    defer writer.deinit();

    var digests: std.ArrayList(FileDigest) = .empty;
    defer {
        for (digests.items) |d| allocator.free(d.path);
        digests.deinit(allocator);
    }

    var counts: ManifestCounts = .{};
    const exported_at_ms = nowMs(store.io);

    if (progress_opt) |p| p.emit("正在收集知识库与笔记…", 0, 1, 5);

    try store.mutex.lock(store.io);
    defer store.mutex.unlock(store.io);

    var lib_iter = store.libraries.iterate();
    while (try lib_iter.next(store.io)) |entry| {
        try checkCancelled(cancel);
        const lib_id = parseLibIdDir(entry.name) orelse continue;
        if (!isLibrarySelected(options.selected_libraries, lib_id)) continue;

        var lib_dir = store.libraries.openDir(store.io, entry.name, .{ .follow_symlinks = false }) catch continue;
        defer lib_dir.close(store.io);
        const lib_bytes = readRegularFileBounded(allocator, store.io, lib_dir, "library.json", archive.max_library_bytes) catch continue;
        defer allocator.free(lib_bytes);
        const lib_parsed = std.json.parseFromSlice(model.Library, allocator, lib_bytes, .{ .allocate = .alloc_always }) catch continue;
        defer lib_parsed.deinit();
        if (!lib_parsed.value.id.eql(lib_id)) continue;
        if (lib_parsed.value.deleted_at != null and !options.include_deleted) continue;

        const lib_rel = try std.fmt.allocPrint(allocator, "libraries/{s}/library.json", .{entry.name});
        errdefer allocator.free(lib_rel);
        try writer.addBytes(lib_rel, lib_bytes, cancel);
        try digests.append(allocator, .{ .path = lib_rel, .size = lib_bytes.len, .sha256 = sha256Hex(lib_bytes) });
        counts.libraries += 1;

        if (progress_opt) |p| p.emit("正在打包笔记正文…", counts.libraries, @max(counts.libraries, 1), 25);

        if (lib_dir.openDir(store.io, "documents", .{ .follow_symlinks = false, .iterate = true })) |docs_dir_val| {
            var docs_dir = docs_dir_val;
            defer docs_dir.close(store.io);
            var doc_iter = docs_dir.iterate();
            while (try doc_iter.next(store.io)) |doc_entry| {
                try checkCancelled(cancel);
                const note_id = parseNoteIdJson(doc_entry.name) orelse continue;
                const doc_bytes = readRegularFileBounded(allocator, store.io, docs_dir, doc_entry.name, archive.max_note_bytes) catch continue;
                defer allocator.free(doc_bytes);
                const doc_parsed = std.json.parseFromSlice(model.Note, allocator, doc_bytes, .{ .allocate = .alloc_always }) catch continue;
                defer doc_parsed.deinit();
                if (!doc_parsed.value.id.eql(note_id)) continue;
                const is_deleted = lib_parsed.value.deleted_at != null or doc_parsed.value.deleted_at != null or !lib_parsed.value.folderVisible(doc_parsed.value.folder_id);
                if (is_deleted and !options.include_deleted) continue;

                const doc_rel = try std.fmt.allocPrint(allocator, "libraries/{s}/documents/{s}", .{ entry.name, doc_entry.name });
                errdefer allocator.free(doc_rel);
                try writer.addBytes(doc_rel, doc_bytes, cancel);
                try digests.append(allocator, .{ .path = doc_rel, .size = doc_bytes.len, .sha256 = sha256Hex(doc_bytes) });
                counts.notes += 1;
            }
        } else |_| {}

        if (progress_opt) |p| p.emit("正在打包图片资源…", counts.images, @max(counts.images, 1), 55);

        if (lib_dir.openDir(store.io, "assets", .{ .follow_symlinks = false, .iterate = true })) |assets_dir_val| {
            var assets_dir = assets_dir_val;
            defer assets_dir.close(store.io);
            var asset_iter = assets_dir.iterate();
            while (try asset_iter.next(store.io)) |asset_entry| {
                try checkCancelled(cancel);
                if (asset_entry.name.len != 68 or !std.mem.endsWith(u8, asset_entry.name, ".png") or !isLowerHex(asset_entry.name[0..64])) continue;
                const asset_bytes = readRegularFileBounded(allocator, store.io, assets_dir, asset_entry.name, archive.max_asset_bytes) catch continue;
                defer allocator.free(asset_bytes);
                const asset_rel = try std.fmt.allocPrint(allocator, "libraries/{s}/assets/{s}", .{ entry.name, asset_entry.name });
                errdefer allocator.free(asset_rel);
                try writer.addBytes(asset_rel, asset_bytes, cancel);
                try digests.append(allocator, .{ .path = asset_rel, .size = asset_bytes.len, .sha256 = sha256Hex(asset_bytes) });
                counts.images += 1;
            }
        } else |_| {}

        if (options.include_versions) {
            if (progress_opt) |p| p.emit("正在打包历史版本…", counts.versions, @max(counts.versions, 1), 75);
            if (lib_dir.openDir(store.io, "versions", .{ .follow_symlinks = false, .iterate = true })) |vers_root_val| {
                var vers_root = vers_root_val;
                defer vers_root.close(store.io);
                var nv_iter = vers_root.iterate();
                while (try nv_iter.next(store.io)) |nv_entry| {
                    try checkCancelled(cancel);
                    if (nv_entry.name.len != 32 or !isLowerHex(nv_entry.name)) continue;
                    var nv_dir = vers_root.openDir(store.io, nv_entry.name, .{ .follow_symlinks = false, .iterate = true }) catch continue;
                    defer nv_dir.close(store.io);
                    var v_iter = nv_dir.iterate();
                    while (try v_iter.next(store.io)) |v_entry| {
                        try checkCancelled(cancel);
                        if (v_entry.name.len != 37 or !std.mem.endsWith(u8, v_entry.name, ".json") or !isLowerHex(v_entry.name[0..32])) continue;
                        const ver_bytes = readRegularFileBounded(allocator, store.io, nv_dir, v_entry.name, archive.max_version_bytes) catch continue;
                        defer allocator.free(ver_bytes);
                        const ver_rel = try std.fmt.allocPrint(allocator, "libraries/{s}/versions/{s}/{s}", .{ entry.name, nv_entry.name, v_entry.name });
                        errdefer allocator.free(ver_rel);
                        try writer.addBytes(ver_rel, ver_bytes, cancel);
                        try digests.append(allocator, .{ .path = ver_rel, .size = ver_bytes.len, .sha256 = sha256Hex(ver_bytes) });
                        counts.versions += 1;
                    }
                }
            } else |_| {}
        }
    }

    if (options.include_scratchpad) {
        if (try readScratchpadBytes(allocator, store, scratchpad_opt)) |sp_data| {
            defer allocator.free(sp_data.bytes);
            const sp_rel = try allocator.dupe(u8, "scratchpad/state.json");
            errdefer allocator.free(sp_rel);
            try writer.addBytes(sp_rel, sp_data.bytes, cancel);
            try digests.append(allocator, .{ .path = sp_rel, .size = sp_data.bytes.len, .sha256 = sha256Hex(sp_data.bytes) });
            counts.scratchpad_slots = sp_data.active_slots;
        }
    }

    if (progress_opt) |p| p.emit("正在写入校验清单…", 1, 1, 90);
    const manifest_bytes = try encodeManifestJson(allocator, exported_at_ms, .{
        .include_versions = options.include_versions,
        .include_scratchpad = options.include_scratchpad,
        .include_deleted = options.include_deleted,
    }, counts, digests.items);
    defer allocator.free(manifest_bytes);
    try writer.addBytes("manifest.json", manifest_bytes, cancel);

    try outsidePrivate(store, parent_dir);
    try writer.commit(cancel);
    writeLastBackupAt(store, exported_at_ms) catch {};

    if (progress_opt) |p| p.emit("导出完成", 1, 1, 100);
    return .{
        .libraries = counts.libraries,
        .notes = counts.notes,
        .images = counts.images,
        .versions = counts.versions,
        .scratchpad_slots = counts.scratchpad_slots,
        .bytes_written = writer.total_bytes,
        .exported_at_ms = exported_at_ms,
    };
}

fn verifyAssetBytes(rel_path: []const u8, bytes: []const u8) !void {
    const basename = std.fs.path.basename(rel_path);
    if (basename.len != 68 or !std.mem.endsWith(u8, basename, ".png")) return error.InvalidAssetDigest;
    if (!std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) return error.InvalidAssetDigest;
    const digest = sha256Hex(bytes);
    if (!std.mem.eql(u8, &digest, basename[0..64])) return error.InvalidAssetDigest;
}

pub fn inspectArchive(
    allocator: Allocator,
    store: *Store,
    _: ?*ScratchpadStore,
    archive_path: []const u8,
    progress_opt: ?Progress,
    cancel: ?*const std.atomic.Value(bool),
) !ImportPreview {
    try checkCancelled(cancel);
    if (!std.fs.path.isAbsolute(archive_path) or std.mem.findScalar(u8, archive_path, 0) != null) {
        return error.InvalidBackupPath;
    }
    const stat = try Dir.cwd().statFile(store.io, archive_path, .{ .follow_symlinks = false });
    if (stat.kind != .file) return error.InvalidBackupArchive;

    var rand_bytes: [8]u8 = undefined;
    std.c.arc4random_buf(&rand_bytes, rand_bytes.len);
    const staging_name = try std.fmt.allocPrint(allocator, ".import-staging-{s}", .{std.fmt.bytesToHex(rand_bytes, .lower)});
    errdefer allocator.free(staging_name);

    try store.notes_dir.createDir(store.io, staging_name, private_dir);
    errdefer store.notes_dir.deleteTree(store.io, staging_name) catch {};
    var staging_dir = try store.notes_dir.openDir(store.io, staging_name, .{ .follow_symlinks = false, .iterate = true });
    defer staging_dir.close(store.io);

    if (progress_opt) |p| p.emit("正在解包并检查安全性…", 0, 1, 20);
    const extracted = try archive.extractToStaging(allocator, store.io, archive_path, staging_dir, cancel);
    defer extracted.deinit(allocator);

    if (progress_opt) |p| p.emit("正在校验 SHA-256 清单…", 1, 2, 55);
    const manifest_bytes = readRegularFileBounded(allocator, store.io, staging_dir, "manifest.json", archive.max_manifest_bytes) catch return error.MissingBackupManifest;
    defer allocator.free(manifest_bytes);
    const manifest_parsed = std.json.parseFromSlice(std.json.Value, allocator, manifest_bytes, .{}) catch return error.InvalidBackupManifest;
    defer manifest_parsed.deinit();
    if (manifest_parsed.value != .object) return error.InvalidBackupManifest;
    const root_obj = manifest_parsed.value.object;

    const ver_val = root_obj.get("schema_version") orelse return error.InvalidBackupManifest;
    if (ver_val != .integer or ver_val.integer != schema_version) return error.UnsupportedBackupVersion;

    const app_ver_str = if (root_obj.get("app_version")) |v| if (v == .string) v.string else "" else "";
    const exported_at_ms: i64 = if (root_obj.get("exported_at_ms")) |v| if (v == .integer) v.integer else 0 else 0;
    const files_val = root_obj.get("files") orelse return error.InvalidBackupManifest;
    if (files_val != .object) return error.InvalidBackupManifest;
    const files_obj = files_val.object;

    var options: ManifestOptions = .{};
    if (root_obj.get("options")) |ov| {
        if (ov == .object) {
            if (ov.object.get("include_versions")) |b| if (b == .bool) {
                options.include_versions = b.bool;
            };
            if (ov.object.get("include_scratchpad")) |b| if (b == .bool) {
                options.include_scratchpad = b.bool;
            };
            if (ov.object.get("include_deleted")) |b| if (b == .bool) {
                options.include_deleted = b.bool;
            };
        }
    }

    // Verify exact 1:1 match and SHA-256 between extracted data files and manifest.files.
    var verified_count: usize = 0;
    var extracted_list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (extracted_list.items) |p| allocator.free(p);
        extracted_list.deinit(allocator);
    }

    var counts: ManifestCounts = .{};
    var has_scratchpad = false;

    for (extracted.files) |ef| {
        try checkCancelled(cancel);
        if (ef.kind == .manifest) continue;
        const entry_meta = files_obj.get(ef.rel_path) orelse return error.ManifestMismatch;
        if (entry_meta != .object) return error.InvalidBackupManifest;
        const sz_val = entry_meta.object.get("size") orelse return error.InvalidBackupManifest;
        const hash_val = entry_meta.object.get("sha256") orelse return error.InvalidBackupManifest;
        if (sz_val != .integer or sz_val.integer < 0 or @as(u64, @intCast(sz_val.integer)) != ef.size) return error.BackupChecksumMismatch;
        if (hash_val != .string or !std.mem.eql(u8, hash_val.string, &ef.sha256)) return error.BackupChecksumMismatch;
        verified_count += 1;

        switch (ef.kind) {
            .library => counts.libraries += 1,
            .document => counts.notes += 1,
            .asset => {
                const ab = try readRegularFileBounded(allocator, store.io, staging_dir, ef.rel_path, archive.max_asset_bytes);
                defer allocator.free(ab);
                try verifyAssetBytes(ef.rel_path, ab);
                counts.images += 1;
            },
            .version => counts.versions += 1,
            .scratchpad => {
                has_scratchpad = true;
                const sb = try readRegularFileBounded(allocator, store.io, staging_dir, ef.rel_path, archive.max_scratchpad_bytes);
                defer allocator.free(sb);
                const sp_parsed = std.json.parseFromSlice(PersistedScratchpad, allocator, sb, .{ .ignore_unknown_fields = true }) catch return error.InvalidBackupManifest;
                defer sp_parsed.deinit();
                for (sp_parsed.value.slots) |slot| {
                    if (std.mem.trim(u8, slot.body_md, " \t\r\n").len != 0) counts.scratchpad_slots += 1;
                }
            },
            .manifest => {},
        }
        try extracted_list.append(allocator, try allocator.dupe(u8, ef.rel_path));
    }
    if (verified_count != files_obj.count()) return error.ManifestMismatch;

    // Validate libraries & notes against local Store for conflict counts.
    if (progress_opt) |p| p.emit("正在检测本地冲突…", 2, 2, 85);
    var conflicting_libraries: usize = 0;
    var conflicting_notes: usize = 0;

    try store.mutex.lock(store.io);
    defer store.mutex.unlock(store.io);

    if (staging_dir.openDir(store.io, "libraries", .{ .follow_symlinks = false, .iterate = true })) |libs_val| {
        var libs_dir = libs_val;
        defer libs_dir.close(store.io);
        var l_iter = libs_dir.iterate();
        while (try l_iter.next(store.io)) |l_entry| {
            const lib_id = parseLibIdDir(l_entry.name) orelse return error.InvalidBackupManifest;
            var s_lib_dir = try libs_dir.openDir(store.io, l_entry.name, .{ .follow_symlinks = false });
            defer s_lib_dir.close(store.io);
            const s_lib_bytes = readRegularFileBounded(allocator, store.io, s_lib_dir, "library.json", archive.max_library_bytes) catch return error.InvalidBackupManifest;
            defer allocator.free(s_lib_bytes);
            const s_lib = std.json.parseFromSlice(model.Library, allocator, s_lib_bytes, .{ .allocate = .alloc_always }) catch return error.InvalidBackupManifest;
            defer s_lib.deinit();
            if (!s_lib.value.id.eql(lib_id)) return error.InvalidBackupManifest;
            s_lib.value.validate() catch return error.InvalidBackupManifest;

            const local_lib_dir: ?Dir = store.libraries.openDir(store.io, l_entry.name, .{ .follow_symlinks = false }) catch null;
            defer if (local_lib_dir) |d| d.close(store.io);
            if (local_lib_dir != null) conflicting_libraries += 1;

            if (s_lib_dir.openDir(store.io, "documents", .{ .follow_symlinks = false, .iterate = true })) |s_docs_val| {
                var s_docs = s_docs_val;
                defer s_docs.close(store.io);
                var d_iter = s_docs.iterate();
                while (try d_iter.next(store.io)) |d_entry| {
                    const note_id = parseNoteIdJson(d_entry.name) orelse return error.InvalidBackupManifest;
                    const s_doc_bytes = try readRegularFileBounded(allocator, store.io, s_docs, d_entry.name, archive.max_note_bytes);
                    defer allocator.free(s_doc_bytes);
                    const s_note = std.json.parseFromSlice(model.Note, allocator, s_doc_bytes, .{ .allocate = .alloc_always }) catch return error.InvalidBackupManifest;
                    defer s_note.deinit();
                    if (!s_note.value.id.eql(note_id)) return error.InvalidBackupManifest;
                    s_note.value.validate(s_lib.value) catch return error.InvalidBackupManifest;

                    if (local_lib_dir) |ld| {
                        var l_docs = ld.openDir(store.io, "documents", .{ .follow_symlinks = false }) catch continue;
                        defer l_docs.close(store.io);
                        const l_bytes = readRegularFileBounded(allocator, store.io, l_docs, d_entry.name, archive.max_note_bytes) catch continue;
                        defer allocator.free(l_bytes);
                        const l_note = std.json.parseFromSlice(model.Note, allocator, l_bytes, .{ .allocate = .alloc_always }) catch continue;
                        defer l_note.deinit();
                        if (!std.mem.eql(u8, l_note.value.title, s_note.value.title) or
                            !std.mem.eql(u8, l_note.value.body_md, s_note.value.body_md) or
                            l_note.value.read_only != s_note.value.read_only)
                        {
                            conflicting_notes += 1;
                        }
                    }
                }
            } else |_| {}
        }
    } else |_| {}

    if (progress_opt) |p| p.emit("校验完成", 2, 2, 100);
    return .{
        .allocator = allocator,
        .archive_path = try allocator.dupe(u8, archive_path),
        .archive_name = try allocator.dupe(u8, std.fs.path.basename(archive_path)),
        .staging_name = staging_name,
        .exported_at_ms = exported_at_ms,
        .archive_bytes = stat.size,
        .app_version = try allocator.dupe(u8, app_ver_str),
        .counts = counts,
        .options = options,
        .conflicting_libraries = conflicting_libraries,
        .conflicting_notes = conflicting_notes,
        .has_scratchpad = has_scratchpad,
        .extracted_paths = try extracted_list.toOwnedSlice(allocator),
    };
}

fn clampUtf8Prefix(text: []const u8, max_chars: usize) []const u8 {
    var chars: usize = 0;
    var end: usize = 0;
    if (std.unicode.Utf8View.init(text)) |uv| {
        var it = uv.iterator();
        while (it.nextCodepointSlice()) |slice| {
            if (chars >= max_chars) break;
            end += slice.len;
            chars += 1;
        }
    } else |_| {}
    return text[0..end];
}

fn utf8Len(text: []const u8) usize {
    return std.unicode.utf8CountCodepoints(text) catch text.len;
}

fn makeUniqueLibraryName(allocator: Allocator, store: *Store, raw_name: []const u8) ![]u8 {
    var candidate = try allocator.dupe(u8, raw_name);
    var attempt: usize = 0;
    while (true) {
        var collision = false;
        var iter = store.libraries.iterate();
        while (try iter.next(store.io)) |entry| {
            const id = parseLibIdDir(entry.name) orelse continue;
            var d = store.libraries.openDir(store.io, entry.name, .{ .follow_symlinks = false }) catch continue;
            defer d.close(store.io);
            const bytes = readRegularFileBounded(allocator, store.io, d, "library.json", archive.max_library_bytes) catch continue;
            defer allocator.free(bytes);
            const parsed = std.json.parseFromSlice(model.Library, allocator, bytes, .{ .allocate = .alloc_always }) catch continue;
            defer parsed.deinit();
            if (!parsed.value.id.eql(id)) continue;
            if (parsed.value.deleted_at == null and std.mem.eql(u8, parsed.value.name, candidate)) {
                collision = true;
                break;
            }
        }
        if (!collision) return candidate;
        allocator.free(candidate);
        attempt += 1;
        var suffix_buf: [32]u8 = undefined;
        const suffix = if (attempt == 1)
            "（导入）"
        else
            try std.fmt.bufPrint(&suffix_buf, "（导入 {d}）", .{attempt});
        const suffix_chars = utf8Len(suffix);
        const prefix = clampUtf8Prefix(raw_name, model.max_directory_name -| suffix_chars);
        candidate = try std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix, suffix });
    }
}

fn makeCopyTitle(allocator: Allocator, raw_title: []const u8, date_str: []const u8) ![]u8 {
    var suffix_buf: [48]u8 = undefined;
    const suffix = try std.fmt.bufPrint(&suffix_buf, "（导入备份 {s}）", .{date_str});
    const suffix_chars = utf8Len(suffix);
    const prefix = clampUtf8Prefix(raw_title, model.max_title -| suffix_chars);
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix, suffix });
}

fn copyMissingAssets(allocator: Allocator, io: std.Io, src_lib: Dir, dst_lib: Dir, result: *ImportResult, cancel: ?*const std.atomic.Value(bool)) !void {
    var s_assets = src_lib.openDir(io, "assets", .{ .follow_symlinks = false, .iterate = true }) catch return;
    defer s_assets.close(io);
    var d_assets = try ensureDir(io, dst_lib, "assets", false);
    defer d_assets.close(io);

    var it = s_assets.iterate();
    while (try it.next(io)) |entry| {
        try checkCancelled(cancel);
        if (entry.name.len != 68 or !std.mem.endsWith(u8, entry.name, ".png")) continue;
        if (d_assets.statFile(io, entry.name, .{ .follow_symlinks = false })) |_| {
            continue;
        } else |err| if (err != error.FileNotFound) return err;
        const bytes = try readRegularFileBounded(allocator, io, s_assets, entry.name, archive.max_asset_bytes);
        defer allocator.free(bytes);
        try verifyAssetBytes(entry.name, bytes);
        try writeFileAtomicBytes(io, d_assets, entry.name, bytes, false);
        result.added_images += 1;
    }
}

fn copyVersionsForNote(
    allocator: Allocator,
    io: std.Io,
    src_lib: Dir,
    dst_lib: Dir,
    src_note_hex: []const u8,
    dst_lib_id: model.LibraryId,
    dst_note_id: model.NoteId,
    remap_ids: bool,
    result: *ImportResult,
) !void {
    var s_vers_root = src_lib.openDir(io, "versions", .{ .follow_symlinks = false }) catch return;
    defer s_vers_root.close(io);
    var s_nv = s_vers_root.openDir(io, src_note_hex, .{ .follow_symlinks = false, .iterate = true }) catch return;
    defer s_nv.close(io);

    var d_vers_root = try ensureDir(io, dst_lib, "versions", false);
    defer d_vers_root.close(io);
    const dst_note_hex = std.fmt.bytesToHex(dst_note_id.bytes, .lower);
    var d_nv = try ensureDir(io, d_vers_root, &dst_note_hex, false);
    defer d_nv.close(io);

    var it = s_nv.iterate();
    while (try it.next(io)) |entry| {
        if (entry.name.len != 37 or !std.mem.endsWith(u8, entry.name, ".json")) continue;
        if (d_nv.statFile(io, entry.name, .{ .follow_symlinks = false })) |_| {
            continue;
        } else |err| if (err != error.FileNotFound) return err;
        const bytes = readRegularFileBounded(allocator, io, s_nv, entry.name, archive.max_version_bytes) catch continue;
        defer allocator.free(bytes);
        if (remap_ids) {
            const parsed = std.json.parseFromSlice(model.NoteVersion, allocator, bytes, .{ .allocate = .alloc_always }) catch continue;
            defer parsed.deinit();
            var v = parsed.value;
            v.library_id = dst_lib_id;
            v.note_id = dst_note_id;
            const encoded = try std.json.Stringify.valueAlloc(allocator, v, .{});
            defer allocator.free(encoded);
            try writeFileAtomicBytes(io, d_nv, entry.name, encoded, false);
        } else {
            try writeFileAtomicBytes(io, d_nv, entry.name, bytes, false);
        }
        result.added_versions += 1;
    }
}

fn archiveLocalNoteVersionLocked(allocator: Allocator, io: std.Io, dst_lib: Dir, local_note: model.Note) !void {
    var vers_root = try ensureDir(io, dst_lib, "versions", false);
    defer vers_root.close(io);
    const note_hex = std.fmt.bytesToHex(local_note.id.bytes, .lower);
    var nv_dir = try ensureDir(io, vers_root, &note_hex, true);
    defer nv_dir.close(io);

    var max_num: u64 = 0;
    var it = nv_dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.name.len != 37 or !std.mem.endsWith(u8, entry.name, ".json")) continue;
        const bytes = readRegularFileBounded(allocator, io, nv_dir, entry.name, archive.max_version_bytes) catch continue;
        defer allocator.free(bytes);
        const parsed = std.json.parseFromSlice(model.NoteVersion, allocator, bytes, .{ .allocate = .alloc_always }) catch continue;
        defer parsed.deinit();
        if (parsed.value.version_number > max_num) max_num = parsed.value.version_number;
    }

    var id_bytes: [16]u8 = undefined;
    std.c.arc4random_buf(&id_bytes, id_bytes.len);
    const id_hex = std.fmt.bytesToHex(id_bytes, .lower);
    const ver = model.NoteVersion{
        .id = &id_hex,
        .note_id = local_note.id,
        .library_id = local_note.library_id,
        .version_number = max_num + 1,
        .label = "覆盖前自动备份",
        .auto_backup = true,
        .source_revision = local_note.revision,
        .title = local_note.title,
        .body_md = local_note.body_md,
        .created_at = nowMs(io),
    };
    const encoded = try std.json.Stringify.valueAlloc(allocator, ver, .{});
    defer allocator.free(encoded);
    const filename = id_hex ++ ".json".*;
    try writeFileAtomicBytes(io, nv_dir, &filename, encoded, false);
}

fn mergeMissingFolders(allocator: Allocator, local_lib: model.Library, backup_lib: model.Library) !struct { folders: []model.Folder, changed: bool } {
    var out: std.ArrayList(model.Folder) = .empty;
    errdefer out.deinit(allocator);
    for (local_lib.folders) |f| try out.append(allocator, f);
    var changed = false;
    for (backup_lib.folders) |bf| {
        var exists = false;
        for (out.items) |ef| {
            if (ef.id.eql(bf.id)) {
                exists = true;
                break;
            }
        }
        if (exists) continue;
        // Skip if parent missing or sibling name conflict among visible folders.
        if (bf.parent_id) |pid| {
            var parent_found = false;
            for (out.items) |ef| {
                if (ef.id.eql(pid)) {
                    parent_found = true;
                    break;
                }
            }
            if (!parent_found) continue;
        }
        var name_conflict = false;
        for (out.items) |ef| {
            if (std.meta.eql(ef.parent_id, bf.parent_id) and ef.deleted_at == null and bf.deleted_at == null and std.mem.eql(u8, ef.name, bf.name)) {
                name_conflict = true;
                break;
            }
        }
        if (name_conflict) continue;
        try out.append(allocator, bf);
        changed = true;
    }
    return .{ .folders = try out.toOwnedSlice(allocator), .changed = changed };
}

pub fn commitImport(
    allocator: Allocator,
    store: *Store,
    scratchpad_opt: ?*ScratchpadStore,
    preview: *const ImportPreview,
    strategy: ConflictStrategy,
    progress_opt: ?Progress,
    cancel: ?*const std.atomic.Value(bool),
) !ImportResult {
    try checkCancelled(cancel);
    var staging_dir = try store.notes_dir.openDir(store.io, preview.staging_name, .{ .follow_symlinks = false });
    defer staging_dir.close(store.io);

    var result: ImportResult = .{};
    var date_buf: [10]u8 = undefined;
    const date_str = try formatDateOnly(nowMs(store.io), &date_buf);

    try store.mutex.lock(store.io);
    defer store.mutex.unlock(store.io);

    if (staging_dir.openDir(store.io, "libraries", .{ .follow_symlinks = false, .iterate = true })) |libs_val| {
        var s_libs_dir = libs_val;
        defer s_libs_dir.close(store.io);
        var l_iter = s_libs_dir.iterate();
        var lib_idx: usize = 0;

        while (try l_iter.next(store.io)) |l_entry| {
            try checkCancelled(cancel);
            const src_lib_id = parseLibIdDir(l_entry.name) orelse continue;
            lib_idx += 1;
            if (progress_opt) |p| p.emit("正在写入知识库与笔记…", lib_idx, @max(preview.counts.libraries, 1), 30);

            var s_lib_dir = try s_libs_dir.openDir(store.io, l_entry.name, .{ .follow_symlinks = false });
            defer s_lib_dir.close(store.io);
            const s_lib_bytes = try readRegularFileBounded(allocator, store.io, s_lib_dir, "library.json", archive.max_library_bytes);
            defer allocator.free(s_lib_bytes);
            const s_lib_parsed = try std.json.parseFromSlice(model.Library, allocator, s_lib_bytes, .{ .allocate = .alloc_always });
            defer s_lib_parsed.deinit();
            const backup_lib = s_lib_parsed.value;

            var folder_map: std.AutoHashMapUnmanaged(model.FolderId, model.FolderId) = .empty;
            defer folder_map.deinit(allocator);

            const target_lib_id: model.LibraryId = if (strategy == .as_new_libraries) model.LibraryId.generate() else src_lib_id;
            const target_lib_hex = std.fmt.bytesToHex(target_lib_id.bytes, .lower);

            const lib_exists_locally = if (strategy == .as_new_libraries)
                false
            else if (store.libraries.statFile(store.io, &target_lib_hex, .{ .follow_symlinks = false })) |_| true else |_| false;

            var d_lib_dir = try ensureDir(store.io, store.libraries, &target_lib_hex, false);
            defer d_lib_dir.close(store.io);
            var d_docs_dir = try ensureDir(store.io, d_lib_dir, "documents", false);
            defer d_docs_dir.close(store.io);

            if (strategy == .as_new_libraries) {
                // Regenerate all folder IDs while preserving parent links.
                var new_folders = try allocator.alloc(model.Folder, backup_lib.folders.len);
                defer allocator.free(new_folders);
                for (backup_lib.folders) |f| try folder_map.put(allocator, f.id, model.FolderId.generate());
                for (backup_lib.folders, 0..) |f, i| {
                    new_folders[i] = .{
                        .id = folder_map.get(f.id).?,
                        .parent_id = if (f.parent_id) |pid| folder_map.get(pid) else null,
                        .name = f.name,
                        .sort_order = f.sort_order,
                        .deleted_at = f.deleted_at,
                    };
                }
                const unique_name = try makeUniqueLibraryName(allocator, store, backup_lib.name);
                defer allocator.free(unique_name);
                const new_lib = model.Library{
                    .id = target_lib_id,
                    .name = unique_name,
                    .ai_readable = backup_lib.ai_readable,
                    .ai_writable = backup_lib.ai_writable,
                    .access_revision = 1,
                    .revision = 1,
                    .folders = new_folders,
                    .deleted_at = backup_lib.deleted_at,
                };
                try new_lib.validate();
                const enc = try std.json.Stringify.valueAlloc(allocator, new_lib, .{});
                defer allocator.free(enc);
                try writeFileAtomicBytes(store.io, d_lib_dir, "library.json", enc, true);
                result.added_libraries += 1;
            } else if (!lib_exists_locally) {
                const unique_name = if (backup_lib.deleted_at == null)
                    try makeUniqueLibraryName(allocator, store, backup_lib.name)
                else
                    try allocator.dupe(u8, backup_lib.name);
                defer allocator.free(unique_name);
                var new_lib = backup_lib;
                new_lib.name = unique_name;
                try new_lib.validate();
                const enc = try std.json.Stringify.valueAlloc(allocator, new_lib, .{});
                defer allocator.free(enc);
                try writeFileAtomicBytes(store.io, d_lib_dir, "library.json", enc, true);
                result.added_libraries += 1;
            } else {
                // Existing library: merge missing folders safely.
                const l_lib_bytes = try readRegularFileBounded(allocator, store.io, d_lib_dir, "library.json", archive.max_library_bytes);
                defer allocator.free(l_lib_bytes);
                const l_lib_parsed = try std.json.parseFromSlice(model.Library, allocator, l_lib_bytes, .{ .allocate = .alloc_always });
                defer l_lib_parsed.deinit();
                const merged = try mergeMissingFolders(allocator, l_lib_parsed.value, backup_lib);
                defer allocator.free(merged.folders);
                if (merged.changed) {
                    var updated = l_lib_parsed.value;
                    updated.folders = merged.folders;
                    updated.revision = try identity.advance(updated.revision);
                    try updated.validate();
                    const enc = try std.json.Stringify.valueAlloc(allocator, updated, .{});
                    defer allocator.free(enc);
                    try writeFileAtomicBytes(store.io, d_lib_dir, "library.json", enc, true);
                }
            }

            // Reload effective target library so note folder validation is accurate.
            const eff_bytes = try readRegularFileBounded(allocator, store.io, d_lib_dir, "library.json", archive.max_library_bytes);
            defer allocator.free(eff_bytes);
            const eff_parsed = try std.json.parseFromSlice(model.Library, allocator, eff_bytes, .{ .allocate = .alloc_always });
            defer eff_parsed.deinit();
            const eff_lib = eff_parsed.value;

            try copyMissingAssets(allocator, store.io, s_lib_dir, d_lib_dir, &result, cancel);

            if (s_lib_dir.openDir(store.io, "documents", .{ .follow_symlinks = false, .iterate = true })) |s_docs_val| {
                var s_docs = s_docs_val;
                defer s_docs.close(store.io);
                var d_iter = s_docs.iterate();
                while (try d_iter.next(store.io)) |d_entry| {
                    try checkCancelled(cancel);
                    _ = parseNoteIdJson(d_entry.name) orelse continue;
                    const s_doc_bytes = try readRegularFileBounded(allocator, store.io, s_docs, d_entry.name, archive.max_note_bytes);
                    defer allocator.free(s_doc_bytes);
                    const s_note_parsed = try std.json.parseFromSlice(model.Note, allocator, s_doc_bytes, .{ .allocate = .alloc_always });
                    defer s_note_parsed.deinit();
                    const b_note = s_note_parsed.value;
                    const src_note_hex = d_entry.name[0..32];

                    const mapped_folder: ?model.FolderId = if (b_note.folder_id) |fid| blk: {
                        const cand = if (strategy == .as_new_libraries) (folder_map.get(fid) orelse break :blk null) else fid;
                        break :blk if (eff_lib.folderIndex(cand) != null) cand else null;
                    } else null;

                    if (strategy == .as_new_libraries) {
                        const new_note_id = model.NoteId.generate();
                        var n = b_note;
                        n.id = new_note_id;
                        n.library_id = target_lib_id;
                        n.folder_id = mapped_folder;
                        n.revision = 1;
                        try n.validate(eff_lib);
                        const enc = try std.json.Stringify.valueAlloc(allocator, n, .{});
                        defer allocator.free(enc);
                        const fname = std.fmt.bytesToHex(new_note_id.bytes, .lower) ++ ".json".*;
                        try writeFileAtomicBytes(store.io, d_docs_dir, &fname, enc, false);
                        try copyVersionsForNote(allocator, store.io, s_lib_dir, d_lib_dir, src_note_hex, target_lib_id, new_note_id, true, &result);
                        result.added_notes += 1;
                        continue;
                    }

                    const local_exists = if (d_docs_dir.statFile(store.io, d_entry.name, .{ .follow_symlinks = false })) |_| true else |_| false;
                    if (!local_exists) {
                        var n = b_note;
                        n.library_id = target_lib_id;
                        n.folder_id = mapped_folder;
                        try n.validate(eff_lib);
                        const enc = try std.json.Stringify.valueAlloc(allocator, n, .{});
                        defer allocator.free(enc);
                        try writeFileAtomicBytes(store.io, d_docs_dir, d_entry.name, enc, false);
                        try copyVersionsForNote(allocator, store.io, s_lib_dir, d_lib_dir, src_note_hex, target_lib_id, n.id, false, &result);
                        result.added_notes += 1;
                        continue;
                    }

                    const l_bytes = try readRegularFileBounded(allocator, store.io, d_docs_dir, d_entry.name, archive.max_note_bytes);
                    defer allocator.free(l_bytes);
                    const l_parsed = try std.json.parseFromSlice(model.Note, allocator, l_bytes, .{ .allocate = .alloc_always });
                    defer l_parsed.deinit();
                    const l_note = l_parsed.value;

                    const identical = std.mem.eql(u8, l_note.title, b_note.title) and
                        std.mem.eql(u8, l_note.body_md, b_note.body_md) and
                        l_note.read_only == b_note.read_only;
                    if (identical) {
                        try copyVersionsForNote(allocator, store.io, s_lib_dir, d_lib_dir, src_note_hex, target_lib_id, l_note.id, false, &result);
                        result.skipped_notes += 1;
                        continue;
                    }

                    if (strategy == .smart_merge) {
                        const copy_id = model.NoteId.generate();
                        const copy_title = try makeCopyTitle(allocator, b_note.title, date_str);
                        defer allocator.free(copy_title);
                        var copy_note = b_note;
                        copy_note.id = copy_id;
                        copy_note.library_id = target_lib_id;
                        copy_note.folder_id = mapped_folder;
                        copy_note.title = copy_title;
                        copy_note.read_only = false;
                        copy_note.revision = 1;
                        try copy_note.validate(eff_lib);
                        const enc = try std.json.Stringify.valueAlloc(allocator, copy_note, .{});
                        defer allocator.free(enc);
                        const fname = std.fmt.bytesToHex(copy_id.bytes, .lower) ++ ".json".*;
                        try writeFileAtomicBytes(store.io, d_docs_dir, &fname, enc, false);
                        try copyVersionsForNote(allocator, store.io, s_lib_dir, d_lib_dir, src_note_hex, target_lib_id, copy_id, true, &result);
                        result.copied_notes += 1;
                    } else {
                        // overwrite_matching_ids: snapshot local note first so rollback is always possible.
                        try archiveLocalNoteVersionLocked(allocator, store.io, d_lib_dir, l_note);
                        var next_note = b_note;
                        next_note.library_id = target_lib_id;
                        next_note.folder_id = mapped_folder;
                        next_note.revision = try identity.advance(l_note.revision);
                        try next_note.validate(eff_lib);
                        const enc = try std.json.Stringify.valueAlloc(allocator, next_note, .{});
                        defer allocator.free(enc);
                        try writeFileAtomicBytes(store.io, d_docs_dir, d_entry.name, enc, true);
                        try copyVersionsForNote(allocator, store.io, s_lib_dir, d_lib_dir, src_note_hex, target_lib_id, next_note.id, false, &result);
                        result.overwritten_notes += 1;
                    }
                }
            } else |_| {}
        }
    } else |_| {}

    if (preview.has_scratchpad) {
        if (scratchpad_opt) |sp| {
            if (readRegularFileBounded(allocator, store.io, staging_dir, "scratchpad/state.json", archive.max_scratchpad_bytes)) |sp_bytes| {
                defer allocator.free(sp_bytes);
                if (std.json.parseFromSlice(PersistedScratchpad, allocator, sp_bytes, .{ .ignore_unknown_fields = true })) |sp_parsed| {
                    defer sp_parsed.deinit();
                    const only_empty = strategy != .overwrite_matching_ids;
                    var changed = false;
                    for (sp_parsed.value.slots, 0..) |slot, i| {
                        if (i >= @import("scratchpad_store.zig").slot_count) break;
                        const applied = sp.applyBackupSlot(@intCast(i), slot.body_md, slot.updated_at, only_empty) catch false;
                        if (applied) {
                            result.scratchpad_imported += 1;
                            changed = true;
                        }
                    }
                    if (changed) sp.persist() catch {};
                } else |_| {}
            } else |_| {}
        }
    }

    store.invalidateAfterRestoreLocked();
    if (progress_opt) |p| p.emit("导入完成", 1, 1, 100);
    return result;
}

test "notes backup round-trip preserves libraries, notes, versions, assets, scratchpad, and excludes local files" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var src_tmp = std.testing.tmpDir(.{});
    defer src_tmp.cleanup();
    var dst_tmp = std.testing.tmpDir(.{});
    defer dst_tmp.cleanup();
    var out_tmp = std.testing.tmpDir(.{});
    defer out_tmp.cleanup();

    var src_store = try Store.init(a, io, src_tmp.dir);
    defer src_store.deinit();
    var src_sp = try ScratchpadStore.init(a, io, src_tmp.dir);
    defer src_sp.deinit();

    const lib_id = try src_store.createLibrary("日常");
    _ = try src_store.changeLibrary(lib_id, 1, .{ .ai_readable = true });
    const folder_id = try src_store.createFolder(lib_id, null, "运维", 2);
    const note_key = try src_store.createNote(lib_id, folder_id, "排查记录");
    _ = try src_store.changeNote(note_key, 1, .{ .save = .{ .title = "排查记录", .body_md = "第一版内容" } });
    const archived_ver = try src_store.archiveNoteVersion(a, note_key, "初始版本", false);
    defer archived_ver.deinit(a);
    _ = try src_store.changeNote(note_key, 2, .{ .lock = .{ .title = "排查记录", .body_md = "锁定内容" } });

    // Place a valid content-addressed PNG asset.
    const fake_png = "\x89PNG\r\n\x1a\nhello-image";
    const asset_hex = sha256Hex(fake_png);
    const asset_name = asset_hex ++ ".png".*;
    var src_lib_dir = try src_store.openLibrary(lib_id);
    defer src_lib_dir.close(io);
    var src_assets = try ensureDir(io, src_lib_dir, "assets", false);
    defer src_assets.close(io);
    try writeFileAtomicBytes(io, src_assets, &asset_name, fake_png, false);

    // Scratchpad content.
    try src_sp.updateBody(0, "速记内容 A");
    // Register a local file (must be excluded from export!).
    try src_tmp.dir.writeFile(io, .{ .sub_path = "ext.md", .data = "# External" });
    const ext_abs = try src_tmp.dir.realPathFileAlloc(io, "ext.md", a);
    defer a.free(ext_abs);
    _ = try src_store.registerLocalFile(ext_abs);

    // Guard: reject exporting inside private data directory.
    const src_root_abs = try src_tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(src_root_abs);
    const private_dest = try std.fs.path.join(a, &.{ src_root_abs, "inside.zwnotes" });
    defer a.free(private_dest);
    try std.testing.expectError(error.ExportPrivateDestination, exportArchive(a, &src_store, &src_sp, private_dest, .{}, null, null));

    const out_root = try out_tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(out_root);
    const archive_path = try std.fs.path.join(a, &.{ out_root, "test.zwnotes" });
    defer a.free(archive_path);

    const exported = try exportArchive(a, &src_store, &src_sp, archive_path, .{}, null, null);
    try std.testing.expectEqual(@as(usize, 1), exported.libraries);
    try std.testing.expectEqual(@as(usize, 1), exported.notes);
    try std.testing.expectEqual(@as(usize, 1), exported.images);
    try std.testing.expectEqual(@as(usize, 1), exported.versions);
    try std.testing.expectEqual(@as(usize, 1), exported.scratchpad_slots);

    // Import into empty destination store.
    var dst_store = try Store.init(a, io, dst_tmp.dir);
    defer dst_store.deinit();
    var dst_sp = try ScratchpadStore.init(a, io, dst_tmp.dir);
    defer dst_sp.deinit();

    var preview = try inspectArchive(a, &dst_store, &dst_sp, archive_path, null, null);
    defer preview.deinit(&dst_store);
    try std.testing.expectEqual(@as(usize, 0), preview.conflicting_libraries);
    try std.testing.expectEqual(@as(usize, 0), preview.conflicting_notes);
    try std.testing.expect(preview.has_scratchpad);

    const imported = try commitImport(a, &dst_store, &dst_sp, &preview, .smart_merge, null, null);
    try std.testing.expectEqual(@as(usize, 1), imported.added_libraries);
    try std.testing.expectEqual(@as(usize, 1), imported.added_notes);
    try std.testing.expectEqual(@as(usize, 1), imported.added_images);
    try std.testing.expectEqual(@as(usize, 1), imported.added_versions);
    try std.testing.expectEqual(@as(usize, 1), imported.scratchpad_imported);

    const restored_lib = try dst_store.loadLibrary(a, lib_id, .active);
    defer restored_lib.deinit();
    try std.testing.expect(restored_lib.value.ai_readable);
    const restored_note = try dst_store.loadNote(a, note_key, .active);
    defer restored_note.deinit();
    try std.testing.expectEqualStrings("锁定内容", restored_note.value.body_md);
    try std.testing.expect(restored_note.value.read_only);
    try std.testing.expectEqualStrings("速记内容 A", dst_sp.body(0));
    const local_state = try dst_store.loadLocalLibraryState(a);
    defer local_state.deinit();
    try std.testing.expectEqual(@as(usize, 0), local_state.value.entries.len);
}

test "notes backup enforces all three conflict strategies and rejects tampered archives" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp_a = std.testing.tmpDir(.{});
    defer tmp_a.cleanup();
    var out_tmp = std.testing.tmpDir(.{});
    defer out_tmp.cleanup();

    var store = try Store.init(a, io, tmp_a.dir);
    defer store.deinit();
    var sp = try ScratchpadStore.init(a, io, tmp_a.dir);
    defer sp.deinit();

    const lib_id = try store.createLibrary("项目");
    const key = try store.createNote(lib_id, null, "设计");
    _ = try store.changeNote(key, 1, .{ .save = .{ .title = "设计", .body_md = "备份版本" } });
    try sp.updateBody(0, "备份便签");

    const out_root = try out_tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(out_root);
    const archive_path = try std.fs.path.join(a, &.{ out_root, "conflict.zwnotes" });
    defer a.free(archive_path);
    _ = try exportArchive(a, &store, &sp, archive_path, .{}, null, null);

    // Mutate local note and scratchpad so conflict occurs.
    _ = try store.changeNote(key, 2, .{ .save = .{ .title = "设计", .body_md = "本地新版本" } });
    try sp.updateBody(0, "本地便签");

    // 1. smart_merge creates a copy and leaves local untouched.
    {
        var preview = try inspectArchive(a, &store, &sp, archive_path, null, null);
        defer preview.deinit(&store);
        try std.testing.expectEqual(@as(usize, 1), preview.conflicting_notes);
        const res = try commitImport(a, &store, &sp, &preview, .smart_merge, null, null);
        try std.testing.expectEqual(@as(usize, 1), res.copied_notes);
        try std.testing.expectEqual(@as(usize, 0), res.scratchpad_imported);
        const cur = try store.loadNote(a, key, .active);
        defer cur.deinit();
        try std.testing.expectEqualStrings("本地新版本", cur.value.body_md);
        try std.testing.expectEqualStrings("本地便签", sp.body(0));
    }

    // 2. as_new_libraries creates isolated library with fresh IDs.
    {
        var preview = try inspectArchive(a, &store, &sp, archive_path, null, null);
        defer preview.deinit(&store);
        const res = try commitImport(a, &store, &sp, &preview, .as_new_libraries, null, null);
        try std.testing.expectEqual(@as(usize, 1), res.added_libraries);
        try std.testing.expectEqual(@as(usize, 1), res.added_notes);
    }

    // 3. overwrite_matching_ids archives old local body into versions/ before overwrite.
    {
        var preview = try inspectArchive(a, &store, &sp, archive_path, null, null);
        defer preview.deinit(&store);
        const res = try commitImport(a, &store, &sp, &preview, .overwrite_matching_ids, null, null);
        try std.testing.expectEqual(@as(usize, 1), res.overwritten_notes);
        try std.testing.expectEqual(@as(usize, 1), res.scratchpad_imported);
        const cur = try store.loadNote(a, key, .active);
        defer cur.deinit();
        try std.testing.expectEqualStrings("备份版本", cur.value.body_md);
        const vers = try store.listNoteVersions(a, key);
        defer {
            for (vers) |v| v.deinit(a);
            a.free(vers);
        }
        try std.testing.expect(vers.len >= 1);
        try std.testing.expect(vers[0].auto_backup);
    }

    // 4. Reject tampered checksum archive.
    const bad_path = try std.fs.path.join(a, &.{ out_root, "tampered.zwnotes" });
    defer a.free(bad_path);
    {
        var w = try archive.Writer.init(a, io, out_tmp.dir, "tampered.zwnotes", true);
        defer w.deinit();
        const lib_hex = std.fmt.bytesToHex(lib_id.bytes, .lower);
        const rel = try std.fmt.allocPrint(a, "libraries/{s}/library.json", .{lib_hex});
        defer a.free(rel);
        try w.addBytes(rel, "{}", null);
        const bad_manifest = try std.fmt.allocPrint(
            a,
            "{{\"schema_version\":1,\"files\":{{\"{s}\":{{\"size\":2,\"sha256\":\"0000000000000000000000000000000000000000000000000000000000000000\"}}}}}}",
            .{rel},
        );
        defer a.free(bad_manifest);
        try w.addBytes("manifest.json", bad_manifest, null);
        try w.commit(null);
    }
    try std.testing.expectError(error.BackupChecksumMismatch, inspectArchive(a, &store, &sp, bad_path, null, null));
}

test "notes backup blocks export when unsaved drafts exist" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(a, io, tmp.dir);
    defer store.deinit();
    var docs = Documents.init(a, &store);
    defer docs.deinit();
    const lib = try store.createLibrary("草稿测试");
    const key = try store.createNote(lib, null, "笔记");
    const owner = identity.SessionHandle{ .session_id = @fromBackingInt(1), .generation = 1 };
    const access = try docs.open(key, owner);
    const lease = access.lease;
    const snap = try docs.snapshot(lease);
    _ = try docs.replaceBody(snap.stamp, .{ .range = .{ .start = 0, .end = 0 }, .text = "未保存改动" }, .{ .anchor = 0, .head = 0 }, .{ .anchor = 0, .head = 0 });
    try std.testing.expectError(error.UnsavedDraftsPending, checkUnsavedDrafts(&docs));
}
