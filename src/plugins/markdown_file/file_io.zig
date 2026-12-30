//! Pure-Zig disk I/O for external Markdown files: atomic save, SHA-256 + stat
//! external modification detection, and symlink-safe relative image serving.
const std = @import("std");
const Dir = std.Io.Dir;
const File = std.Io.File;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const max_markdown_bytes: usize = 16 * 1024 * 1024;
pub const max_image_bytes: usize = 20 * 1024 * 1024;

pub const FileStamp = struct {
    size: u64,
    mtime_ns: i96,
    inode: u64,
    sha256: [32]u8,
};

pub const LoadedFile = struct {
    body: []u8,
    stamp: FileStamp,
    read_only: bool,
    permissions: File.Permissions,
};

pub const ImageData = struct {
    bytes: []u8,
    mime: [:0]const u8,
};

fn computeSha256(bytes: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    return digest;
}

fn readFileBounded(io: std.Io, allocator: std.mem.Allocator, file: File, limit: usize) ![]u8 {
    var buffer: [8192]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const bytes = reader.interface.allocRemaining(allocator, .limited(limit + 1)) catch |err| switch (err) {
        error.StreamTooLong => return error.FileTooLarge,
        error.ReadFailed => return reader.err orelse err,
        else => return err,
    };
    errdefer allocator.free(bytes);
    if (bytes.len > limit) return error.FileTooLarge;
    return bytes;
}

fn splitParentAndName(abs_path: []const u8) !struct { parent: []const u8, name: []const u8 } {
    if (abs_path.len == 0 or abs_path[0] != '/') return error.InvalidMarkdownPath;
    if (std.mem.indexOfScalar(u8, abs_path, 0) != null) return error.InvalidMarkdownPath;
    const name = std.fs.path.basename(abs_path);
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
        return error.InvalidMarkdownPath;
    }
    const parent = std.fs.path.dirname(abs_path) orelse "/";
    return .{ .parent = parent, .name = name };
}

fn isReadOnlyFile(io: std.Io, parent: Dir, parent_path: []const u8, name: []const u8) bool {
    var path_z: [std.Io.Dir.max_path_bytes + 1]u8 = undefined;
    if (parent_path.len == 0 or parent_path.len >= path_z.len) return true;
    @memcpy(path_z[0..parent_path.len], parent_path);
    path_z[parent_path.len] = 0;
    // Atomic save creates a sibling temp file and renames it into `parent_path`.
    if (std.c.access(@ptrCast(&path_z), std.c.W_OK) != 0) return true;
    const file = parent.openFile(io, name, .{ .mode = .read_write, .allow_directory = false }) catch return true;
    file.close(io);
    return false;
}

pub fn loadFile(io: std.Io, allocator: std.mem.Allocator, abs_path: []const u8) !LoadedFile {
    const parts = try splitParentAndName(abs_path);
    var parent = try Dir.openDirAbsolute(io, parts.parent, .{});
    defer parent.close(io);
    var name_z: [std.Io.Dir.max_path_bytes + 1]u8 = undefined;
    if (parts.name.len >= name_z.len) return error.InvalidMarkdownPath;
    @memcpy(name_z[0..parts.name.len], parts.name);
    name_z[parts.name.len] = 0;
    // O_NONBLOCK prevents FIFOs/devices from blocking the UI main thread in open().
    const raw_fd = while (true) {
        const fd = std.c.openat(parent.handle, @ptrCast(&name_z), .{
            .ACCMODE = .RDONLY,
            .NONBLOCK = true,
            .CLOEXEC = true,
            .NOCTTY = true,
        });
        switch (std.c.errno(fd)) {
            .SUCCESS => break fd,
            .INTR => continue,
            .NOENT => return error.FileNotFound,
            .ACCES, .PERM => return error.AccessDenied,
            .ISDIR => return error.IsDir,
            else => return error.Unexpected,
        }
    };
    const file: File = .{ .handle = raw_fd, .flags = .{ .nonblocking = true } };
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) return error.NotRegularFile;
    if (stat.size > max_markdown_bytes) return error.FileTooLarge;
    const body = try readFileBounded(io, allocator, file, max_markdown_bytes);
    errdefer allocator.free(body);
    if (!std.unicode.utf8ValidateSlice(body)) return error.InvalidUtf8;
    const read_only = isReadOnlyFile(io, parent, parts.parent, parts.name);
    return .{
        .body = body,
        .stamp = .{
            .size = stat.size,
            .mtime_ns = stat.mtime.nanoseconds,
            .inode = stat.inode,
            .sha256 = computeSha256(body),
        },
        .read_only = read_only,
        .permissions = stat.permissions,
    };
}

