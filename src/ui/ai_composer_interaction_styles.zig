//! Composer interaction styles for the 600×456 assistant.
const ui = @import("ui");
pub const theme = @import("app_theme.zig");
pub const ButtonStyle = @FieldType(ui.widgets.ControlShellConfig, "style");
pub const max_body_height: f32 = 190;
pub const composer_chrome: f32 = 51; // 6 top + 4 gap + 28 controls + 13 bottom
pub fn panel(_: bool, _: bool) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{ .max = max_body_height } }, .max_height = max_body_height, .min_height = 0, .flex_shrink = 0 };
}
pub fn content() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .gap = 10, .padding = .{ .top = 6, .bottom = 7 }, .flex_shrink = 0 };
}
pub fn impactRow() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .row, .align_items = .start, .gap = 6, .flex_shrink = 0 };
}
pub fn heading() ui.BoxStyle {
    return .{ .width = .fill(), .direction = .row, .align_items = .center, .gap = 6, .flex_shrink = 0 };
}
pub fn text(size: f32, line: f32, weight: u16, secondary: bool) ui.TextStyle {
    return .{ .font_size = size, .line_height = line / size, .font_weight = weight, .wrap = .word, .color = if (secondary) theme.current().fg_2 else theme.current().fg_1 };
}
pub fn action(primary: bool) ButtonStyle {
    return .{ .width = .{ .fit = .{} }, .height = .{ .px = 26 }, .padding = .{ .left = 8, .right = 8 }, .gap = 4, .font_size = 12, .font_weight = 400, .corner_radius = 7, .background = if (primary) theme.current().action_accent else theme.popupAction(), .flex_shrink = 0 };
}
pub fn hover() ui.BoxStyle {
    return .{ .background = theme.states().hover };
}
pub fn actions() ui.BoxStyle {
    return .{ .width = .fill(), .flex = 1, .min_width = 0, .height = .{ .px = 28 }, .direction = .row, .align_items = .center, .gap = 8 };
}
pub fn pending() ButtonStyle {
    var style = action(false);
    style.height = .{ .px = 26 };
    style.font_size = 12;
    style.gap = 4;
    style.background = theme.current().surface_2;
    return style;
}
pub fn icon(size: f32) ui.Style {
    return .{ .width = .{ .px = size }, .height = .{ .px = size }, .flex_shrink = 0 };
}
pub fn option(selected: bool) ui.BoxStyle {
    return .{ .width = .fill(), .min_height = 36, .height = .{ .fit = .{} }, .direction = .row, .align_items = .center, .gap = 9, .padding = .{ .top = 4, .bottom = 4, .left = 3, .right = 3 }, .border = .{ .radius = 7 }, .background = if (selected) theme.popupSelection() else ui.Color.TRANSPARENT, .flex_shrink = 0 };
}
