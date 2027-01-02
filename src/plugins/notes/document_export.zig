//! Note export requests outlive the save sheet, never a borrowed editor buffer.
const std = @import("std");
const asset = @import("assets.zig");
const ImageReference = @import("../../ai/image_attachments.zig").ContentRef;
const html = @import("html_export.zig");
const pdf = @import("pdf_export.zig");
const output = @import("export_file.zig");
pub const Format = output.Format;
const model = @import("model.zig");
const local_files = @import("local_files.zig");
const md_file_io = @import("../markdown_file/file_io.zig");
const Store = @import("store.zig").Store;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

pub const Snapshot = struct {
    a: Allocator,
    key: model.NoteKey,
    title: []u8,
    body: []u8,
    heading_numbering: bool = false,

    pub fn init(a: Allocator, key: model.NoteKey, title: []const u8, body: []const u8) !Snapshot {
        if (body.len > @import("store.zig").max_note_bytes) return error.RecordTooLarge;
        const label = try a.dupe(u8, title);
        errdefer a.free(label);
        const text = try a.dupe(u8, body);
        return .{ .a = a, .key = key, .title = label, .body = text };
    }

    pub fn deinit(self: Snapshot) void {
        self.a.free(self.body);
        self.a.free(self.title);
    }

    /// AppKit receives only a filename suggestion, not a destination.
    pub fn suggestedName(self: Snapshot, format: Format, out: *[192:0]u8) [:0]const u8 {
        const extension = format.extension();
        var len: usize = 0;
        for (self.title[0..@min(self.title.len, out.len - extension.len - 1)]) |byte| {
            if (len == 0 and (byte == '.' or byte == '~')) continue;
            out[len] = switch (byte) {
                '/', '\\', ':', 0...31, 127 => '_',
                else => byte,
            };
            len += 1;
        }
        while (len > 0 and !std.unicode.utf8ValidateSlice(out[0..len])) len -= 1;
        while (len > 0 and (out[len - 1] == '.' or out[len - 1] == ' ')) len -= 1;
        if (len == 0) {
            @memcpy(out[0.."Note".len], "Note");
            len = "Note".len;
        }
        @memcpy(out[len..][0..extension.len], extension);
        len += extension.len;
        out[len] = 0;
        return out[0..len :0];
    }
};

const Destination = struct {
    dir: Dir,
    leaf: []const u8,

    fn fromSelection(io: std.Io, store: *Store, chosen_path: []const u8, format: Format) !Destination {
        if (!std.fs.path.isAbsolute(chosen_path) or !std.unicode.utf8ValidateSlice(chosen_path) or
            std.mem.findScalar(u8, chosen_path, 0) != null) return format.nameError();
        const parent = std.fs.path.dirname(chosen_path) orelse return format.nameError();
        const name = std.fs.path.basename(chosen_path);
        try format.validateLeaf(name);
        const held = try Dir.openDirAbsolute(io, parent, .{ .follow_symlinks = false });
        errdefer held.close(io);
        try outsidePrivate(store, held);
        return .{ .dir = held, .leaf = name };
    }

    fn outsidePrivate(store: *Store, selected: Dir) !void {
        const io = store.io;
        const private = try store.libraries.openDir(io, "../..", .{ .follow_symlinks = false });
        defer private.close(io);
        const private_id = (try private.stat(io)).inode;
        var private_buf: [4096]u8 = undefined;
        const protected = private_buf[0..try private.realPath(io, &private_buf)];
        var selected_buf: [4096]u8 = undefined;
        const resolved = selected_buf[0..try selected.realPath(io, &selected_buf)];
        if (within(resolved, protected)) return error.ExportPrivateDestination;

        // Check directory identity as well as the printed path; case aliases
        // and private-tree symlinks must not expose a write capability.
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

    fn within(path: []const u8, root: []const u8) bool {
        return std.mem.eql(u8, path, root) or (path.len > root.len and path[root.len] == '/' and std.mem.startsWith(u8, path, root));
    }
};

pub const Completion = struct { source_fallbacks: usize, images_embedded: usize = 0, pages: usize = 0, bytes_written: usize = 0 };

pub const Stage = enum(u8) { preparing = 0, rendering = 1, writing = 2, done = 3 };

fn isHeadingWsAt(s: []const u8, idx: usize) bool {
    if (idx >= s.len) return false;
    const b = s[idx];
    if (b == ' ' or b == '\t' or b == '\r' or b == '\n' or b == 0x0b or b == 0x0c) return true;
    if (idx + 1 < s.len and b == 0xc2 and s[idx + 1] == 0xa0) return true;
    if (idx + 2 < s.len and b == 0xe3 and s[idx + 1] == 0x80 and s[idx + 2] == 0x80) return true;
    return false;
}

fn matchAsciiDigits(s: []const u8, start: usize, min_len: usize, max_len: usize) ?usize {
    var i = start;
    while (i < s.len and i - start < max_len and s[i] >= '0' and s[i] <= '9') : (i += 1) {}
    const count = i - start;
    if (count < min_len) return null;
    return i;
}

fn hasLeadingHeadingNumber(raw: []const u8) bool {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0 or s[0] < '1' or s[0] > '9') return false;

    // Branch 1: [1-9]\d?(?:\.[1-9]\d?){3,5}\.?(?:\s+|$)
    if (matchAsciiDigits(s, 1, 0, 1)) |after_head| {
        var pos = after_head;
        var segs: usize = 0;
        while (segs < 5 and pos + 1 < s.len and s[pos] == '.' and s[pos + 1] >= '1' and s[pos + 1] <= '9') {
            pos = matchAsciiDigits(s, pos + 2, 0, 1).?;
            segs += 1;
        }
        if (segs >= 3) {
            var end = pos;
            if (end < s.len and s[end] == '.') end += 1;
            if (end == s.len or isHeadingWsAt(s, end)) return true;
        }
    }

    // Branch 2: [1-9]\d{0,2}(?:\.\d{1,3}){1,2}\.?(?:\s+|$)
    if (matchAsciiDigits(s, 1, 0, 2)) |after_head| {
        var pos = after_head;
        var segs: usize = 0;
        while (segs < 2 and pos < s.len and s[pos] == '.') {
            const next = matchAsciiDigits(s, pos + 1, 1, 3) orelse break;
            pos = next;
            segs += 1;
        }
        if (segs >= 1) {
            var end = pos;
            if (end < s.len and s[end] == '.') end += 1;
            if (end == s.len or isHeadingWsAt(s, end)) return true;
        }
    }

    // Branch 3: [1-9]\d{0,2}\.(?!\d)(?:\s*|$)
    // Branch 4: [1-9]\d{0,2}[、)）](?:\s*|$)
    if (matchAsciiDigits(s, 1, 0, 2)) |after_head| {
        if (after_head < s.len) {
            const rest = s[after_head..];
            if (rest[0] == '.') {
                if (rest.len == 1 or rest[1] < '0' or rest[1] > '9') return true;
            } else if (rest[0] == ')') {
                return true;
            } else if (std.mem.startsWith(u8, rest, "、") or std.mem.startsWith(u8, rest, "）")) {
                return true;
            }
        }
    }

    return false;
}

