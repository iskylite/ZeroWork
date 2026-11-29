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
/// caller. The published file has mode 0600 and can't replace a prior file.
pub fn publishNew(io: std.Io, directory: std.Io.Dir, name: []const u8, format: Format, bytes: []const u8, byte_limit: usize, cancel: ?*const std.atomic.Value(bool), guard: ?Guard) !void {
    try format.validateLeaf(name);
    if (bytes.len > byte_limit) return error.ExportTooLarge;
    try checkCancelled(cancel);
    if (guard) |policy| try policy.check(policy.context, directory);
    var atomic = try directory.createFileAtomic(io, name, .{ .permissions = @fromBackingInt(0o600), .replace = false });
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
    atomic.link(io) catch |err| {
        if (err == error.PathAlreadyExists) return error.ExportDestinationExists;
        return err;
    };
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
