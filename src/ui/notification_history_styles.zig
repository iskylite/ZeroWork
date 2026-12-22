const ui = @import("ui");
const theme = @import("app_theme.zig");
pub const width: f32 = 360;
pub const collapsed_height: f32 = 112;
pub fn panel() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .padding = .ZERO, .gap = 0, .background = theme.current().overlay, .glass = theme.popoverGlass(), .border = .{ .width = theme.glassRimWidth(), .color = theme.glassRim(), .radius = theme.radius.popover }, .shadow = .{ .offset_y = 16, .blur = 40, .color = theme.current().shadow }, .hit_behavior = .@"opaque", .overflow = .hidden, .overflow_hidden = true };
}
pub fn row() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .gap = 4, .padding = .{ .top = 12, .bottom = 10, .left = 12, .right = 12 }, .background = theme.popupInset(), .border = .{ .width = 0, .radius = 7 }, .flex_shrink = 0 };
}
pub fn heading() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 44 }, .padding = .{ .left = 16, .right = 16 }, .direction = .row, .align_items = .center, .gap = 8, .flex_shrink = 0 };
}
pub fn text(secondary: bool) ui.TextStyle {
    return .{ .font_size = if (secondary) 11 else 12, .font_weight = if (secondary) 400 else 600, .line_height = if (secondary) 18.0 / 11.0 else 1.5, .color = if (secondary) theme.current().fg_2 else theme.current().fg_1, .wrap = .none, .text_overflow = .ellipsis, .selectable = false };
}
pub fn line() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 18 }, .min_width = 0, .flex = 1 };
}
pub fn action() ui.BoxStyle {
    return .{ .height = .{ .px = 22 }, .padding = .{ .left = 6, .right = 6 }, .font_size = 11, .font_weight = 400, .border = .{ .radius = 5 }, .flex_shrink = 0 };
}
pub fn historyAction() ui.BoxStyle {
    var style = action();
    style.padding = .ZERO;
    style.text_color = theme.current().accent_ink;
    style.font_weight = 500;
    return style;
}
pub fn expand() ui.BoxStyle {
    return .{ .width = .{ .px = 22 }, .height = .{ .px = 22 }, .padding = .ZERO, .border = .{ .radius = 5 }, .flex_shrink = 0 };
}
pub fn column() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .padding = .{ .left = 12, .right = 12, .bottom = 12 }, .gap = 6, .flex_shrink = 0 };
}
pub fn footer() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 40 }, .direction = .row, .align_items = .center, .justify = .end, .gap = 8, .background = theme.popupAction(), .corner_radii = .{ .each = .{ 0, 0, 10, 10 } }, .padding = .{ .top = 8, .bottom = 8, .left = 16, .right = 16 }, .flex_shrink = 0 };
}

pub fn empty() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = collapsed_height - 12 }, .direction = .column, .align_items = .center, .justify = .center, .gap = 10, .flex_shrink = 0 };
}

pub fn footerAction() ui.BoxStyle {
    return .{ .background = theme.popupInset(), .text_color = theme.current().fg_1, .border_width = 0 };
}