fn isFenceLine(line: []const u8) bool {
    var i: usize = 0;
    while (i < line.len and i < 3 and line[i] == ' ') : (i += 1) {}
    const rest = line[i..];
    return std.mem.startsWith(u8, rest, "```") or std.mem.startsWith(u8, rest, "~~~");
}

fn stripClosingAtxHashes(content: []const u8) []const u8 {
    var end = content.len;
    while (end > 0 and (content[end - 1] == ' ' or content[end - 1] == '\t' or content[end - 1] == '\r')) : (end -= 1) {}
    var hash_start = end;
    while (hash_start > 0 and content[hash_start - 1] == '#') : (hash_start -= 1) {}
    if (hash_start < end and hash_start > 0 and (content[hash_start - 1] == ' ' or content[hash_start - 1] == '\t')) {
        return content[0 .. hash_start - 1];
    }
    return content;
}

fn applyHeadingNumbersForExport(a: Allocator, body: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.ensureTotalCapacity(a, body.len);

    var counters: [6]usize = .{ 0, 0, 0, 0, 0, 0 };
    var in_fence = false;
    var i: usize = 0;
    var line_index: usize = 0;

    if (std.mem.startsWith(u8, body, "\xef\xbb\xbf")) {
        try out.appendSlice(a, "\xef\xbb\xbf");
        i = 3;
    }

    while (i < body.len or (line_index == 0 and body.len == 0)) : (line_index += 1) {
        if (body.len == 0) break;
        const line_start = i;
        while (i < body.len and body[i] != '\n') : (i += 1) {}
        var line_end = i;
        var eol: []const u8 = "";
        if (i < body.len and body[i] == '\n') {
            if (line_end > line_start and body[line_end - 1] == '\r') {
                line_end -= 1;
                eol = "\r\n";
            } else {
                eol = "\n";
            }
            i += 1;
        }
        const line = body[line_start..line_end];

        if (isFenceLine(line)) {
            in_fence = !in_fence;
            try out.appendSlice(a, line);
            try out.appendSlice(a, eol);
            continue;
        }
        if (in_fence) {
            try out.appendSlice(a, line);
            try out.appendSlice(a, eol);
            continue;
        }

        // Match ATX heading: ^( {0,3}(#{1,6})[ \t]+)
        var p: usize = 0;
        while (p < line.len and p < 3 and line[p] == ' ') : (p += 1) {}
        const hash_start = p;
        while (p < line.len and p - hash_start < 6 and line[p] == '#') : (p += 1) {}
        const lvl = p - hash_start;
        if (lvl >= 1 and p < line.len and (line[p] == ' ' or line[p] == '\t') and !(p < line.len and line[p] == '#')) {
            while (p < line.len and (line[p] == ' ' or line[p] == '\t')) : (p += 1) {}
            const prefix = line[0..p];
            const rest = line[p..];
            const content = stripClosingAtxHashes(rest);

            counters[lvl - 1] += 1;
            for (lvl..6) |k| counters[k] = 0;

            if (hasLeadingHeadingNumber(content)) {
                try out.appendSlice(a, line);
                try out.appendSlice(a, eol);
                continue;
            }

            try out.appendSlice(a, prefix);
            var num_buf: [64]u8 = undefined;
            var num_len: usize = 0;
            var segments: usize = 0;
            for (0..lvl) |k| {
                if (counters[k] > 0 or k == lvl - 1) {
                    const val = if (counters[k] > 0) counters[k] else 1;
                    if (segments > 0) {
                        num_buf[num_len] = '.';
                        num_len += 1;
                    }
                    const written = try std.fmt.bufPrint(num_buf[num_len..], "{d}", .{val});
                    num_len += written.len;
                    segments += 1;
                }
            }
            if (segments == 1) {
                num_buf[num_len] = '.';
                num_len += 1;
            }
            num_buf[num_len] = ' ';
            num_len += 1;
            try out.appendSlice(a, num_buf[0..num_len]);
            try out.appendSlice(a, rest);
            try out.appendSlice(a, eol);
            continue;
        }

        try out.appendSlice(a, line);
        try out.appendSlice(a, eol);
    }

    return out.toOwnedSlice(a);
}