/// Returns true if the file on disk has diverged in content (or vanished) since `expected`.
/// A pure metadata touch with identical content returns false to avoid false conflict banners.
pub fn checkExternalChange(io: std.Io, allocator: std.mem.Allocator, abs_path: []const u8, expected: FileStamp) !bool {
    const parts = try splitParentAndName(abs_path);
    var parent = Dir.openDirAbsolute(io, parts.parent, .{}) catch |err| switch (err) {
        error.FileNotFound => return true,
        else => return err,
    };
    defer parent.close(io);
    const stat = parent.statFile(io, parts.name, .{ .follow_symlinks = true }) catch |err| switch (err) {
        error.FileNotFound => return true,
        else => return err,
    };
    if (stat.kind != .file) return true;
    if (stat.size == expected.size and
        stat.mtime.nanoseconds == expected.mtime_ns and
        stat.inode == expected.inode)
    {
        return false;
    }
    if (stat.size != expected.size) return true;
    const file = parent.openFile(io, parts.name, .{ .allow_directory = false }) catch |err| switch (err) {
        error.FileNotFound => return true,
        else => return err,
    };
    defer file.close(io);
    const bytes = try readFileBounded(io, allocator, file, max_markdown_bytes);
    defer allocator.free(bytes);
    return !std.mem.eql(u8, &computeSha256(bytes), &expected.sha256);
}

pub fn saveFileAtomic(
    io: std.Io,
    allocator: std.mem.Allocator,
    abs_path: []const u8,
    body: []const u8,
    expected: FileStamp,
    force: bool,
) !FileStamp {
    if (body.len > max_markdown_bytes) return error.FileTooLarge;
    if (!std.unicode.utf8ValidateSlice(body)) return error.InvalidUtf8;
    const parts = try splitParentAndName(abs_path);
    if (!force) {
        const changed = try checkExternalChange(io, allocator, abs_path, expected);
        if (changed) return error.ExternalConflict;
    }
    var parent = try Dir.openDirAbsolute(io, parts.parent, .{});
    defer parent.close(io);
    const perms: File.Permissions = if (parent.statFile(io, parts.name, .{ .follow_symlinks = true })) |info|
        info.permissions
    else |_|
        @fromBackingInt(0o644);
    var atomic = try parent.createFileAtomic(io, parts.name, .{ .replace = true, .permissions = perms });
    defer atomic.deinit(io);
    var buffer: [8192]u8 = undefined;
    var writer = atomic.file.writer(io, &buffer);
    try writer.interface.writeAll(body);
    try writer.interface.flush();
    try atomic.file.sync(io);
    // Stat the written fd BEFORE atomic rename so a concurrent external edit
    // after replace() cannot pair external metadata with our SHA-256.
    const after = try atomic.file.stat(io);
    try atomic.replace(io);
    return .{
        .size = after.size,
        .mtime_ns = after.mtime.nanoseconds,
        .inode = after.inode,
        .sha256 = computeSha256(body),
    };
}

