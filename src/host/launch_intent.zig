//! Pure-Zig classification and parsing for macOS LaunchServices, NSServices,
//! `zerowork://` URLs, and CLI launch arguments. No AppKit dependencies.
const std = @import("std");

pub const max_scratchpad_slots: u8 = 5;

pub const LaunchIntent = union(enum) {
    open_terminal_dir: []u8,
    open_markdown_file: []u8,
    open_scratchpad: ?u8,
    clip_to_scratchpad: []u8,
    unsupported_file: []u8,

    pub fn deinit(self: LaunchIntent, allocator: std.mem.Allocator) void {
        switch (self) {
            .open_terminal_dir,
            .open_markdown_file,
            .clip_to_scratchpad,
            .unsupported_file,
            => |bytes| allocator.free(bytes),
            .open_scratchpad => {},
        }
    }
};

pub fn deinitList(allocator: std.mem.Allocator, list: *std.ArrayList(LaunchIntent)) void {
    for (list.items) |intent| intent.deinit(allocator);
    list.deinit(allocator);
}

pub fn isMarkdownExtension(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    if (ext.len < 2 or ext[0] != '.') return false;
    const bare = ext[1..];
    inline for (.{ "md", "markdown", "mdown", "mkd", "mkdn" }) |candidate| {
        if (std.ascii.eqlIgnoreCase(bare, candidate)) return true;
    }
    return false;
}

pub fn classifyPath(allocator: std.mem.Allocator, io: std.Io, raw_path: []const u8) !LaunchIntent {
    if (raw_path.len == 0 or std.mem.indexOfScalar(u8, raw_path, 0) != null) return error.InvalidPath;
    const cwd = std.Io.Dir.cwd();
    const real = try cwd.realPathFileAlloc(io, raw_path, allocator);
    defer allocator.free(real);
    const stat = try cwd.statFile(io, real, .{ .follow_symlinks = true });
    const owned = try allocator.dupe(u8, real);
    errdefer allocator.free(owned);
    return switch (stat.kind) {
        .directory => .{ .open_terminal_dir = owned },
        .file => if (isMarkdownExtension(owned))
            .{ .open_markdown_file = owned }
        else
            .{ .unsupported_file = owned },
        else => .{ .unsupported_file = owned },
    };
}

