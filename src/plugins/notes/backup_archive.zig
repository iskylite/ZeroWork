//! Streaming, strict-whitelist ZIP container wrapper backed by macOS system
//! libarchive. Used exclusively for `.zwnotes` full notes backup/restore.
const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const File = std.Io.File;

pub const max_entries: usize = 50_000;
pub const max_total_bytes: u64 = 1024 * 1024 * 1024; // 1 GiB
pub const max_manifest_bytes: usize = 16 * 1024 * 1024;
pub const max_library_bytes: usize = 1024 * 1024;
pub const max_note_bytes: usize = 8 * 1024 * 1024;
pub const max_version_bytes: usize = max_note_bytes + 64 * 1024;
pub const max_asset_bytes: usize = 16 * 1024 * 1024;
pub const max_scratchpad_bytes: usize = 8 * 1024 * 1024;

const private_dir: Dir.Permissions = @fromBackingInt(0o700);
const private_file: File.Permissions = @fromBackingInt(0o600);

const ARCHIVE_OK: c_int = 0;
const ARCHIVE_EOF: c_int = 1;
const S_IFDIR: std.c.mode_t = 0o040000;
const S_IFREG: std.c.mode_t = 0o100000;
const S_IFMT: std.c.mode_t = 0o170000;

const Archive = opaque {};
const ArchiveEntry = opaque {};

extern "c" fn archive_write_new() ?*Archive;
extern "c" fn archive_write_set_format_zip(a: *Archive) c_int;
extern "c" fn archive_write_open_fd(a: *Archive, fd: c_int) c_int;
extern "c" fn archive_write_header(a: *Archive, entry: *ArchiveEntry) c_int;
extern "c" fn archive_write_data(a: *Archive, buf: *const anyopaque, size: usize) isize;
extern "c" fn archive_write_finish_entry(a: *Archive) c_int;
extern "c" fn archive_write_close(a: *Archive) c_int;
extern "c" fn archive_write_free(a: *Archive) c_int;

extern "c" fn archive_read_new() ?*Archive;
extern "c" fn archive_read_support_format_zip(a: *Archive) c_int;
extern "c" fn archive_read_support_filter_none(a: *Archive) c_int;
extern "c" fn archive_read_open_filename(a: *Archive, filename: [*:0]const u8, block_size: usize) c_int;
extern "c" fn archive_read_next_header(a: *Archive, entry: *?*ArchiveEntry) c_int;
extern "c" fn archive_read_data(a: *Archive, buf: *anyopaque, size: usize) isize;
extern "c" fn archive_read_free(a: *Archive) c_int;

extern "c" fn archive_entry_new() ?*ArchiveEntry;
extern "c" fn archive_entry_set_pathname(entry: *ArchiveEntry, pathname: [*:0]const u8) void;
extern "c" fn archive_entry_set_size(entry: *ArchiveEntry, size: i64) void;
extern "c" fn archive_entry_set_filetype(entry: *ArchiveEntry, filetype: std.c.mode_t) void;
extern "c" fn archive_entry_set_perm(entry: *ArchiveEntry, perm: std.c.mode_t) void;
extern "c" fn archive_entry_free(entry: *ArchiveEntry) void;

extern "c" fn archive_entry_pathname_utf8(entry: *ArchiveEntry) ?[*:0]const u8;
extern "c" fn archive_entry_hardlink(entry: *ArchiveEntry) ?[*:0]const u8;
extern "c" fn archive_entry_symlink_utf8(entry: *ArchiveEntry) ?[*:0]const u8;
extern "c" fn archive_entry_is_encrypted(entry: *ArchiveEntry) c_int;
extern "c" fn archive_entry_filetype(entry: *ArchiveEntry) std.c.mode_t;

pub const EntryKind = enum {
    manifest,
    scratchpad,
    library,
    document,
    version,
    asset,
};

pub fn maxBytesForKind(kind: EntryKind) usize {
    return switch (kind) {
        .manifest => max_manifest_bytes,
        .scratchpad => max_scratchpad_bytes,
        .library => max_library_bytes,
        .document => max_note_bytes,
        .version => max_version_bytes,
        .asset => max_asset_bytes,
    };
}

fn isLowerHex(slice: []const u8) bool {
    for (slice) |c| {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    }
    return true;
}