fn hexDigit(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn decodeRelativePath(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    const q = std.mem.indexOfScalar(u8, raw, '?') orelse raw.len;
    const f = std.mem.indexOfScalar(u8, raw, '#') orelse raw.len;
    const trimmed = raw[0..@min(q, f)];
    if (trimmed.len == 0) return error.InvalidImagePath;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < trimmed.len) : (i += 1) {
        if (trimmed[i] == '%') {
            if (i + 2 >= trimmed.len) return error.InvalidImagePath;
            const hi = hexDigit(trimmed[i + 1]) orelse return error.InvalidImagePath;
            const lo = hexDigit(trimmed[i + 2]) orelse return error.InvalidImagePath;
            try out.append(allocator, (hi << 4) | lo);
            i += 2;
        } else {
            try out.append(allocator, trimmed[i]);
        }
    }
    const decoded = try out.toOwnedSlice(allocator);
    errdefer allocator.free(decoded);
    if (decoded.len == 0 or decoded[0] == '/') return error.InvalidImagePath;
    if (std.mem.indexOfScalar(u8, decoded, 0) != null) return error.InvalidImagePath;
    if (std.mem.indexOfScalar(u8, decoded, '\\') != null) return error.InvalidImagePath;
    if (std.mem.indexOfScalar(u8, decoded, ':') != null) return error.InvalidImagePath;
    var parts = std.mem.tokenizeScalar(u8, decoded, '/');
    var saw_segment = false;
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return error.PathTraversal;
        if (std.mem.eql(u8, part, ".")) continue;
        saw_segment = true;
    }
    if (!saw_segment) return error.InvalidImagePath;
    return decoded;
}

fn sniffBinaryImageMime(bytes: []const u8) ?[:0]const u8 {
    if (bytes.len >= 8 and std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) return "image/png";
    if (bytes.len >= 3 and bytes[0] == 0xFF and bytes[1] == 0xD8 and bytes[2] == 0xFF) return "image/jpeg";
    if (bytes.len >= 6 and (std.mem.eql(u8, bytes[0..6], "GIF87a") or std.mem.eql(u8, bytes[0..6], "GIF89a"))) return "image/gif";
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return "image/webp";
    return null;
}

fn containsAsciiInsensitive(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn isAllowedNamespaceHttp(bytes: []const u8, pos: usize) bool {
    if (pos == 0) return false;
    const quote = bytes[pos - 1];
    if (quote != '"' and quote != '\'') return false;
    const allowed_uris = [_][]const u8{
        "http://www.w3.org/2000/svg",
        "http://www.w3.org/1999/xlink",
    };
    const matched = for (allowed_uris) |uri| {
        if (pos + uri.len < bytes.len and
            std.mem.eql(u8, bytes[pos .. pos + uri.len], uri) and
            bytes[pos + uri.len] == quote)
        {
            break true;
        }
    } else false;
    if (!matched) return false;

    var k = pos - 1;
    while (k > 0 and (bytes[k - 1] == ' ' or bytes[k - 1] == '\t' or bytes[k - 1] == '\r' or bytes[k - 1] == '\n')) : (k -= 1) {}
    if (k == 0 or bytes[k - 1] != '=') return false;
    k -= 1;
    while (k > 0 and (bytes[k - 1] == ' ' or bytes[k - 1] == '\t' or bytes[k - 1] == '\r' or bytes[k - 1] == '\n')) : (k -= 1) {}
    const name_end = k;
    while (k > 0) : (k -= 1) {
        const ch = bytes[k - 1];
        if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.' or ch == ':') continue;
        break;
    }
    if (k == name_end) return false;
    if (k > 0) {
        const prev = bytes[k - 1];
        if (prev != ' ' and prev != '\t' and prev != '\r' and prev != '\n' and prev != '/') return false;
    }
    const attr = bytes[k..name_end];
    return std.mem.eql(u8, attr, "xmlns") or (attr.len > 6 and std.mem.startsWith(u8, attr, "xmlns:"));
}

fn containsDisallowedHttp(bytes: []const u8) bool {
    var i: usize = 0;
    while (i + 7 <= bytes.len) : (i += 1) {
        if (i + 8 <= bytes.len and std.ascii.eqlIgnoreCase(bytes[i .. i + 8], "https://")) return true;
        if (std.ascii.eqlIgnoreCase(bytes[i .. i + 7], "http://")) {
            if (!isAllowedNamespaceHttp(bytes, i)) return true;
        }
    }
    return false;
}

fn isSafeSvg(bytes: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(bytes)) return false;
    if (!containsAsciiInsensitive(bytes, "<svg")) return false;
    const blocked = [_][]const u8{
        "<!doctype",
        "<!entity",
        "<script",
        ":script",
        "<foreignobject",
        ":foreignobject",
        "<animate",
        "<set",
        "<use",
        "javascript:",
        "vbscript:",
        "data:",
        "@import",
    };
    for (blocked) |needle| {
        if (containsAsciiInsensitive(bytes, needle)) return false;
    }
    if (containsDisallowedHttp(bytes)) return false;
    // Reject inline event-handler attributes such as onload=, onclick=, onerror=.
    var i: usize = 0;
    while (i + 3 < bytes.len) : (i += 1) {
        const ch = bytes[i];
        if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n' or ch == '/' or ch == '"' or ch == '\'') {
            if (i + 3 < bytes.len and
                std.ascii.toLower(bytes[i + 1]) == 'o' and
                std.ascii.toLower(bytes[i + 2]) == 'n')
            {
                var j = i + 3;
                var letters: usize = 0;
                while (j < bytes.len and std.ascii.isAlphabetic(bytes[j])) : (j += 1) {
                    letters += 1;
                }
                while (j < bytes.len and (bytes[j] == ' ' or bytes[j] == '\t' or bytes[j] == '\r' or bytes[j] == '\n')) : (j += 1) {}
                if (letters >= 2 and j < bytes.len and bytes[j] == '=') return false;
            }
        }
    }
    return true;
}

