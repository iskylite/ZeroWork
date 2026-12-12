//! Shared by standalone, tiled and floating session headers.
const std = @import("std");
const ui = @import("ui");

pub const Caption = struct {
    budget: f32 = -1,
    source: [96]u8 = undefined,
    len: usize = 0,

    /// Reserve the same five action targets even while hidden. Only the
    /// directory participates in flex shrink, so a long cwd cannot hide #N.
    pub fn sync(self: *Caption, cx: *ui.Cx, title: *ui.Node, path: *ui.Node, caption: []const u8, name_len: usize, room: f32) !bool {
        if (self.budget == room and std.mem.eql(u8, self.source[0..self.len], caption)) return false;
        var buffer: [96]u8 = undefined;
        const value = fit(cx, &buffer, caption, name_len, room);
        const width = @min(room, measure(cx, value));
        const remaining = @max(0, room - width - 8);
        if (!std.mem.eql(u8, title.getText().?.content, value)) try title.setTextContent(cx.allocator, value);
        title.setStyleInline(cx.allocator, .{ .width = .{ .px = width } });
        path.setStyleInline(cx.allocator, .{ .max_width = remaining, .width = .{ .fit = .{ .max = remaining } } });
        @memcpy(self.source[0..caption.len], caption);
        self.len = caption.len;
        self.budget = room;
        return true;
    }
};

fn measure(cx: *ui.Cx, text: []const u8) f32 {
    // The layout engine snaps fractional advances to device pixels.
    return @ceil(cx.text.measureTextWidth(text, 13, 500, false)) + 1;
}

fn fit(cx: *ui.Cx, out: *[96]u8, caption: []const u8, name_len: usize, room: f32) []const u8 {
    if (measure(cx, caption) <= room) return caption;
    const suffix = caption[name_len..];
    var lo: usize = 0;
    var hi = name_len;
    while (lo < hi) {
        const mid = lo + (hi - lo + 1) / 2;
        var end = mid;
        while (end < name_len and caption[end] & 0xc0 == 0x80) end += 1;
        const candidate = std.fmt.bufPrint(out, "{s}…{s}", .{ caption[0..end], suffix }) catch unreachable;
        if (measure(cx, candidate) <= room) lo = end else hi = mid - 1;
    }
    if (lo == 0) return std.mem.trimStart(u8, suffix, " ");
    return std.fmt.bufPrint(out, "{s}…{s}", .{ caption[0..lo], suffix }) catch unreachable;
}

test "pane caption keeps the session number and restores full names at larger widths" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    var buf: [96]u8 = undefined;
    const name = "ScaleX40-VM01";
    const full = name ++ " #1";
    const title = try ui.text(cx, full, .{ .font_size = 13, .font_weight = 500 });
    defer cx.destroyDetached(title);
    const path = try ui.text(cx, "/root", .{ .font_size = 13 });
    defer cx.destroyDetached(path);
    var caption: Caption = .{};
    try std.testing.expect(try caption.sync(cx, title, path, full, name.len, 50));
    try std.testing.expect(std.mem.endsWith(u8, title.getText().?.content, "#1"));
    try std.testing.expect(try caption.sync(cx, title, path, full, name.len, 300));
    try std.testing.expectEqualStrings(full, title.getText().?.content);
    try std.testing.expectEqual(measure(cx, full), title.style.width.px);
    try std.testing.expect(path.style.width.fit.max >= measure(cx, "/root"));
    try std.testing.expect(!try caption.sync(cx, title, path, full, name.len, 300));
    const long = "开发环境-ScaleX40-VM01";
    const short = fit(cx, &buf, long ++ " #123", long.len, measure(cx, "开发… #123"));
    try std.testing.expect(std.unicode.utf8ValidateSlice(short));
    try std.testing.expect(std.mem.endsWith(u8, short, "… #123"));
    try std.testing.expectEqualStrings("#123", fit(cx, &buf, long ++ " #123", long.len, measure(cx, "#123")));
}
