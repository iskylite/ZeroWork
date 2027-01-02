//! The shared Note export publication boundary. Formats have a fixed suffix;
//! no caller may use this writer to replace or follow the selected leaf.
const std = @import("std");

pub const Format = enum {
    html,
    pdf,
    markdown,

    pub fn extension(self: Format) []const u8 {
        return switch (self) {
            .html => ".html",
            .pdf => ".pdf",
            .markdown => ".md",
        };
    }

    pub fn label(self: Format) []const u8 {
        return switch (self) {
            .html => "HTML",
            .pdf => "PDF",
            .markdown => "Markdown",
        };
    }

    pub fn nameError(self: Format) error{ InvalidHtmlExportName, InvalidPdfExportName, InvalidMarkdownExportName } {
        return switch (self) {
            .html => error.InvalidHtmlExportName,
            .pdf => error.InvalidPdfExportName,
            .markdown => error.InvalidMarkdownExportName,
        };
    }

    pub fn validateLeaf(self: Format, name: []const u8) !void {
        if (name.len > 255 or !std.unicode.utf8ValidateSlice(name) or
            std.mem.findAny(u8, name, "/\\\x00") != null or
            !((name.len > self.extension().len and std.ascii.endsWithIgnoreCase(name, self.extension())) or
                (self == .html and name.len > ".htm".len and std.ascii.endsWithIgnoreCase(name, ".htm"))))
            return self.nameError();
    }
};

fn checkCancelled(token: ?*const std.atomic.Value(bool)) !void {
    if (token) |flag| if (flag.load(.acquire)) return error.ExportCancelled;
}

pub const Guard = struct {
    context: *anyopaque,
    check: *const fn (*anyopaque, std.Io.Dir) anyerror!void,
};

/// A user-selected parent directory is held open and checked by the
/// caller. The published file has mode 0600. When `replace` is true, an
/// existing regular file may be atomically replaced; symlinks and directories
/// are always rejected with `error.ExportDestinationExists`.
fn checkDestination(io: std.Io, directory: std.Io.Dir, name: []const u8, replace: bool) !void {
    const stat = directory.statFile(io, name, .{ .follow_symlinks = false }) catch |err| {
        if (err == error.FileNotFound) return;
        return err;
    };
    if (!replace or stat.kind != .file) return error.ExportDestinationExists;
}

pub fn publish(io: std.Io, directory: std.Io.Dir, name: []const u8, format: Format, bytes: []const u8, byte_limit: usize, cancel: ?*const std.atomic.Value(bool), guard: ?Guard, replace: bool) !void {
    try format.validateLeaf(name);
    if (bytes.len > byte_limit) return error.ExportTooLarge;
    try checkCancelled(cancel);
    if (guard) |policy| try policy.check(policy.context, directory);
    try checkDestination(io, directory, name, replace);
    var atomic = try directory.createFileAtomic(io, name, .{ .permissions = @fromBackingInt(0o600), .replace = replace });
    defer atomic.deinit(io);
    var scratch: [8192]u8 = undefined;
    var writer = atomic.file.writer(io, &scratch);
    var written: usize = 0;
    while (written < bytes.len) {
        try checkCancelled(cancel);
        const length = @min(64 * 1024, bytes.len - written);
        try writer.interface.writeAll(bytes[written..][0..length]);
        written += length;
    }
    try writer.interface.flush();
    try atomic.file.sync(io);
    if (guard) |policy| try policy.check(policy.context, directory);
    try checkCancelled(cancel);
    try checkDestination(io, directory, name, replace);
    if (replace) {
        atomic.replace(io) catch |err| {
            if (err == error.PathAlreadyExists) return error.ExportDestinationExists;
            return err;
        };
    } else {
        atomic.link(io) catch |err| {
            if (err == error.PathAlreadyExists) return error.ExportDestinationExists;
            return err;
        };
    }
}