pub const Job = struct {
    store: *Store,
    snapshot: Snapshot,
    format: Format,
    destination: []u8,
    cancel: asset.CancelToken = .{},
    progress_percent: std.atomic.Value(u8) = .init(0),
    stage: std.atomic.Value(u8) = .init(0),
    done: std.atomic.Value(bool) = .init(false),
    result: anyerror!Completion = error.ExportCancelled,
    thread: std.Thread = undefined,

    /// Consumes snapshot on failure or success. Invoked only after save confirmation.
    pub fn start(store: *Store, snapshot: Snapshot, format: Format, confirmed_destination: []const u8) !*Job {
        errdefer snapshot.deinit();
        const a = snapshot.a;
        const path = try a.dupe(u8, confirmed_destination);
        errdefer a.free(path);
        const self = try a.create(Job);
        errdefer a.destroy(self);
        self.* = .{ .store = store, .snapshot = snapshot, .format = format, .destination = path };
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    pub fn deinit(self: *Job, cancel: bool) void {
        if (cancel) self.cancel.cancel();
        self.thread.join();
        const a = self.snapshot.a;
        self.snapshot.deinit();
        a.free(self.destination);
        a.destroy(self);
    }

    fn run(self: *Job) void {
        self.result = self.runExport();
        self.done.store(true, .release);
    }

    fn setProgress(self: *Job, stage_value: Stage, percent: u8) void {
        self.stage.store(@intFromEnum(stage_value), .release);
        self.progress_percent.store(percent, .release);
    }

    fn runExport(self: *Job) !Completion {
        if (self.cancel.isCancelled()) return error.ExportCancelled;
        self.setProgress(.preparing, 15);
        const target = try Destination.fromSelection(self.store.io, self.store, self.destination, self.format);
        defer target.dir.close(self.store.io);
        const numbered_body: ?[]u8 = if (self.snapshot.heading_numbering)
            try applyHeadingNumbersForExport(self.snapshot.a, self.snapshot.body)
        else
            null;
        defer if (numbered_body) |buf| self.snapshot.a.free(buf);
        const effective_body = numbered_body orelse self.snapshot.body;
        switch (self.format) {
            .markdown => {
                // Keep snapshot verbatim when heading numbering is off; when on,
                // preserve existing manual prefixes and insert missing numbers.
                self.setProgress(.writing, 75);
                try self.publish(target, effective_body, @import("store.zig").max_note_bytes);
                self.setProgress(.done, 100);
                return .{ .source_fallbacks = 0, .bytes_written = effective_body.len };
            },
            .html => {
                self.setProgress(.rendering, 45);
                const rendered = try html.render(self.snapshot.a, self.snapshot.title, effective_body, .{
                    .cancel = &self.cancel.cancelled,
                    .assets = .{ .context = self, .read = loadAsset },
                });
                defer rendered.deinit(self.snapshot.a);
                self.setProgress(.writing, 85);
                try self.publish(target, rendered.bytes, (html.Limits{}).html_bytes);
                self.setProgress(.done, 100);
                return .{ .source_fallbacks = rendered.source_fallbacks, .images_embedded = rendered.images_embedded, .bytes_written = rendered.bytes.len };
            },
            .pdf => {
                self.setProgress(.rendering, 45);
                const rendered = try pdf.render(self.snapshot.a, self.snapshot.title, effective_body, .{
                    .cancel = &self.cancel.cancelled,
                    .images = .{ .context = self, .read = loadPdfRaster },
                });
                defer rendered.deinit(self.snapshot.a);
                self.setProgress(.writing, 85);
                try self.publish(target, rendered.bytes, (pdf.Limits{}).output_bytes);
                self.setProgress(.done, 100);
                return .{ .source_fallbacks = rendered.source_fallbacks, .pages = rendered.pages, .images_embedded = rendered.images_embedded, .bytes_written = rendered.bytes.len };
            },
        }
    }

    fn publish(self: *Job, target: Destination, bytes: []const u8, byte_limit: usize) !void {
        try output.publish(self.store.io, target.dir, target.leaf, self.format, bytes, byte_limit, &self.cancel.cancelled, .{
            .context = self.store,
            .check = exportGuard,
        }, true);
    }

    fn exportGuard(raw: *anyopaque, selected: Dir) !void {
        try Destination.outsidePrivate(@ptrCast(@alignCast(raw)), selected);
    }

    fn readImage(self: *Job, a: Allocator, path: []const u8, limits: asset.Limits) !?ImageReference {
        if (local_files.isLocalLibrary(self.snapshot.key.library_id)) {
            const file_path = self.store.resolveLocalFilePath(a, self.snapshot.key.note_id) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return null,
            };
            defer a.free(file_path);
            const dir = std.fs.path.dirname(file_path) orelse "/";
            const loaded = md_file_io.readRelativeImage(self.store.io, a, dir, path) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return null,
            };
            defer a.free(loaded.bytes);
            if (self.cancel.isCancelled()) return error.ExportCancelled;
            return ImageReference.create(a, path, loaded.bytes, 0, limits) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return null,
            };
        }
        return asset.readReferenced(a, self.store, self.snapshot.key.library_id, self.snapshot.body, path, &self.cancel, limits) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => if (self.cancel.isCancelled()) return error.ExportCancelled else return null,
        };
    }

    fn loadAsset(raw: *anyopaque, a: Allocator, path: []const u8, maximum_bytes: usize) !?html.Image {
        const self: *Job = @ptrCast(@alignCast(raw));
        var reference = (try self.readImage(a, path, .{ .count = 1, .bytes = maximum_bytes })) orelse return null;
        defer reference.release();
        const decoded = reference.content() orelse return null;
        return .{ .bytes = try a.dupe(u8, decoded.bytes), .width = decoded.width, .height = decoded.height };
    }

    const RasterLease = struct {
        a: Allocator,
        reference: ImageReference,

        fn release(raw: *anyopaque) void {
            const self: *RasterLease = @ptrCast(@alignCast(raw));
            self.reference.release();
            self.a.destroy(self);
        }
    };

    fn loadPdfRaster(raw: *anyopaque, path: []const u8, limit: pdf.RasterBudget) !?pdf.Raster {
        const self: *Job = @ptrCast(@alignCast(raw));
        const a = self.snapshot.a;
        var reference = (try self.readImage(a, path, .{ .count = 1, .bytes = limit.bytes, .dimension = limit.dimension, .pixels = limit.pixels })) orelse return null;
        errdefer reference.release();
        const decoded = reference.content() orelse {
            reference.release();
            return null;
        };
        const lease = try a.create(RasterLease);
        lease.* = .{ .a = a, .reference = reference };
        return .{
            .encoded = decoded.bytes,
            .pixels = decoded.pixels,
            .width = decoded.width,
            .height = decoded.height,
            .lease = .{ .context = lease, .release = RasterLease.release },
        };
    }
};

