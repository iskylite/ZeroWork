const ui = @import("ui");
pub const theme = @import("app_theme.zig");
pub const width: f32 = 240;
pub const row_height: f32 = 32;
pub fn panel() ui.BoxStyle {
    return .{ .width = .{ .px = width }, .height = .{ .fit = .{} }, .direction = .column, .gap = 0, .padding = .{ .left = 6, .right = 6, .top = 7, .bottom = 7 }, .background = theme.current().overlay, .glass = theme.popoverGlass(), .border = .{ .width = theme.glassRimWidth(), .color = theme.glassRim(), .radius = theme.radius.popover }, .shadow = .{ .blur = 24, .offset_y = 8, .color = theme.current().shadow }, .overflow_hidden = true };
}
pub fn menuPanel(has_more: bool) ui.BoxStyle {
    var style = panel();
    style.padding = .{ .left = 6, .right = 6, .top = 7, .bottom = if (has_more) 14 else 6 };
    return style;
}
pub fn actionRow(local: bool) ui.BoxStyle {
    var style = row();
    if (!local) style.height = .{ .px = 31 };
    return style;
}
pub fn row() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = row_height }, .padding = .{ .left = 11, .right = 11 }, .direction = .row, .align_items = .center, .justify = .start, .gap = 11, .font_size = 12, .font_weight = 500, .background = ui.Color.TRANSPARENT, .border = .{ .width = 0, .radius = 7 }, .flex_shrink = 0 };
}
/// Selected saved row floats as the same glass thumb as the action rows, so the
/// face survives hover instead of being reset by the ghost recipe.
pub fn rowSelected(selected: bool) ui.BoxStyle {
    var style = row();
    if (!selected) return style;
    style.background = @import("search_glass.zig").readableCoat(theme.popupSelection(), 225);
    style.border = .{ .width = theme.glassRimWidth(), .color = theme.glassRim(), .radius = 7 };
    return style;
}
/// Hover layer for a row: a selected row keeps its selection face, an idle row
/// only takes the plain hover wash.
pub fn rowHover(selected: bool) ?ui.BoxStyle {
    return .{ .background = if (selected) theme.states().selected_hover else theme.states().hover };
}
pub fn highlight() ui.BoxStyle {
    return .{ .position = .absolute, .inset = .{ .left = .{ .px = 0 }, .right = .{ .px = 0 }, .top = .{ .px = 0 }, .bottom = .{ .px = 0 } }, .width = .fill(), .height = .fill(), .background = @import("search_glass.zig").readableCoat(theme.popupSelection(), 225), .border = .{ .width = theme.glassRimWidth(), .color = theme.glassRim(), .radius = 7 }, .hit_behavior = .pass_through };
}
pub fn rowContent() ui.BoxStyle {
    return .{ .width = .fill(), .height = .fill(), .direction = .row, .align_items = .center, .gap = 11, .min_width = 0 };
}
pub fn label() ui.TextStyle {
    return .{ .font_size = 12, .font_weight = 500, .line_height = 16.0 / 12.0, .text_overflow = .ellipsis, .color = theme.current().fg_1, .selectable = false };
}
pub fn shortcut() ui.TextStyle {
    return .{ .font_size = 11, .font_weight = 500, .line_height = 16.0 / 11.0, .color = theme.current().fg_2, .selectable = false };
}
pub fn separator(has_more: bool) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 1 }, .margin = .{ .left = 10, .right = 10, .top = if (has_more) 7 else 5, .bottom = 4 }, .background = theme.current().border, .flex_shrink = 0 };
}
