const ui = @import("ui");
const theme = @import("app_theme.zig");
pub fn dialog(has_receipt: bool) ui.BoxStyle {
    return .{ .width = .{ .px = 520 }, .height = .{ .px = if (has_receipt) 174 else 148 }, .padding = .ZERO, .background = theme.current().overlay, .glass = theme.floatingPaneGlass(), .border = .{ .width = theme.glassRimWidth(), .color = theme.glassRim(), .radius = theme.radius.dialog }, .shadow = theme.floatingPaneShadow() };
}
pub fn body() ui.BoxStyle {
    return .{ .width = .fill(), .height = .fill(), .direction = .column, .padding = .{ .left = 16, .right = 16, .top = 12, .bottom = 16 }, .gap = 13 };
}
pub fn row(height: f32) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = height }, .flex_shrink = 0, .direction = .row, .align_items = .center, .gap = 8 };
}
pub fn stack(has_receipt: bool) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = if (has_receipt) 70 else 44 }, .flex_shrink = 0, .direction = .column, .gap = 4, .padding = .{ .left = 24 } };
}
pub fn close() ui.BoxStyle {
    return .{ .width = .{ .px = 22 }, .height = .{ .px = 22 }, .padding = .ZERO, .background = ui.Color.TRANSPARENT, .border = .{ .width = 0, .radius = 7 }, .flex_shrink = 0 };
}
pub fn button(primary: bool, destructive: bool) ui.BoxStyle {
    const c = theme.current();
    return .{ .width = .{ .px = if (primary) (if (destructive) @as(f32, 80) else 92) else 60 }, .height = .{ .px = 28 }, .align_items = .center, .justify = .center, .gap = 0, .padding = .ZERO, .background = if (destructive) danger() else if (primary) c.action_accent else theme.popupAction(), .border = .{ .width = 0, .radius = 7 }, .flex_shrink = 0 };
}
pub fn danger() ui.Color {
    return theme.current().action_danger;
}
pub fn warning() ui.Color {
    return theme.current().danger_ink;
}
pub fn text(size: f32, height: f32, weight: u16) ui.TextStyle {
    return .{ .font_size = size, .line_height = height / size, .font_weight = weight, .color = theme.current().fg_1, .wrap = .word, .selectable = false };
}
pub fn textBox(height: f32) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = height }, .flex_shrink = 0, .overflow = .hidden };
}
pub fn buttonText() ui.TextStyle {
    return .{ .font_size = 12, .line_height = 1.5, .font_weight = 500, .color = theme.current().fg_1, .text_align = .center, .selectable = false };
}