test {
    _ = html;
    _ = pdf;
}

test "notes Markdown Save As publishes the selected draft verbatim without any assets or sidecars" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const d = t.dir;
    try d.createDir(io, "app", .default_dir);
    try d.createDir(io, "out", .default_dir);
    var private = try d.openDir(io, "app", .{});
    defer private.close(io);
    var store = try Store.init(a, io, private);
    defer store.deinit();
    const key = try store.createNote(try store.createLibrary("测试"), null, "已存标题");
    const raw = "\xef\xbb\xbf# 中文 🪶\r\n\r\n" ++
        "![图](assets/unused.png) ![外部](https://invalid.example/image)\r\n" ++
        "[本机](file:///nonexistent) [^注]\r\n\r\n[^注]: **原文**  \t";
    var draft = raw.*;
    const root = try d.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const path = try std.fs.path.join(a, &.{ root, "out", "笔记.MD" });
    defer a.free(path);
    const snapshot = try Snapshot.init(std.heap.c_allocator, key, "未保存草稿", &draft);
    @memset(&draft, 'x');
    var name: [192:0]u8 = undefined;
    try std.testing.expectEqualStrings("未保存草稿.md", snapshot.suggestedName(.markdown, &name));
    const job = try Job.start(&store, snapshot, .markdown, path);
    defer job.deinit(false);
    while (!job.done.load(.acquire)) try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    try std.testing.expectEqual(Completion{ .source_fallbacks = 0, .bytes_written = raw.len }, try job.result);
    const saved = try d.readFileAlloc(io, "out/笔记.MD", a, .limited(4096));
    defer a.free(saved);
    try std.testing.expectEqualSlices(u8, raw, saved);
    var destination = try d.openDir(io, "out", .{ .iterate = true });
    defer destination.close(io);
    var it = destination.iterate();
    try std.testing.expectEqualStrings("笔记.MD", (try it.next(io)).?.name);
    try std.testing.expectEqual(@as(?Dir.Entry, null), try it.next(io));
    var committed = try store.loadNote(a, key, .active);
    defer committed.deinit();
    try std.testing.expectEqualStrings("", committed.value.body_md);
}