/// Validates a relative archive path strictly against the `.zwnotes` whitelist.
/// Rejects traversal (`..`, `.`), leading slashes, backslashes, NUL bytes, and
/// any unexpected filename or directory depth.
pub fn classifyPath(raw: []const u8) ?EntryKind {
    if (raw.len == 0 or raw.len > 256) return null;
    if (raw[0] == '/' or std.mem.findAny(u8, raw, "\\\x00") != null) return null;
    if (!std.unicode.utf8ValidateSlice(raw)) return null;
    if (std.mem.eql(u8, raw, "manifest.json")) return .manifest;
    if (std.mem.eql(u8, raw, "scratchpad/state.json")) return .scratchpad;

    var parts = std.mem.splitScalar(u8, raw, '/');
    const root = parts.next() orelse return null;
    if (!std.mem.eql(u8, root, "libraries")) return null;
    const lib_hex = parts.next() orelse return null;
    if (lib_hex.len != 32 or !isLowerHex(lib_hex)) return null;
    const third = parts.next() orelse return null;

    if (std.mem.eql(u8, third, "library.json")) {
        return if (parts.next() == null) .library else null;
    }
    if (std.mem.eql(u8, third, "documents")) {
        const leaf = parts.next() orelse return null;
        if (parts.next() != null) return null;
        if (leaf.len != 37 or !std.mem.endsWith(u8, leaf, ".json")) return null;
        if (!isLowerHex(leaf[0..32])) return null;
        return .document;
    }
    if (std.mem.eql(u8, third, "assets")) {
        const leaf = parts.next() orelse return null;
        if (parts.next() != null) return null;
        if (leaf.len != 68 or !std.mem.endsWith(u8, leaf, ".png")) return null;
        if (!isLowerHex(leaf[0..64])) return null;
        return .asset;
    }
    if (std.mem.eql(u8, third, "versions")) {
        const note_hex = parts.next() orelse return null;
        if (note_hex.len != 32 or !isLowerHex(note_hex)) return null;
        const leaf = parts.next() orelse return null;
        if (parts.next() != null) return null;
        if (leaf.len != 37 or !std.mem.endsWith(u8, leaf, ".json")) return null;
        if (!isLowerHex(leaf[0..32])) return null;
        return .version;
    }
    return null;
}

pub fn isAllowedArchiveDir(raw: []const u8) bool {
    var trimmed = raw;
    if (trimmed.len > 0 and trimmed[trimmed.len - 1] == '/') {
        trimmed = trimmed[0 .. trimmed.len - 1];
    }
    if (trimmed.len == 0 or trimmed[0] == '/' or std.mem.findAny(u8, trimmed, "\\\x00") != null) return false;
    if (std.mem.eql(u8, trimmed, "libraries") or std.mem.eql(u8, trimmed, "scratchpad")) return true;
    var parts = std.mem.splitScalar(u8, trimmed, '/');
    const root = parts.next() orelse return false;
    if (!std.mem.eql(u8, root, "libraries")) return false;
    const lib_hex = parts.next() orelse return false;
    if (lib_hex.len != 32 or !isLowerHex(lib_hex)) return false;
    const third = parts.next() orelse return true;
    if (std.mem.eql(u8, third, "documents") or std.mem.eql(u8, third, "assets")) {
        return parts.next() == null;
    }
    if (std.mem.eql(u8, third, "versions")) {
        const note_hex = parts.next() orelse return true;
        if (note_hex.len != 32 or !isLowerHex(note_hex)) return false;
        return parts.next() == null;
    }
    return false;
}

pub fn validateBackupExtension(leaf: []const u8) !void {
    if (leaf.len == 0 or leaf.len > 255 or !std.unicode.utf8ValidateSlice(leaf)) return error.InvalidBackupPath;
    if (std.mem.findAny(u8, leaf, "/\\\x00") != null) return error.InvalidBackupPath;
    const ok_zw = leaf.len > ".zwnotes".len and std.ascii.endsWithIgnoreCase(leaf, ".zwnotes");
    const ok_zip = leaf.len > ".zip".len and std.ascii.endsWithIgnoreCase(leaf, ".zip");
    if (!ok_zw and !ok_zip) return error.InvalidBackupPath;
}