fn hexValue(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

fn percentDecodeAlloc(allocator: std.mem.Allocator, raw: []const u8, plus_as_space: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        const ch = raw[i];
        if (ch == '+') {
            try out.append(allocator, if (plus_as_space) ' ' else '+');
        } else if (ch == '%') {
            if (i + 2 >= raw.len) return error.InvalidPercentEncoding;
            const hi = hexValue(raw[i + 1]) orelse return error.InvalidPercentEncoding;
            const lo = hexValue(raw[i + 2]) orelse return error.InvalidPercentEncoding;
            try out.append(allocator, (hi << 4) | lo);
            i += 2;
        } else {
            try out.append(allocator, ch);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn validateAbsoluteSafePath(path: []const u8) !void {
    if (path.len == 0 or path[0] != '/') return error.InvalidPath;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return error.PathTraversal;
    }
}

/// Parses `zerowork://` URLs:
/// - `zerowork://open?cwd=<abs-path>`
/// - `zerowork://open?file=<abs-path>`
/// - `zerowork://scratchpad` / `zerowork://scratchpad?slot=<0..4>`
/// Returns `null` for `zerowork://note/...` (reserved for internal note citations).
pub fn parseZeroWorkUrl(allocator: std.mem.Allocator, raw_url: []const u8) !?LaunchIntent {
    const scheme = "zerowork://";
    if (raw_url.len < scheme.len) return error.InvalidUrl;
    if (!std.ascii.eqlIgnoreCase(raw_url[0..scheme.len], scheme)) return error.InvalidUrl;
    const rest = raw_url[scheme.len..];
    const query_sep = std.mem.indexOfScalar(u8, rest, '?');
    const path_and_host = if (query_sep) |idx| rest[0..idx] else rest;
    const query = if (query_sep) |idx| rest[idx + 1 ..] else "";
    // Strip optional fragment.
    const clean_query = if (std.mem.indexOfScalar(u8, query, '#')) |idx| query[0..idx] else query;
    const clean_head = if (std.mem.indexOfScalar(u8, path_and_host, '#')) |idx| path_and_host[0..idx] else path_and_host;
    const host = if (std.mem.indexOfScalar(u8, clean_head, '/')) |idx| clean_head[0..idx] else clean_head;

    if (std.ascii.eqlIgnoreCase(host, "note")) return null;

    if (std.ascii.eqlIgnoreCase(host, "scratchpad")) {
        var slot: ?u8 = null;
        var pairs = std.mem.tokenizeScalar(u8, clean_query, '&');
        while (pairs.next()) |pair| {
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
            const key = pair[0..eq];
            const val = pair[eq + 1 ..];
            if (std.mem.eql(u8, key, "slot")) {
                const parsed = std.fmt.parseInt(u8, val, 10) catch return error.InvalidSlot;
                if (parsed >= max_scratchpad_slots) return error.InvalidSlot;
                slot = parsed;
            }
        }
        return .{ .open_scratchpad = slot };
    }

    if (std.ascii.eqlIgnoreCase(host, "open")) {
        var pairs = std.mem.tokenizeScalar(u8, clean_query, '&');
        while (pairs.next()) |pair| {
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
            const key = pair[0..eq];
            const val = pair[eq + 1 ..];
            if (std.mem.eql(u8, key, "cwd")) {
                const decoded = try percentDecodeAlloc(allocator, val, true);
                errdefer allocator.free(decoded);
                try validateAbsoluteSafePath(decoded);
                return .{ .open_terminal_dir = decoded };
            }
            if (std.mem.eql(u8, key, "file")) {
                const decoded = try percentDecodeAlloc(allocator, val, true);
                errdefer allocator.free(decoded);
                try validateAbsoluteSafePath(decoded);
                if (isMarkdownExtension(decoded)) {
                    return .{ .open_markdown_file = decoded };
                }
                return .{ .unsupported_file = decoded };
            }
        }
        return error.MissingOpenTarget;
    }

    return error.UnknownUrlHost;
}

pub fn parseCliArgs(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !std.ArrayList(LaunchIntent) {
    var result: std.ArrayList(LaunchIntent) = .empty;
    errdefer deinitList(allocator, &result);
    if (args.len <= 1) return result;
    for (args[1..]) |arg| {
        if (arg.len == 0) continue;
        if (std.mem.startsWith(u8, arg, "-psn_")) continue;
        if (std.mem.eql(u8, arg, "--scratchpad")) {
            try result.append(allocator, .{ .open_scratchpad = null });
            continue;
        }
        if (arg.len >= "zerowork://".len and std.ascii.eqlIgnoreCase(arg[0.."zerowork://".len], "zerowork://")) {
            if (parseZeroWorkUrl(allocator, arg) catch null) |intent| {
                try result.append(allocator, intent);
            }
            continue;
        }
        const intent = classifyPath(allocator, io, arg) catch continue;
        try result.append(allocator, intent);
    }
    return result;
}

test "isMarkdownExtension matches supported extensions case-insensitively" {
    try std.testing.expect(isMarkdownExtension("/tmp/README.md"));
    try std.testing.expect(isMarkdownExtension("/tmp/notes.MARKDOWN"));
    try std.testing.expect(isMarkdownExtension("/tmp/doc.Mdown"));
    try std.testing.expect(isMarkdownExtension("/tmp/a.mkd"));
    try std.testing.expect(isMarkdownExtension("/tmp/b.mkdn"));
    try std.testing.expect(!isMarkdownExtension("/tmp/a.txt"));
    try std.testing.expect(!isMarkdownExtension("/tmp/md"));
    try std.testing.expect(!isMarkdownExtension("/tmp/.md"));
    try std.testing.expect(!isMarkdownExtension("/tmp/file.json"));
}

test "classifyPath resolves directories, markdown files, unsupported files, and symlinks" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDir(io, "proj", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/README.md", .data = "# hello" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/data.json", .data = "{}" });
    try tmp.dir.symLink(io, "proj", "proj-link", .{ .is_directory = true });

    const proj_path = try tmp.dir.realPathFileAlloc(io, "proj", a);
    defer a.free(proj_path);
    const md_path = try tmp.dir.realPathFileAlloc(io, "proj/README.md", a);
    defer a.free(md_path);
    const json_path = try tmp.dir.realPathFileAlloc(io, "proj/data.json", a);
    defer a.free(json_path);
    const link_path = try tmp.dir.realPathFileAlloc(io, "proj-link", a);
    defer a.free(link_path);

    const dir_intent = try classifyPath(a, io, link_path);
    defer dir_intent.deinit(a);
    try std.testing.expectEqualStrings(proj_path, dir_intent.open_terminal_dir);

    const md_intent = try classifyPath(a, io, md_path);
    defer md_intent.deinit(a);
    try std.testing.expectEqualStrings(md_path, md_intent.open_markdown_file);

    const other_intent = try classifyPath(a, io, json_path);
    defer other_intent.deinit(a);
    try std.testing.expectEqualStrings(json_path, other_intent.unsupported_file);

    try std.testing.expectError(error.InvalidPath, classifyPath(a, io, ""));
    try std.testing.expectError(error.InvalidPath, classifyPath(a, io, "/tmp/bad\x00name"));
}

test "parseZeroWorkUrl handles open cwd, open file, scratchpad, note reservation, and traversal rejection" {
    const a = std.testing.allocator;

    const cwd_intent = (try parseZeroWorkUrl(a, "zerowork://open?cwd=%2FUsers%2Fdemo%2FMy%20Project")).?;
    defer cwd_intent.deinit(a);
    try std.testing.expectEqualStrings("/Users/demo/My Project", cwd_intent.open_terminal_dir);

    const file_intent = (try parseZeroWorkUrl(a, "zerowork://open?file=%2Ftmp%2Fguide.MD")).?;
    defer file_intent.deinit(a);
    try std.testing.expectEqualStrings("/tmp/guide.MD", file_intent.open_markdown_file);

    const unsup_intent = (try parseZeroWorkUrl(a, "zerowork://open?file=%2Ftmp%2Farchive.zip")).?;
    defer unsup_intent.deinit(a);
    try std.testing.expectEqualStrings("/tmp/archive.zip", unsup_intent.unsupported_file);

    const sp_default = (try parseZeroWorkUrl(a, "zerowork://scratchpad")).?;
    defer sp_default.deinit(a);
    try std.testing.expectEqual(@as(?u8, null), sp_default.open_scratchpad);

    const sp_slot = (try parseZeroWorkUrl(a, "zerowork://scratchpad?slot=3")).?;
    defer sp_slot.deinit(a);
    try std.testing.expectEqual(@as(?u8, 3), sp_slot.open_scratchpad);

    try std.testing.expectEqual(@as(?LaunchIntent, null), try parseZeroWorkUrl(a, "zerowork://note/lib1/note1"));
    try std.testing.expectError(error.PathTraversal, parseZeroWorkUrl(a, "zerowork://open?cwd=%2Ftmp%2F..%2Fetc"));
    try std.testing.expectError(error.InvalidPath, parseZeroWorkUrl(a, "zerowork://open?cwd=relative/path"));
    try std.testing.expectError(error.InvalidSlot, parseZeroWorkUrl(a, "zerowork://scratchpad?slot=9"));
    try std.testing.expectError(error.UnknownUrlHost, parseZeroWorkUrl(a, "zerowork://unknown"));
}

test "parseCliArgs skips LaunchServices psn and parses mixed intents" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "note.md", .data = "hi" });
    const md_path = try tmp.dir.realPathFileAlloc(io, "note.md", a);
    defer a.free(md_path);

    const args = [_][]const u8{
        "/Applications/ZeroWork.app/Contents/MacOS/ZeroWork",
        "-psn_0_123456",
        "--scratchpad",
        "zerowork://note/a/b",
        "zerowork://scratchpad?slot=1",
        md_path,
    };
    var list = try parseCliArgs(a, io, &args);
    defer deinitList(a, &list);
    try std.testing.expectEqual(@as(usize, 3), list.items.len);
    try std.testing.expectEqual(@as(?u8, null), list.items[0].open_scratchpad);
    try std.testing.expectEqual(@as(?u8, 1), list.items[1].open_scratchpad);
    try std.testing.expectEqualStrings(md_path, list.items[2].open_markdown_file);
}
