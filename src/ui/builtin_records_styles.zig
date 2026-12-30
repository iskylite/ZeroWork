//! Terminal built-in command record decorations aligned with docs/UI_V4/builtin-commands.svg.
//! These are presentation metadata; command/result copy and exported source text never include these labels.
const ui = @import("ui");
const theme = @import("app_theme.zig");
pub fn donationQr(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .position = .absolute, .background = ui.arb.hex(0xffffff), .overflow = .hidden, .hit_behavior = .pass_through };
}
pub fn donationModule(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .position = .absolute, .background = ui.arb.hex(0x000000), .hit_behavior = .pass_through };
}
const geometry = @import("terminal_record_geometry.zig");
pub const padding_inline: f32 = geometry.padding_inline;
pub const marker_width: f32 = geometry.marker_width;
pub const marker_height: f32 = 18;
pub const marker_size: f32 = 10;
pub const marker_gap: f32 = geometry.marker_gap;
pub const result_icon_width: f32 = geometry.result_icon_width;
pub const result_icon_gap: f32 = geometry.result_icon_gap;
pub fn markerTop(row_height: f32) f32 {
    return @max(0, (row_height - marker_height) * 0.5);
}
pub fn markerText(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = marker_size, .font_weight = 600, .line_height = marker_height / marker_size, .color = theme.current().accent_ink, .text_align = .center, .selectable = false };
}
pub fn resultText(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 14, .line_height = 22.0 / 14.0, .color = theme.current().fg_2, .text_align = .center, .selectable = false };
}
pub fn markerBox(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .position = .absolute, .width = .{ .px = marker_width }, .height = .{ .px = marker_height }, .padding = .{ .left = 5, .right = 5 }, .background = theme.current().accent.withAlpha(34), .border = .{ .radius = 5 }, .hit_behavior = .pass_through };
}
pub fn resultColor(kind: u8) ui.Color {
    return switch (kind) {
        2 => theme.current().ok_ink,
        3 => theme.current().danger_ink,
        else => theme.current().fg_2,
    };
}
pub fn tint(kind: u8) ui.Color {
    return if (kind == 3) theme.current().danger.withAlpha(18) else theme.current().accent.withAlpha(22);
}
pub fn articleBorder(kind: u8) ui.Color {
    return if (kind == 3) theme.current().danger.withAlpha(64) else theme.current().accent.withAlpha(56);
}
pub fn statusBarColor(kind: u8) ui.Color {
    return if (kind == 3) theme.current().danger else theme.current().accent;
}

pub fn colors() [3]u24 {
    const t = theme.current();
    return .{ rgb(t.accent_ink), rgb(t.ok_ink), rgb(t.danger_ink) };
}
fn rgb(c: ui.Color) u24 {
    return (@as(u24, c.r) << 16) | (@as(u24, c.g) << 8) | @as(u24, c.b);
}

pub fn place(cx: *ui.Cx, node: *ui.Node, x: f32, y: f32, width: f32, height: f32) void {
    node.setStyleInline(cx.allocator, .{ .position = .absolute, .inset = .{ .left = .{ .px = x }, .top = .{ .px = y } }, .width = .{ .px = width }, .height = .{ .px = height }, .hit_behavior = .pass_through });
}

pub fn styleArticle(cx: *ui.Cx, article: *ui.Node, kind: u8, width: f32, height: f32) !void {
    article.setBackground(tint(kind));
    article.setStyleInline(cx.allocator, .{
        .border = .{ .width = 0.75, .color = articleBorder(kind), .radius = 8 },
        .width = .{ .px = width },
        .height = .{ .px = height },
    });
    const bar = if (article.children.items.len > 0) article.children.items[0] else blk: {
        const node = try ui.box(cx, .{ .position = .absolute, .border = .{ .radius = 1.5 }, .hit_behavior = .pass_through }, .{});
        try article.appendChild(cx.allocator, node);
        break :blk node;
    };
    bar.setBackground(statusBarColor(kind));
    place(cx, bar, 0.5, 4, 3, @max(4, height - 8));
}

pub fn recordTime(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 11, .line_height = 2, .color = theme.current().fg_2, .text_align = .end, .use_monospace_font = true, .selectable = false };
}
