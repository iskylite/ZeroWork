const ui = @import("ui");
pub const theme = @import("app_theme.zig");
pub const empty_width: f32 = 330;
pub const list_width: f32 = 386;
pub const empty_height: f32 = 132;
pub const list_chrome_height: f32 = 84;
pub const record_height: f32 = 54;
pub const record_gap: f32 = 12;

pub fn panelSize(has_records: bool, measured_rows_height: f32, available_width: f32, available_height: f32) struct { w: f32, h: f32 } {
    return .{
        .w = @min(if (has_records) list_width else empty_width, @max(0, available_width)),
        .h = @min(@min(@as(f32, 475), @max(0, available_height)), if (has_records) list_chrome_height + measured_rows_height else empty_height),
    };
}
pub fn panel() ui.BoxStyle {
    return .{ .position = .absolute, .width = .{ .px = empty_width }, .height = .{ .px = empty_height }, .direction = .column, .gap = 8, .padding = .{ .left = 16, .right = 16, .top = 12, .bottom = 16 }, .background = theme.current().overlay, .glass = theme.popoverGlass(), .border = .{ .width = theme.glassRimWidth(), .color = theme.glassRim(), .radius = theme.radius.popover }, .shadow = .{ .blur = 32, .offset_y = 24, .color = theme.current().shadow }, .hit_behavior = .@"opaque", .flex_shrink = 0 };
}
pub fn text(size: f32, weight: u16, secondary: bool) ui.TextStyle {
    return .{ .font_size = size, .font_weight = weight, .line_height = 18.0 / size, .color = if (secondary) theme.current().fg_2 else theme.current().fg_1, .selectable = false, .text_overflow = .ellipsis };
}
pub fn row() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .min_height = record_height, .direction = .column, .gap = 2, .padding = ui.Padding.all(8), .background = theme.popupInset(), .border = .{ .radius = 8 }, .flex_shrink = 0, .min_width = 0 };
}

test "history panel uses compact empty geometry and bounded records geometry" {
    const t = @import("std").testing;
    const empty = panelSize(false, 0, 800, 600);
    try t.expectEqual(@as(f32, 330), empty.w);
    try t.expectEqual(@as(f32, 132), empty.h);
    const records = panelSize(true, 2 * record_height + record_gap, 800, 600);
    try t.expectEqual(@as(f32, 386), records.w);
    try t.expectEqual(@as(f32, 204), records.h);
    try t.expectEqual(@as(f32, 475), panelSize(true, 4000, 800, 600).h);
    const narrow = panelSize(true, 200, 280, 160);
    try t.expectEqual(@as(f32, 280), narrow.w);
    try t.expectEqual(@as(f32, 160), narrow.h);
}