test "notes Markdown Save As replaces existing regular file, rejects private directory, symlink leaf, wrong extension, and never creates files on cancel" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    try t.dir.createDir(io, "app", .default_dir);
    try t.dir.createDir(io, "out", .default_dir);
    var private = try t.dir.openDir(io, "app", .{});
    defer private.close(io);
    var out = try t.dir.openDir(io, "out", .{ .iterate = true });
    defer out.close(io);
    var store = try Store.init(a, io, private);
    defer store.deinit();
    const key = try store.createNote(try store.createLibrary("库"), null, "测试");
    const root = try t.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    try out.writeFile(io, .{ .sub_path = "keep.md", .data = "保留原有文件" });
    try out.symLink(io, "keep.md", "alias.md", .{});
    try t.dir.symLink(io, "app", "into-app", .{ .is_directory = true });
    for ([_]struct { p: []const u8, expected: anyerror }{
        .{ .p = "out/alias.md", .expected = error.ExportDestinationExists },
        .{ .p = "out/wrong.html", .expected = error.InvalidMarkdownExportName },
        .{ .p = "out/.md", .expected = error.InvalidMarkdownExportName },
        .{ .p = "app/refused.md", .expected = error.ExportPrivateDestination },
        .{ .p = "into-app/notes/refused.md", .expected = error.ExportPrivateDestination },
    }) |case| {
        const path = try std.fs.path.join(a, &.{ root, case.p });
        defer a.free(path);
        const job = try Job.start(&store, try Snapshot.init(std.heap.c_allocator, key, "测试", "不能发布"), .markdown, path);
        defer job.deinit(false);
        while (!job.done.load(.acquire)) try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        try std.testing.expectError(case.expected, job.result);
    }
    const replace_path = try std.fs.path.join(a, &.{ root, "out/keep.md" });
    defer a.free(replace_path);
    const replace_job = try Job.start(&store, try Snapshot.init(std.heap.c_allocator, key, "测试", "已覆盖内容"), .markdown, replace_path);
    defer replace_job.deinit(false);
    while (!replace_job.done.load(.acquire)) try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    _ = try replace_job.result;
    const canceled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.ExportCancelled, output.publishNew(io, out, "cancel.md", .markdown, "", 8, &canceled, null));
    try output.publishNew(io, out, "empty.md", .markdown, "", 8, null, null);
    try std.testing.expectEqual(@as(u64, 0), (try out.statFile(io, "empty.md", .{})).size);
    const keep = try out.readFileAlloc(io, "keep.md", a, .limited(128));
    defer a.free(keep);
    try std.testing.expectEqualStrings("已覆盖内容", keep);
    var it = out.iterate();
    var files: usize = 0;
    while (try it.next(io)) |entry| {
        try std.testing.expect(std.mem.eql(u8, entry.name, "keep.md") or std.mem.eql(u8, entry.name, "alias.md") or std.mem.eql(u8, entry.name, "empty.md"));
        files += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), files);
    try std.testing.expectError(error.FileNotFound, private.statFile(io, "refused.md", .{}));
    try std.testing.expectError(error.FileNotFound, private.statFile(io, "notes/refused.md", .{}));
}