/// Reads an image located safely beneath `md_dir_path`, rejecting traversal,
/// symlinks in any path component beneath `md_dir_path`, unknown binary formats,
/// and unsafe SVGs.
pub fn readRelativeImage(io: std.Io, allocator: std.mem.Allocator, md_dir_path: []const u8, raw_rel_path: []const u8) !ImageData {
    const clean_rel = try decodeRelativePath(allocator, raw_rel_path);
    defer allocator.free(clean_rel);

    var segments: std.ArrayList([]const u8) = .empty;
    defer segments.deinit(allocator);
    var it = std.mem.tokenizeScalar(u8, clean_rel, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".")) continue;
        try segments.append(allocator, seg);
    }
    if (segments.items.len == 0) return error.InvalidImagePath;

    // Follow symlinks on the user-opened directory root itself (e.g. /tmp -> /private/tmp),
    // while strictly disallowing symlinks for every relative component beneath it.
    var current = try Dir.openDirAbsolute(io, md_dir_path, .{ .follow_symlinks = true });
    defer current.close(io);
    for (segments.items[0 .. segments.items.len - 1]) |dir_seg| {
        const stat = try current.statFile(io, dir_seg, .{ .follow_symlinks = false });
        if (stat.kind != .directory) return error.UnsafeSymlink;
        const next = try current.openDir(io, dir_seg, .{ .follow_symlinks = false });
        current.close(io);
        current = next;
    }

    const leaf = segments.items[segments.items.len - 1];
    const stat = try current.statFile(io, leaf, .{ .follow_symlinks = false });
    if (stat.kind != .file) return error.UnsafeSymlink;
    if (stat.size == 0 or stat.size > max_image_bytes) return error.FileTooLarge;
    const file = try current.openFile(io, leaf, .{ .allow_directory = false, .follow_symlinks = false });
    defer file.close(io);
    const bytes = try readFileBounded(io, allocator, file, max_image_bytes);
    errdefer allocator.free(bytes);

    if (sniffBinaryImageMime(bytes)) |mime| {
        return .{ .bytes = bytes, .mime = mime };
    }
    const ext = std.fs.path.extension(leaf);
    if (std.ascii.eqlIgnoreCase(ext, ".svg") and isSafeSvg(bytes)) {
        return .{ .bytes = bytes, .mime = "image/svg+xml" };
    }
    return error.UnsupportedImageFormat;
}

