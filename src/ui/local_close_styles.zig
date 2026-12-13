const ui = @import("ui");
const theme = @import("app_theme.zig");
pub fn dialog() ui.BoxStyle {
    var value = dialogPaint();
    value.width = .{ .px = 480 };
    value.height = .{ .px = 184 };
    value.padding = .{};
    value.border = .{ .radius = 14 };
    value.overflow_hidden = true;
    return value;
}
pub fn dialogPaint() ui.BoxStyle {
    const c = theme.current();
    return .{ .background = c.overlay, .glass = theme.floatingPaneGlass(), .shadow = theme.floatingPaneShadow() };
}
pub fn body(compact: bool) ui.BoxStyle {
    return .{ .width = .fill(), .height = .fill(), .min_height = 0, .direction = .column, .gap = if (compact) 4 else 16, .padding = if (compact) ui.Padding.all(8) else .{ .left = 16, .right = 16, .top = 12, .bottom = 16 } };
}
pub fn row(height: f32) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = height }, .direction = .row, .align_items = .center, .gap = 8, .flex_shrink = 0 };
}
pub fn risk() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 42 }, .direction = .row, .align_items = .center, .gap = 8, .padding = .{ .left = 12, .right = 12 }, .background = theme.popupAction(), .border = .{ .radius = 9 }, .flex_shrink = 0 };
}
pub fn text(size: f32, strong: bool) ui.TextStyle {
    return .{ .font_size = size, .font_weight = if (strong) 600 else 400, .color = if (strong) theme.current().fg_1 else theme.current().fg_2, .line_height = (if (size == 11) @as(f32, 16) else 18) / size, .text_overflow = .ellipsis };
}
pub fn button(width: f32, danger: bool) ui.BoxStyle {
    return .{ .width = .{ .px = width }, .height = .{ .px = 28 }, .padding = .{}, .font_size = 12, .background = if (danger) theme.current().action_danger else theme.popupAction(), .text_color = if (danger) theme.actionForeground(theme.current().action_danger) else theme.current().fg_1, .border = .{ .radius = 7 }, .flex_shrink = 0 };
}