test "notes HTML job uses a frozen synthetic snapshot and rejects private and alias directories" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDir(io, "application", .default_dir);
    try temporary.dir.createDir(io, "destination", .default_dir);
    var private = try temporary.dir.openDir(io, "application", .{});
    defer private.close(io);
    var store = try Store.init(a, io, private);
    defer store.deinit();
    const library = try store.createLibrary("测试");
    const key = try store.createNote(library, null, "源");
    const parent = try temporary.dir.realPathFileAlloc(io, ".", a);
    defer a.free(parent);
    const private_path = try std.fs.path.join(a, &.{ parent, "application", "outside.html" });
    defer a.free(private_path);
    try std.testing.expectError(error.ExportPrivateDestination, Destination.fromSelection(io, &store, private_path, .html));
    try temporary.dir.symLink(io, "application", "alias", .{ .is_directory = true });
    const indirect = try std.fs.path.join(a, &.{ parent, "alias", "notes", "outside.html" });
    defer a.free(indirect);
    try std.testing.expectError(error.ExportPrivateDestination, Destination.fromSelection(io, &store, indirect, .html));

    const path = try std.fs.path.join(a, &.{ parent, "destination", "new.html" });
    defer a.free(path);
    var source: [6]u8 = "正文".*;
    const snapshot = try Snapshot.init(std.heap.c_allocator, key, "报告", &source);
    @memset(&source, '!');
    const job = try Job.start(&store, snapshot, .html, path);
    defer job.deinit(false);
    while (!job.done.load(.acquire)) try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    try std.testing.expectEqual(@as(usize, 0), (try job.result).source_fallbacks);
    const out = try temporary.dir.readFileAlloc(io, "destination/new.html", a, .limited(4096));
    defer a.free(out);
    try std.testing.expect(std.mem.find(u8, out, "<p>正文</p>") != null);
    try std.testing.expect(std.mem.find(u8, out, parent) == null);
}

test "notes HTML job exports only an authorized library asset using the production loader" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDir(io, "private", .default_dir);
    try temporary.dir.createDir(io, "output", .default_dir);
    var private = try temporary.dir.openDir(io, "private", .{});
    defer private.close(io);
    var store = try Store.init(a, io, private);
    defer store.deinit();
    const own = try store.createLibrary("所在库");
    const other = try store.createLibrary("其他库");
    const own_key = try store.createNote(own, null, "共享");
    const other_key = try store.createNote(other, null, "对照");
    var token: asset.CancelToken = .{};
    const red_png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR" ++
        "\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89" ++
        "\x00\x00\x00\x0dIDAT\x78\x9c\x63\xf8\xcf\xc0\xf0\x1f\x00\x05\x00\x01\xff\x89\x99\x3d\x1d" ++
        "\x00\x00\x00\x00IEND\xae\x42\x60\x82";
    const imported = try asset.importBytes(a, &store, own, red_png, &token, .{});
    const source = try std.fmt.allocPrint(a, "![合成图]({s})\n\n![远程图](https://example.test/remote.png)\n", .{imported.relativePath()});
    defer a.free(source);
    const root = try temporary.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    for ([_]model.NoteKey{ own_key, other_key }, 0..) |key, i| {
        const name = if (i == 0) "mine.html" else "other.html";
        const path = try std.fs.path.join(a, &.{ root, "output", name });
        defer a.free(path);
        const snapshot = try Snapshot.init(std.heap.c_allocator, key, "输出", source);
        const job = try Job.start(&store, snapshot, .html, path);
        defer job.deinit(false);
        while (!job.done.load(.acquire)) try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        const result = try job.result;
        try std.testing.expectEqual(@as(usize, 1) - i, result.images_embedded);
        try std.testing.expectEqual(@as(usize, 1) + i, result.source_fallbacks);
        const out = try Dir.cwd().readFileAlloc(io, path, a, .limited(8192));
        defer a.free(out);
        try std.testing.expectEqual(i == 0, std.mem.find(u8, out, "data:image/png;base64,") != null);
        try std.testing.expect(std.mem.find(u8, out, "src=\"https://") == null);
        try std.testing.expect(std.mem.find(u8, out, root) == null);
    }
}