test "loadFile, checkExternalChange, and saveFileAtomic detect conflicts and preserve content" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "doc.md", .data = "# v1\nhello\n" });
    const path = try tmp.dir.realPathFileAlloc(io, "doc.md", a);
    defer a.free(path);

    const loaded = try loadFile(io, a, path);
    defer a.free(loaded.body);
    try std.testing.expectEqualStrings("# v1\nhello\n", loaded.body);
    try std.testing.expect(!loaded.read_only);
    try std.testing.expect(!(try checkExternalChange(io, a, path, loaded.stamp)));

    const stamp2 = try saveFileAtomic(io, a, path, "# v2\nworld\n", loaded.stamp, false);
    try std.testing.expect(!std.mem.eql(u8, &stamp2.sha256, &loaded.stamp.sha256));

    // Simulate external overwrite.
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.md", .data = "# external\n" });
    try std.testing.expect(try checkExternalChange(io, a, path, stamp2));
    try std.testing.expectError(error.ExternalConflict, saveFileAtomic(io, a, path, "# stale\n", stamp2, false));

    // Forced overwrite succeeds and updates stamp.
    const stamp3 = try saveFileAtomic(io, a, path, "# forced\n", stamp2, true);
    try std.testing.expect(!(try checkExternalChange(io, a, path, stamp3)));
    const reloaded = try loadFile(io, a, path);
    defer a.free(reloaded.body);
    try std.testing.expectEqualStrings("# forced\n", reloaded.body);
}