/// A user-selected parent directory is held open and checked by the
/// caller. The published file has mode 0600 and can't replace a prior file.
pub fn publishNew(io: std.Io, directory: std.Io.Dir, name: []const u8, format: Format, bytes: []const u8, byte_limit: usize, cancel: ?*const std.atomic.Value(bool), guard: ?Guard) !void {
    return publish(io, directory, name, format, bytes, byte_limit, cancel, guard, false);
}

test "notes common export guard or cancellation immediately before atomic link leaves no file or sidecar" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = temporary.dir;
    const SlowPolicy = struct {
        calls: usize = 0,
        cancel: ?*std.atomic.Value(bool),
        fn check(raw: *anyopaque, _: std.Io.Dir) !void {
            const me: *@This() = @ptrCast(@alignCast(raw));
            me.calls += 1;
            if (me.calls == 2) {
                if (me.cancel) |flag| flag.store(true, .release) else return error.ExportPrivateDestination;
            }
        }
    };
    var refused: SlowPolicy = .{ .cancel = null };
    try std.testing.expectError(error.ExportPrivateDestination, publishNew(io, dir, "refused.pdf", .pdf, "synthetic bytes", 32, null, .{ .context = &refused, .check = SlowPolicy.check }));
    try std.testing.expectEqual(@as(usize, 2), refused.calls);
    var cancel = std.atomic.Value(bool).init(false);
    var aborted: SlowPolicy = .{ .cancel = &cancel };
    try std.testing.expectError(error.ExportCancelled, publishNew(io, dir, "cancel.html", .html, "synthetic bytes", 32, &cancel, .{ .context = &aborted, .check = SlowPolicy.check }));
    try std.testing.expectEqual(@as(usize, 2), aborted.calls);
    var entries = dir.iterate();
    try std.testing.expectEqual(@as(?std.Io.Dir.Entry, null), try entries.next(io));
    try Format.html.validateLeaf("x.htm");
    try Format.pdf.validateLeaf("notes.PDF");
    try std.testing.expectError(error.InvalidPdfExportName, Format.pdf.validateLeaf(".pdf"));
}

test "notes export publish supports replacing regular files while rejecting symlinks and directories" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = temporary.dir;

    try dir.writeFile(io, .{ .sub_path = "existing.pdf", .data = "old" });
    try std.testing.expectError(error.ExportDestinationExists, publishNew(io, dir, "existing.pdf", .pdf, "new", 32, null, null));

    const unchanged = try dir.readFileAlloc(io, "existing.pdf", a, .limited(32));
    defer a.free(unchanged);
    try std.testing.expectEqualStrings("old", unchanged);

    try publish(io, dir, "existing.pdf", .pdf, "replaced", 32, null, null, true);
    const updated = try dir.readFileAlloc(io, "existing.pdf", a, .limited(32));
    defer a.free(updated);
    try std.testing.expectEqualStrings("replaced", updated);
    const info = try dir.statFile(io, "existing.pdf", .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(@backingInt(info.permissions))) & 0o777);

    try dir.symLink(io, "existing.pdf", "link.pdf", .{});
    try std.testing.expectError(error.ExportDestinationExists, publish(io, dir, "link.pdf", .pdf, "clobber", 32, null, null, true));
    const link_stat = try dir.statFile(io, "link.pdf", .{ .follow_symlinks = false });
    try std.testing.expectEqual(std.Io.File.Kind.sym_link, link_stat.kind);
    const still_replaced = try dir.readFileAlloc(io, "existing.pdf", a, .limited(32));
    defer a.free(still_replaced);
    try std.testing.expectEqualStrings("replaced", still_replaced);

    try dir.createDir(io, "folder.pdf", .default_dir);
    try std.testing.expectError(error.ExportDestinationExists, publish(io, dir, "folder.pdf", .pdf, "clobber", 32, null, null, true));

    var entries = dir.iterate();
    var count: usize = 0;
    while (try entries.next(io)) |entry| {
        try std.testing.expect(std.mem.eql(u8, entry.name, "existing.pdf") or std.mem.eql(u8, entry.name, "link.pdf") or std.mem.eql(u8, entry.name, "folder.pdf"));
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), count);
}