test "notes PDF job replaces existing regular file and never publishes to private or symlink targets" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const d = t.dir;
    try d.createDir(io, "isolated", .default_dir);
    try d.createDir(io, "out", .default_dir);
    var private = try d.openDir(io, "isolated", .{});
    defer private.close(io);
    var store = try Store.init(a, io, private);
    defer store.deinit();
    const key = try store.createNote(try store.createLibrary("库"), null, "原始笔记");
    const path = try d.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    try d.writeFile(io, .{ .sub_path = "out/already.pdf", .data = "original" });
    try d.symLink(io, "already.pdf", "out/alias.pdf", .{});
    try d.symLink(io, "isolated", "through", .{ .is_directory = true });
    const valid = [_][]const u8{ "out/合成.PDF", "out/already.pdf" };
    for (valid) |rel| {
        const full = try std.fs.path.join(a, &.{ path, rel });
        defer a.free(full);
        const source = "合成中文正文 $x^2$\n\n![远程](https://example.invalid/fake.png)";
        const job = try Job.start(&store, try Snapshot.init(std.heap.c_allocator, key, "合成", source), .pdf, full);
        defer job.deinit(false);
        while (!job.done.load(.acquire)) try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        const done = try job.result;
        try std.testing.expectEqual(@as(usize, 1), done.pages);
        try std.testing.expectEqual(@as(usize, 1), done.source_fallbacks); // only the remote image remains literal
        try std.testing.expectEqual(@as(usize, 0), done.images_embedded);
        const info = try d.statFile(io, rel, .{ .follow_symlinks = false });
        try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(@backingInt(info.permissions))) & 0o777);
    }
    const disallowed = [_]struct { path: []const u8, err: anyerror }{
        .{ .path = "isolated/private.pdf", .err = error.ExportPrivateDestination },
        .{ .path = "through/notes/private.pdf", .err = error.ExportPrivateDestination },
        .{ .path = "out/bad.html", .err = error.InvalidPdfExportName },
        .{ .path = "out/alias.pdf", .err = error.ExportDestinationExists },
    };
    for (disallowed) |scenario| {
        const full = try std.fs.path.join(a, &.{ path, scenario.path });
        defer a.free(full);
        const job = try Job.start(&store, try Snapshot.init(std.heap.c_allocator, key, "合成", "不能发布"), .pdf, full);
        defer job.deinit(false);
        while (!job.done.load(.acquire)) try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        try std.testing.expectError(scenario.err, job.result);
    }
    const overwritten = try d.readFileAlloc(io, "out/already.pdf", a, .limited(1024 * 1024));
    defer a.free(overwritten);
    try std.testing.expect(std.mem.startsWith(u8, overwritten, "%PDF-"));
    try std.testing.expectError(error.FileNotFound, d.statFile(io, "isolated/private.pdf", .{}));
    try std.testing.expectError(error.FileNotFound, d.statFile(io, "out/bad.html", .{}));
    var out = try d.openDir(io, "out", .{ .iterate = true });
    defer out.close(io);
    var cursor = out.iterate();
    var count: usize = 0;
    while (try cursor.next(io)) |entry| {
        try std.testing.expect(std.mem.eql(u8, entry.name, "合成.PDF") or std.mem.eql(u8, entry.name, "alias.pdf") or std.mem.eql(u8, entry.name, "already.pdf"));
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), count);
}

test "notes PDF job imports authorized PNG and JPEG from the same frozen note, but rejects missing, foreign and changed assets" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    try t.dir.createDir(io, "private", .default_dir);
    try t.dir.createDir(io, "out", .default_dir);
    var private = try t.dir.openDir(io, "private", .{});
    defer private.close(io);
    var store = try Store.init(a, io, private);
    defer store.deinit();
    const lib = try store.createLibrary("当前笔记库");
    const own = try store.createNote(lib, null, "原文");
    const another = try store.createNote(try store.createLibrary("别的笔记库"), null, "对照");
    var cancel: asset.CancelToken = .{};
    const png_data = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR" ++
        "\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89" ++
        "\x00\x00\x00\x0dIDAT\x78\x9c\x63\xf8\xcf\xc0\xf0\x1f\x00\x05\x00\x01\xff\x89\x99\x3d\x1d" ++
        "\x00\x00\x00\x00IEND\xae\x42\x60\x82";
    // A two-row RGB JPEG encoded from synthetic pixels entirely in memory.
    const jpeg_b64 = "/9j/4AAQSkZJRgABAQAASABIAAD/4QBARXhpZgAATU0AKgAAAAgAAYdpAAQAAAABAAAAGgAAAAAAAqACAAQAAAABAAAAAaADAAQAAAABAAAAAgAAAAD/wAARCAACAAEDASIAAhEBAxEB" ++
        "/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6" ++
        "Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6" ++
        "/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5" ++
        "OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6" ++
        "/9sAQwACAgICAgIDAgIDBQMDAwUGBQUFBQYIBgYGBgYICggICAgICAoKCgoKCgoKDAwMDAwMDg4ODg4PDw8PDw8PDw8P" ++
        "/9sAQwECAgIEBAQHBAQHEAsJCxAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQ" ++
        "/90ABAAB/9oADAMBAAIRAxEAPwDwb/hMPFv/AEG77/wJl/8AiqP+Ew8W/wDQbvv/AAJl/wDiq5yiuw+8P//Z";
    const decoder = std.base64.standard.Decoder;
    const jpeg_data = try a.alloc(u8, try decoder.calcSizeForSlice(jpeg_b64));
    defer a.free(jpeg_data);
    try decoder.decode(jpeg_data, jpeg_b64);
    const png = try asset.importBytes(a, &store, lib, png_data, &cancel, .{});
    const jpeg = try asset.importBytes(a, &store, lib, jpeg_data, &cancel, .{});
    try std.testing.expect(std.mem.endsWith(u8, jpeg.relativePath(), ".jpg"));
    const source = try std.fmt.allocPrint(a, "![自有PNG]({s})\r\n\r\n![自有JPEG]({s})\r\n\r\n同行 ![图]({s})\r\n\r\n![远程](https://example.invalid/never-load.jpg)\r\n\r\n![缺少](assets/{s}.png)\r\n", .{
        png.relativePath(), jpeg.relativePath(), png.relativePath(), "0000000000000000000000000000000000000000000000000000000000000000",
    });
    defer a.free(source);
    const root = try t.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    for ([_]struct { key: model.NoteKey, name: []const u8, expect: usize }{
        .{ .key = own, .name = "out/owns.pdf", .expect = 2 },
        .{ .key = another, .name = "out/foreign.pdf", .expect = 0 },
        .{ .key = own, .name = "out/changed.pdf", .expect = 1 },
    }, 0..) |scenario, i| {
        if (i == 2) {
            var library = try store.openLibrary(lib);
            defer library.close(io);
            try library.writeFile(io, .{ .sub_path = png.relativePath(), .data = jpeg_data });
        }
        const path = try std.fs.path.join(a, &.{ root, scenario.name });
        defer a.free(path);
        const job = try Job.start(&store, try Snapshot.init(std.heap.c_allocator, scenario.key, "合成原文", source), .pdf, path);
        defer job.deinit(false);
        while (!job.done.load(.acquire)) try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        const receipt = try job.result;
        try std.testing.expectEqual(scenario.expect, receipt.images_embedded);
        try std.testing.expectEqual(@as(usize, 5) - scenario.expect, receipt.source_fallbacks);
        const pdf_bytes = try t.dir.readFileAlloc(io, scenario.name, a, .limited(1024 * 1024));
        defer a.free(pdf_bytes);
        try std.testing.expect(std.mem.startsWith(u8, pdf_bytes, "%PDF-"));
        try std.testing.expect((std.mem.indexOf(u8, pdf_bytes, "/Subtype /Image") != null) == (scenario.expect != 0));
        try std.testing.expect(std.mem.indexOf(u8, pdf_bytes, "/URI") == null);
    }
}

