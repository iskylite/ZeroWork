const ui = @import("ui");
const theme = @import("app_theme.zig");
pub fn dialog(partial: bool) ui.BoxStyle {
    return .{ .width = .{ .px = 480 }, .height = .{ .px = if (partial) 272 else 296 }, .padding = .{}, .background = theme.current().overlay, .glass = theme.floatingPaneGlass(), .shadow = theme.floatingPaneShadow(), .border = .{ .width = theme.glassRimWidth(), .color = theme.glassRim(), .radius = theme.radius.dialog } };
}
pub fn body() ui.BoxStyle {
    return .{ .width = .fill(), .height = .fill(), .position = .relative, .padding = .{} };
}
pub fn slot(y: f32, height: f32) ui.BoxStyle {
    return .{ .position = .absolute, .inset = .{ .left = .{ .px = 16 }, .top = .{ .px = y } }, .width = .{ .px = 448 }, .height = .{ .px = height }, .flex_shrink = 0 };
}
pub fn title() ui.TextStyle {
    return .{ .font_size = 13, .font_weight = 600, .text_overflow = .ellipsis, .color = theme.current().fg_1, .line_height = 20.0 / 13.0 };
}
pub fn text(strong: bool) ui.TextStyle {
    return .{ .font_size = 12, .color = if (strong) theme.current().fg_1 else theme.current().fg_2, .line_height = 1.5, .wrap = .word };
}
pub fn note() ui.TextStyle {
    return .{ .font_size = 10.5, .color = theme.current().fg_2, .line_height = 16.0 / 10.5, .wrap = .word };
}
pub fn list() ui.BoxStyle {
    return .{ .direction = .column, .width = .fill(), .gap = 0, .margin = .{ .bottom = 16 }, .padding = .{ .left = 8, .right = 14 }, .background = theme.popupInset(), .border = .{ .radius = 8 } };
}
pub fn scroll(partial: bool) ui.BoxStyle {
    return slot(if (partial) 74 else 50, if (partial) 132 else 180);
}
pub fn actions(partial: bool) ui.BoxStyle {
    return .{ .position = .absolute, .inset = .{ .left = .{ .px = 12 }, .top = .{ .px = if (partial) 228 else 252 } }, .width = .{ .px = 452 }, .height = .{ .px = 28 }, .direction = .row, .align_items = .center, .justify = .end, .gap = 8 };
}
pub fn button(partial: bool, primary: bool, closing: bool) ui.BoxStyle {
    const width: f32 = if (primary or closing) 104 else if (partial) 80 else 60;
    return .{ .width = .{ .px = width }, .height = .{ .px = 28 }, .padding = .{}, .font_size = 12, .flex_shrink = 0, .background = if (primary) (if (partial) theme.current().action_accent else danger()) else theme.popupAction(), .border = .{ .radius = 7 } };
}

pub fn scrollContent() ui.BoxStyle {
    return .{ .direction = .column, .width = .fill(), .gap = 0 };
}
pub fn danger() ui.Color {
    return theme.current().action_danger;
}
