//! Task status, resource tag and compact controls.
const ui = @import("ui");
const theme = @import("app_theme.zig");
pub fn row(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .align_items = .start, .gap = 2, .padding = .{ .top = 9, .bottom = 9, .left = 11, .right = 11 }, .background = theme.popupInset(), .corner_radius = 8, .flex_shrink = 0 };
}
pub fn title(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 12, .font_weight = 500, .line_height = 1.5, .color = theme.current().fg_1, .wrap = .word };
}
pub fn secondary(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 12, .line_height = 1.5, .color = theme.current().fg_2, .wrap = .word };
}
pub const session_tag_padding: f32 = 6;
pub const session_tag_max_width: f32 = 320;

pub fn sessionTagBackground() ui.Color {
    return theme.current().fg_2.withAlpha(24);
}
pub fn sessionTag() ui.BoxStyle {
    return .{ .height = .{ .px = 20 }, .align_items = .center, .padding = .{ .left = session_tag_padding, .right = session_tag_padding }, .background = sessionTagBackground(), .corner_radius = 4 };
}
pub fn sessionTagText(tokens: *const ui.ThemeTokens) ui.TextStyle {
    var text = secondary(tokens);
    text.wrap = .none;
    text.text_overflow = .ellipsis;
    return text;
}
pub fn button(_: bool) @FieldType(ui.widgets.ControlShellConfig, "style") {
    return .{ .height = .{ .px = 26 }, .padding = .{ .left = 9, .right = 9 }, .font_size = 12, .font_weight = 400, .corner_radius = 7, .background = theme.popupAction(), .flex_shrink = 0 };
}