fn checkCancelled(cancel: ?*const std.atomic.Value(bool)) !void {
    if (cancel) |flag| if (flag.load(.acquire)) return error.BackupCancelled;
}

pub const Writer = struct {
    allocator: Allocator,
    io: std.Io,
    dir: Dir,
    leaf: []const u8,
    atomic: File.Atomic,
    archive: ?*Archive,
    finished: bool = false,
    replace: bool,
    total_bytes: u64 = 0,
    entry_count: usize = 0,

    pub fn init(allocator: Allocator, io: std.Io, dir: Dir, leaf: []const u8, replace: bool) !Writer {
        try validateBackupExtension(leaf);
        const existing = dir.statFile(io, leaf, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (existing) |st| {
            if (!replace or st.kind != .file) return error.ExportDestinationExists;
        }
        var atomic = try dir.createFileAtomic(io, leaf, .{ .permissions = private_file, .replace = replace });
        errdefer atomic.deinit(io);
        const a = archive_write_new() orelse return error.ArchiveInitFailed;
        errdefer _ = archive_write_free(a);
        if (archive_write_set_format_zip(a) != ARCHIVE_OK) return error.ArchiveInitFailed;
        if (archive_write_open_fd(a, atomic.file.handle) != ARCHIVE_OK) return error.ArchiveOpenFailed;
        return .{
            .allocator = allocator,
            .io = io,
            .dir = dir,
            .leaf = leaf,
            .atomic = atomic,
            .archive = a,
            .replace = replace,
        };
    }

    pub fn deinit(self: *Writer) void {
        if (self.archive) |a| {
            _ = archive_write_close(a);
            _ = archive_write_free(a);
            self.archive = null;
        }
        if (!self.finished) {
            self.atomic.deinit(self.io);
        }
    }

    pub fn addBytes(self: *Writer, rel_path: []const u8, bytes: []const u8, cancel: ?*const std.atomic.Value(bool)) !void {
        try checkCancelled(cancel);
        const kind = classifyPath(rel_path) orelse return error.InvalidBackupEntryPath;
        if (bytes.len > maxBytesForKind(kind)) return error.BackupEntryTooLarge;
        if (self.entry_count >= max_entries) return error.BackupTooManyEntries;
        const next_total = std.math.add(u64, self.total_bytes, @intCast(bytes.len)) catch return error.BackupTooLarge;
        if (next_total > max_total_bytes) return error.BackupTooLarge;

        const a = self.archive orelse return error.ArchiveClosed;
        const zpath = try self.allocator.dupeSentinel(u8, rel_path, 0);
        defer self.allocator.free(zpath);

        const entry = archive_entry_new() orelse return error.OutOfMemory;
        defer archive_entry_free(entry);
        archive_entry_set_pathname(entry, zpath.ptr);
        archive_entry_set_size(entry, @intCast(bytes.len));
        archive_entry_set_filetype(entry, S_IFREG);
        archive_entry_set_perm(entry, 0o600);
        if (archive_write_header(a, entry) != ARCHIVE_OK) return error.ArchiveWriteFailed;

        var offset: usize = 0;
        while (offset < bytes.len) {
            try checkCancelled(cancel);
            const chunk_len = @min(@as(usize, 64 * 1024), bytes.len - offset);
            const written = archive_write_data(a, bytes[offset..].ptr, chunk_len);
            if (written <= 0) return error.ArchiveWriteFailed;
            offset += @intCast(written);
        }
        if (archive_write_finish_entry(a) != ARCHIVE_OK) return error.ArchiveWriteFailed;
        self.total_bytes = next_total;
        self.entry_count += 1;
    }

    pub fn commit(self: *Writer, cancel: ?*const std.atomic.Value(bool)) !void {
        try checkCancelled(cancel);
        const a = self.archive orelse return error.ArchiveClosed;
        if (archive_write_close(a) != ARCHIVE_OK) return error.ArchiveWriteFailed;
        _ = archive_write_free(a);
        self.archive = null;

        try self.atomic.file.sync(self.io);
        try checkCancelled(cancel);
        if (self.replace) {
            try self.atomic.replace(self.io);
        } else {
            self.atomic.link(self.io) catch |err| switch (err) {
                error.PathAlreadyExists => return error.ExportDestinationExists,
                else => return err,
            };
        }
        self.atomic.deinit(self.io);
        self.finished = true;
    }
};

pub const ExtractedFile = struct {
    rel_path: []u8,
    kind: EntryKind,
    size: u64,
    sha256: [64]u8,

    pub fn deinit(self: ExtractedFile, allocator: Allocator) void {
        allocator.free(self.rel_path);
    }
};

pub const ExtractResult = struct {
    files: []ExtractedFile,
    total_bytes: u64,

    pub fn deinit(self: ExtractResult, allocator: Allocator) void {
        for (self.files) |file| file.deinit(allocator);
        allocator.free(self.files);
    }
};

fn ensureParentDirs(io: std.Io, root: Dir, rel_path: []const u8) !void {
    const parent = std.fs.path.dirname(rel_path) orelse return;
    var current = try root.openDir(io, ".", .{ .follow_symlinks = false });
    defer current.close(io);
    var parts = std.mem.splitScalar(u8, parent, '/');
    while (parts.next()) |part| {
        if (part.len == 0) continue;
        current.createDir(io, part, private_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        const next = try current.openDir(io, part, .{ .follow_symlinks = false });
        current.close(io);
        current = next;
    }
}

/// Extracts a `.zwnotes` or `.zip` archive strictly into `staging_dir`.
/// Refuses encrypted entries, symlinks, hardlinks, traversal paths, unknown
/// entry types, duplicates, and entries exceeding size or count caps.
pub fn extractToStaging(
    allocator: Allocator,
    io: std.Io,
    archive_path: []const u8,
    staging_dir: Dir,
    cancel: ?*const std.atomic.Value(bool),
) !ExtractResult {
    if (!std.fs.path.isAbsolute(archive_path) or std.mem.findScalar(u8, archive_path, 0) != null) {
        return error.InvalidBackupPath;
    }
    try validateBackupExtension(std.fs.path.basename(archive_path));

    const zpath = try allocator.dupeSentinel(u8, archive_path, 0);
    defer allocator.free(zpath);

    const a = archive_read_new() orelse return error.ArchiveInitFailed;
    defer _ = archive_read_free(a);
    if (archive_read_support_format_zip(a) != ARCHIVE_OK) return error.ArchiveInitFailed;
    if (archive_read_support_filter_none(a) != ARCHIVE_OK) return error.ArchiveInitFailed;
    if (archive_read_open_filename(a, zpath.ptr, 64 * 1024) != ARCHIVE_OK) return error.InvalidBackupArchive;

    var files: std.ArrayList(ExtractedFile) = .empty;
    errdefer {
        for (files.items) |f| f.deinit(allocator);
        files.deinit(allocator);
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(allocator);

    var entry_count: usize = 0;
    var total_bytes: u64 = 0;
    var buf: [64 * 1024]u8 = undefined;

    while (true) {
        try checkCancelled(cancel);
        var entry_opt: ?*ArchiveEntry = null;
        const rc = archive_read_next_header(a, &entry_opt);
        if (rc == ARCHIVE_EOF) break;
        if (rc != ARCHIVE_OK) return error.InvalidBackupArchive;
        const entry = entry_opt orelse return error.InvalidBackupArchive;

        entry_count += 1;
        if (entry_count > max_entries) return error.BackupTooManyEntries;

        if (archive_entry_is_encrypted(entry) != 0) return error.EncryptedBackupUnsupported;
        if (archive_entry_hardlink(entry) != null or archive_entry_symlink_utf8(entry) != null) {
            return error.UnsafeBackupEntry;
        }
        const raw_name_ptr = archive_entry_pathname_utf8(entry) orelse return error.UnsafeBackupEntry;
        const raw_name = std.mem.span(raw_name_ptr);
        const ftype = archive_entry_filetype(entry) & S_IFMT;

        if (ftype == S_IFDIR) {
            if (!isAllowedArchiveDir(raw_name)) return error.UnsafeBackupEntry;
            continue;
        }
        if (ftype != S_IFREG) return error.UnsafeBackupEntry;

        const kind = classifyPath(raw_name) orelse return error.UnsafeBackupEntry;
        if (seen.contains(raw_name)) return error.DuplicateBackupEntry;

        const entry_limit = maxBytesForKind(kind);
        try ensureParentDirs(io, staging_dir, raw_name);

        var file = try staging_dir.createFile(io, raw_name, .{ .exclusive = true, .permissions = private_file });
        defer file.close(io);
        var write_buf: [8192]u8 = undefined;
        var file_writer = file.writer(io, &write_buf);
        var hasher = Sha256.init(.{});
        var file_bytes: u64 = 0;

        while (true) {
            try checkCancelled(cancel);
            const n = archive_read_data(a, &buf, buf.len);
            if (n == 0) break;
            if (n < 0) return error.InvalidBackupArchive;
            const chunk = buf[0..@intCast(n)];
            file_bytes = std.math.add(u64, file_bytes, @intCast(chunk.len)) catch return error.BackupTooLarge;
            if (file_bytes > entry_limit) return error.BackupEntryTooLarge;
            total_bytes = std.math.add(u64, total_bytes, @intCast(chunk.len)) catch return error.BackupTooLarge;
            if (total_bytes > max_total_bytes) return error.BackupTooLarge;
            hasher.update(chunk);
            try file_writer.interface.writeAll(chunk);
        }
        try file_writer.interface.flush();

        var digest: [Sha256.digest_length]u8 = undefined;
        hasher.final(&digest);
        const rel_copy = try allocator.dupe(u8, raw_name);
        errdefer allocator.free(rel_copy);
        try seen.put(allocator, rel_copy, {});
        try files.append(allocator, .{
            .rel_path = rel_copy,
            .kind = kind,
            .size = file_bytes,
            .sha256 = std.fmt.bytesToHex(digest, .lower),
        });
    }

    return .{
        .files = try files.toOwnedSlice(allocator),
        .total_bytes = total_bytes,
    };
}

test "backup archive classifies only strict whitelist paths" {
    try std.testing.expectEqual(EntryKind.manifest, classifyPath("manifest.json").?);
    try std.testing.expectEqual(EntryKind.scratchpad, classifyPath("scratchpad/state.json").?);
    const lib = "0123456789abcdef0123456789abcdef";
    const note = "fedcba9876543210fedcba9876543210";
    const img = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    try std.testing.expectEqual(EntryKind.library, classifyPath("libraries/" ++ lib ++ "/library.json").?);
    try std.testing.expectEqual(EntryKind.document, classifyPath("libraries/" ++ lib ++ "/documents/" ++ note ++ ".json").?);
    try std.testing.expectEqual(EntryKind.version, classifyPath("libraries/" ++ lib ++ "/versions/" ++ note ++ "/" ++ note ++ ".json").?);
    try std.testing.expectEqual(EntryKind.asset, classifyPath("libraries/" ++ lib ++ "/assets/" ++ img ++ ".png").?);

    // Reject traversal, absolute paths, backslashes, local-files, and uppercase hex.
    try std.testing.expect(classifyPath("../manifest.json") == null);
    try std.testing.expect(classifyPath("/manifest.json") == null);
    try std.testing.expect(classifyPath("libraries/../manifest.json") == null);
    try std.testing.expect(classifyPath("libraries\\" ++ lib ++ "\\library.json") == null);
    try std.testing.expect(classifyPath("local-files.json") == null);
    try std.testing.expect(classifyPath("notes/local-files.json") == null);
    try std.testing.expect(classifyPath("libraries/0123456789ABCDEF0123456789abcdef/library.json") == null);
    try std.testing.expect(classifyPath("libraries/" ++ lib ++ "/assets/bad.png") == null);
}

test "backup archive writes and extracts valid zip round-trip" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var writer = try Writer.init(a, io, tmp.dir, "backup.zwnotes", true);
    defer writer.deinit();
    try writer.addBytes("manifest.json", "{\"schema_version\":1}", null);
    const lib = "0123456789abcdef0123456789abcdef";
    try writer.addBytes("libraries/" ++ lib ++ "/library.json", "{\"ok\":true}", null);
    try writer.commit(null);

    const abs = try tmp.dir.realPathFileAlloc(io, "backup.zwnotes", a);
    defer a.free(abs);
    try tmp.dir.createDir(io, "staging", private_dir);
    var staging = try tmp.dir.openDir(io, "staging", .{ .follow_symlinks = false });
    defer staging.close(io);

    const result = try extractToStaging(a, io, abs, staging, null);
    defer result.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), result.files.len);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("{\"schema_version\":1}", try staging.readFile(io, "manifest.json", &buf));
}