test "readRelativeImage serves safe PNG/SVG and rejects traversal, symlinks, and unsafe SVG" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDir(io, "images", .default_dir);
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR";
    try tmp.dir.writeFile(io, .{ .sub_path = "images/ok.png", .data = png });
    try tmp.dir.writeFile(io, .{ .sub_path = "images/safe.svg", .data = "<svg xmlns=\"http://www.w3.org/2000/svg\"></svg>" });
    try tmp.dir.writeFile(io, .{ .sub_path = "images/bad.svg", .data = "<svg onload=\"alert(1)\"></svg>" });
    try tmp.dir.writeFile(io, .{ .sub_path = "images/script.svg", .data = "<svg><script>alert(1)</script></svg>" });
    try tmp.dir.writeFile(io, .{ .sub_path = "secret.png", .data = png });
    try tmp.dir.symLink(io, "../secret.png", "images/link.png", .{});
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root_path);

    const ok_png = try readRelativeImage(io, a, root_path, "./images/ok.png?v=1");
    defer a.free(ok_png.bytes);
    try std.testing.expectEqualStrings("image/png", ok_png.mime);

    const ok_svg = try readRelativeImage(io, a, root_path, "images/safe.svg");
    defer a.free(ok_svg.bytes);
    try std.testing.expectEqualStrings("image/svg+xml", ok_svg.mime);

    try std.testing.expectError(error.PathTraversal, readRelativeImage(io, a, root_path, "../secret.png"));
    try std.testing.expectError(error.InvalidImagePath, readRelativeImage(io, a, root_path, "/etc/passwd"));
    try std.testing.expectError(error.InvalidImagePath, readRelativeImage(io, a, root_path, "https://example.com/a.png"));
    try std.testing.expectError(error.UnsafeSymlink, readRelativeImage(io, a, root_path, "images/link.png"));
    try std.testing.expectError(error.UnsupportedImageFormat, readRelativeImage(io, a, root_path, "images/bad.svg"));
    try std.testing.expectError(error.UnsupportedImageFormat, readRelativeImage(io, a, root_path, "images/script.svg"));

    // Reject namespaced script, newline before '=', and DOCTYPE/ENTITY SVGs.
    try tmp.dir.writeFile(io, .{ .sub_path = "images/ns_script.svg", .data = "<svg xmlns:x=\"http://www.w3.org/2000/svg\"><x:script>alert(1)</x:script></svg>" });
    try tmp.dir.writeFile(io, .{ .sub_path = "images/nl_event.svg", .data = "<svg onload\n=\"alert(1)\"></svg>" });
    try tmp.dir.writeFile(io, .{ .sub_path = "images/entity.svg", .data = "<!DOCTYPE svg [<!ENTITY a \"b\">]><svg></svg>" });
    try std.testing.expectError(error.UnsupportedImageFormat, readRelativeImage(io, a, root_path, "images/ns_script.svg"));
    try std.testing.expectError(error.UnsupportedImageFormat, readRelativeImage(io, a, root_path, "images/nl_event.svg"));
    try std.testing.expectError(error.UnsupportedImageFormat, readRelativeImage(io, a, root_path, "images/entity.svg"));

    // Allow standard XML namespaces (including single-quoted xlink), while still rejecting external HTTP(S) URLs.
    try tmp.dir.writeFile(io, .{ .sub_path = "images/safe_ns.svg", .data = "<svg xmlns='http://www.w3.org/2000/svg' xmlns:xlink=\"http://www.w3.org/1999/xlink\"></svg>" });
    const ok_ns_svg = try readRelativeImage(io, a, root_path, "images/safe_ns.svg");
    defer a.free(ok_ns_svg.bytes);
    try std.testing.expectEqualStrings("image/svg+xml", ok_ns_svg.mime);

    try tmp.dir.writeFile(io, .{ .sub_path = "images/ext_http.svg", .data = "<svg xmlns=\"http://www.w3.org/2000/svg\"><image href=\"http://evil.example/a.png\"/></svg>" });
    try tmp.dir.writeFile(io, .{ .sub_path = "images/ext_href_ns.svg", .data = "<svg xmlns=\"http://www.w3.org/2000/svg\"><image href=\"http://www.w3.org/2000/svg\"/></svg>" });
    try tmp.dir.writeFile(io, .{ .sub_path = "images/ext_ns_suffix.svg", .data = "<svg xmlns=\"http://www.w3.org/2000/svg/evil\"></svg>" });
    try std.testing.expectError(error.UnsupportedImageFormat, readRelativeImage(io, a, root_path, "images/ext_http.svg"));
    try std.testing.expectError(error.UnsupportedImageFormat, readRelativeImage(io, a, root_path, "images/ext_href_ns.svg"));
    try std.testing.expectError(error.UnsupportedImageFormat, readRelativeImage(io, a, root_path, "images/ext_ns_suffix.svg"));

    // Symlinked root dir itself (like /tmp -> /private/tmp) must still serve safe images.
    try tmp.dir.symLink(io, root_path, "root_alias", .{ .is_directory = true });
    const alias_path = try std.fmt.allocPrint(a, "{s}/root_alias", .{root_path});
    defer a.free(alias_path);
    const via_alias = try readRelativeImage(io, a, alias_path, "images/ok.png");
    defer a.free(via_alias.bytes);
    try std.testing.expectEqualStrings("image/png", via_alias.mime);
}

test "loadFile rejects FIFO without blocking" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir_path);
    const fifo_path = try std.fmt.allocPrint(a, "{s}/pipe.md", .{dir_path});
    defer a.free(fifo_path);
    const fifo_z = try a.dupeSentinel(u8, fifo_path, 0);
    defer a.free(fifo_z);
    const c_mkfifo = struct {
        extern "c" fn mkfifo([*:0]const u8, std.c.mode_t) c_int;
    }.mkfifo;
    if (c_mkfifo(fifo_z.ptr, 0o600) != 0) return error.SkipZigTest;
    try std.testing.expectError(error.NotRegularFile, loadFile(io, a, fifo_path));
}