test "notes export heading numbering preserves manual prefixes, BOM, CRLF, and fences" {
    const a = std.testing.allocator;
    const h2_root = "## 更新记录\n### 子项\n## 老化工具安装说明\n";
    const h2_out = try applyHeadingNumbersForExport(a, h2_root);
    defer a.free(h2_out);
    try std.testing.expectEqualStrings("## 1. 更新记录\n### 1.1 子项\n## 2. 老化工具安装说明\n", h2_out);

    const mixed = "\xef\xbb\xbf# 手册\r\n## 1、自定义\r\n### 细节\r\n## 2. 已有\r\n```md\r\n## 代码块内标题\r\n```\r\n## 更新记录 ##\r\n### 2026.12.19 发布记录\r\n### 10.0.0.1 节点\r\n";
    const mixed_out = try applyHeadingNumbersForExport(a, mixed);
    defer a.free(mixed_out);
    try std.testing.expectEqualStrings(
        "\xef\xbb\xbf# 1. 手册\r\n## 1、自定义\r\n### 1.1.1 细节\r\n## 2. 已有\r\n```md\r\n## 代码块内标题\r\n```\r\n## 1.3 更新记录 ##\r\n### 1.3.1 2026.12.19 发布记录\r\n### 1.3.2 10.0.0.1 节点\r\n",
        mixed_out,
    );

    // Export jobs apply numbering when snapshot.heading_numbering is true
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    try t.dir.createDir(io, "private", .default_dir);
    try t.dir.createDir(io, "out", .default_dir);
    var private = try t.dir.openDir(io, "private", .{});
    defer private.close(io);
    var store = try Store.init(a, io, private);
    defer store.deinit();
    const key = try store.createNote(try store.createLibrary("库"), null, "测试");
    const root = try t.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);

    const md_path = try std.fs.path.join(a, &.{ root, "out", "numbered.md" });
    defer a.free(md_path);
    var md_snap = try Snapshot.init(std.heap.c_allocator, key, "手册", h2_root);
    md_snap.heading_numbering = true;
    const md_job = try Job.start(&store, md_snap, .markdown, md_path);
    defer md_job.deinit(false);
    while (!md_job.done.load(.acquire)) try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    _ = try md_job.result;
    const md_saved = try t.dir.readFileAlloc(io, "out/numbered.md", a, .limited(4096));
    defer a.free(md_saved);
    try std.testing.expectEqualStrings("## 1. 更新记录\n### 1.1 子项\n## 2. 老化工具安装说明\n", md_saved);

    const html_path = try std.fs.path.join(a, &.{ root, "out", "numbered.html" });
    defer a.free(html_path);
    var html_snap = try Snapshot.init(std.heap.c_allocator, key, "手册", h2_root);
    html_snap.heading_numbering = true;
    const html_job = try Job.start(&store, html_snap, .html, html_path);
    defer html_job.deinit(false);
    while (!html_job.done.load(.acquire)) try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    _ = try html_job.result;
    const html_saved = try t.dir.readFileAlloc(io, "out/numbered.html", a, .limited(16384));
    defer a.free(html_saved);
    try std.testing.expect(std.mem.indexOf(u8, html_saved, "<h2 id=\"heading-1\">1. 更新记录</h2>") != null);
}
