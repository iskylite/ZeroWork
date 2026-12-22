const ui = @import("ui");
pub const theme = @import("app_theme.zig");
pub const width: f32 = 344;
pub const maximum_height: f32 = 360;
pub const fixed_height: f32 = 120;
pub fn panel() ui.BoxStyle {
    return .{ .position = .absolute, .width = .{ .px = width }, .height = .{ .px = maximum_height }, .direction = .column, .padding = .{ .left = 16, .right = 16, .top = 12, .bottom = 22 }, .gap = 10, .background = theme.current().overlay, .glass = theme.floatingPaneGlass(), .shadow = theme.floatingPaneShadow(), .border = .{ .width = theme.glassRimWidth(), .color = theme.glassRim(), .radius = theme.radius.dialog }, .hit_behavior = .@"opaque" };
}
pub fn row() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 44 }, .padding = .{ .top = 18 }, .direction = .row, .align_items = .center, .gap = 8, .flex_shrink = 0 };
}
pub fn header() ui.BoxStyle {
    var style = row();
    style.height = .{ .px = 22 };
    style.padding = .{};
    return style;
}
pub fn body() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .gap = 6, .flex_shrink = 0 };
}
pub fn member() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 44 }, .direction = .row, .align_items = .center, .gap = 9, .padding = .{ .left = 10, .right = 12 }, .background = theme.popupInset(), .border = .{ .radius = 7 }, .flex_shrink = 0 };
}
pub fn control(primary: bool) @FieldType(ui.widgets.ControlShellConfig, "style") {
    return .{ .width = .{ .px = 80 }, .height = .{ .px = 26 }, .padding = .{}, .background = if (primary) theme.current().action_accent else theme.popupInset(), .text_color = if (primary) theme.actionForeground(theme.current().action_accent) else theme.current().fg_1, .font_size = 12, .corner_radius = 7, .border_width = 0 };
}

pub fn close() @FieldType(ui.widgets.ControlShellConfig, "style") {
    var style = control(false);
    style.width = .{ .px = 22 };
    style.height = .{ .px = 22 };
    style.background = ui.Color.TRANSPARENT;
    return style;
}
pub fn controlHover(primary: bool) @FieldType(ui.widgets.ControlShellConfig, "style") {
    return .{ .background = if (primary) theme.current().action_accent else theme.states().hover, .text_color = if (primary) theme.actionForeground(theme.current().action_accent) else theme.current().fg_1 };
}

pub fn titleText(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 13, .font_weight = 600, .color = theme.current().fg_1 };
}
pub fn secondaryText(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 11, .line_height = 1.3, .color = theme.current().fg_2, .text_overflow = .ellipsis };
}
pub fn groupName(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 12, .font_weight = 550, .line_height = 1.3, .color = theme.current().fg_2, .text_overflow = .ellipsis };
}
pub fn memberPaint(_: *const ui.ThemeTokens) ui.BoxStyle {
    return member();
}
pub fn memberName(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 12, .line_height = 1.3, .font_weight = 550, .color = theme.current().fg_1, .text_overflow = .ellipsis };
}
pub fn memberEndpoint(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 11, .line_height = 1.25, .color = theme.current().fg_2, .text_overflow = .ellipsis };
}
