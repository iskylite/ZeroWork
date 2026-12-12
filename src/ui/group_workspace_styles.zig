const ui = @import("ui");
const theme = @import("app_theme.zig");
pub const gap: f32 = 4;

// Native vector geometry mirrors the two offset rounded windows in the pane SVG.
// Keep the front window opaque by omitting the covered part of the back outline.
const ir = @import("icon_ir");
const back = [_]ir.Point{
    .{ .x = 8, .y = 18 },     .{ .x = 4, .y = 18 },    .{ .x = 2.6, .y = 17.4 }, .{ .x = 2, .y = 16 },
    .{ .x = 2, .y = 5 },      .{ .x = 2.6, .y = 3.6 }, .{ .x = 4, .y = 3 },      .{ .x = 17, .y = 3 },
    .{ .x = 18.4, .y = 3.6 }, .{ .x = 19, .y = 5 },    .{ .x = 19, .y = 8 },
};
const front = [_]ir.Point{
    .{ .x = 11, .y = 13 },     .{ .x = 11.6, .y = 11.6 }, .{ .x = 13, .y = 11 },     .{ .x = 20, .y = 11 },
    .{ .x = 21.4, .y = 11.6 }, .{ .x = 22, .y = 13 },     .{ .x = 22, .y = 19 },     .{ .x = 21.4, .y = 20.4 },
    .{ .x = 20, .y = 21 },     .{ .x = 13, .y = 21 },     .{ .x = 11.6, .y = 20.4 }, .{ .x = 11, .y = 19 },
};
pub const float_windows: ir.Asset = .{
    .svg_data =
    \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" stroke="currentColor" stroke-width="2" stroke-linecap="round" fill="none"><path d="M8 18H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h13a2 2 0 0 1 2 2v3"/><rect x="11" y="11" width="11" height="10" rx="2"/></svg>
    ,
    .default_width = 24,
    .default_height = 24,
    .icon_id = 60026,
    .reps = &.{.{ .size = 24, .view_width = 24, .view_height = 24, .shapes = &.{.{ .contours = &.{ .{ .points = &back, .closed = false }, .{ .points = &front, .closed = true } }, .stroke_width = 2 }} }},
};

pub const header_status_text_min_width: f32 = 180;
pub fn root(vertical: bool) ui.BoxStyle {
    return .{ .width = .fill(), .height = .fill(), .direction = if (vertical) .column else .row, .gap = gap, .flex_shrink = 0 };
}
pub fn pane(tokens: *const ui.ThemeTokens) ui.BoxStyle {
    var style = @import("shell_styles.zig").pane(tokens);
    style.background = ui.Color.TRANSPARENT;
    style.border.?.radius = 16;
    return style;
}
// A floating session must cover other sessions in the foreground. Replaying
// the tiled style would restore transparency and reset its absolute bounds.
pub fn floatingPaneTheme(node: *ui.Node, _: *const ui.ThemeTokens, allocator: @import("std").mem.Allocator) void {
    @import("shell_styles.zig").applyGlass(allocator, node, null);
    node.setStyleInline(allocator, .{
        .background = theme.baseColors().terminal.withAlpha(255),
        .shadow = theme.floatingPaneShadow(),
        .border = .{ .width = theme.glassRimWidth(), .color = theme.glassRim(), .radius = 16 },
    });
}

pub fn header() ui.BoxStyle {
    return .{
        .width = .fill(),
        .height = .{ .px = 34 },
        .flex_shrink = 0,
        .direction = .row,
        .align_items = .center,
        .gap = 0,
        .padding = .{ .left = 7, .right = 5, .top = 2, .bottom = 2 },
        .background = ui.Color.TRANSPARENT,
        .overflow_hidden = true,
    };
}
pub fn control() ui.BoxStyle {
    return .{ .width = .{ .px = 24 }, .height = .{ .px = 24 }, .flex_shrink = 0, .border = .{ .radius = 7 } };
}
pub fn label() ui.TextStyle {
    return .{ .font_size = 12, .color = theme.current().fg_2, .selectable = false, .text_overflow = .ellipsis };
}
pub fn tab(active: bool) ui.BoxStyle {
    return .{ .width = .{ .px = 148 }, .height = .{ .px = 32 }, .flex_shrink = 0, .direction = .row, .align_items = .center, .gap = 6, .padding = .{ .left = 10, .right = 4 }, .background = if (active) theme.current().surface_2 else theme.current().surface_1, .border = .{ .radius = 8 } };
}

// The existing 4pt gutter becomes an interactive native separator.
pub fn separator(vertical: bool) ui.BoxStyle {
    return .{ .width = if (vertical) .fill() else .{ .px = gap }, .height = if (vertical) .{ .px = gap } else .fill(), .flex_shrink = 0, .cursor = if (vertical) .ns_resize else .ew_resize, .hit_behavior = .@"opaque" };
}
