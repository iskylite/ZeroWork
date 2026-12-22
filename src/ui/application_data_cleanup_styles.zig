const ui = @import("ui");
pub const theme = @import("app_theme.zig");
const record = @import("record_cleanup_styles.zig");
pub const width: f32 = 520;
pub const height: f32 = 254;
pub const max_height: f32 = 360;
pub fn dialog(viewport_width: f32) ui.BoxStyle {
    return .{ .width = .{ .px = @min(width, @max(1, viewport_width - 32)) }, .height = .{ .px = height }, .padding = .ZERO, .background = theme.current().overlay, .glass = theme.floatingPaneGlass(), .border = .{ .width = theme.glassRimWidth(), .color = theme.glassRim(), .radius = theme.radius.dialog }, .shadow = theme.floatingPaneShadow() };
}
pub fn body() ui.BoxStyle {
    return .{ .width = .fill(), .height = .fill(), .direction = .column, .padding = .{ .left = 16, .right = 16, .top = 12, .bottom = 16 }, .gap = 14 };
}
pub fn row() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 28 }, .flex_shrink = 0, .direction = .row, .align_items = .center, .justify = .end, .gap = 8 };
}
pub fn textBox(height_px: f32) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = height_px }, .flex_shrink = 0 };
}
pub fn text(size: f32, line: f32, weight: u16) ui.TextStyle {
    return .{ .font_size = size, .line_height = line / size, .font_weight = weight, .color = theme.current().fg_1, .wrap = .word, .selectable = false };
}
pub const buttonText = record.buttonText;
pub fn button(primary: bool, disabled: bool) ui.BoxStyle {
    var result = record.button(primary, primary);
    if (primary) result.width = .{ .px = 92 };
    if (disabled) {
        if (primary) {
            result.background = theme.states().disabled.withAlpha(255);
        } else result.opacity = 0.45;
    }
    return result;
}
pub fn warning() ui.Color {
    return record.warning();
}
