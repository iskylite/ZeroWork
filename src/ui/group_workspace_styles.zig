const ui = @import("ui");
const theme = @import("app_theme.zig");
const shell = @import("shell_styles.zig");
pub fn gap() f32 {
    return shell.layoutMetrics().gap;
}

pub const dark_idle_canvas = ui.Color.hex(0x1a1e24);
pub const dark_idle_text = ui.Color.hex(0xb9c3ce);
pub const dark_idle_cursor = ui.Color.hex(0x939eab);
pub const dark_focus = ui.Color.hex(0x79dfb6);

pub fn focusRim(active: bool) ui.Color {
    if (ui.a11y.preferences.increaseContrast()) return if (active) dark_focus else shell.workspaceBorder().color;
    return ui.Color.hex(if (active) 0x608e82 else 0x393e45);
}

// Native vector geometry mirrors the two offset rounded windows in the pane SVG.
// Keep the front window opaque by omitting the covered part of the back outline.
const ir = @import("icon_ir");
const back = [_]ir.Point{
    .{ .x = 6, .y = 17 },     .{ .x = 4, .y = 17 },    .{ .x = 2.6, .y = 16.4 }, .{ .x = 2, .y = 15 },
    .{ .x = 2, .y = 5 },      .{ .x = 2.6, .y = 3.6 }, .{ .x = 4, .y = 3 },      .{ .x = 16, .y = 3 },
    .{ .x = 17.4, .y = 3.6 }, .{ .x = 18, .y = 5 },    .{ .x = 18, .y = 7 },
};
const front = [_]ir.Point{
    .{ .x = 6, .y = 9 },      .{ .x = 6.6, .y = 7.6 }, .{ .x = 8, .y = 7 },      .{ .x = 20, .y = 7 },
    .{ .x = 21.4, .y = 7.6 }, .{ .x = 22, .y = 9 },    .{ .x = 22, .y = 19 },    .{ .x = 21.4, .y = 20.4 },
    .{ .x = 20, .y = 21 },    .{ .x = 8, .y = 21 },    .{ .x = 6.6, .y = 20.4 }, .{ .x = 6, .y = 19 },
};
pub const float_windows: ir.Asset = .{
    .svg_data =
    \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" stroke="currentColor" stroke-width="2" stroke-linecap="round" fill="none"><path d="M6 17H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h12a2 2 0 0 1 2 2v2"/><rect x="6" y="7" width="16" height="14" rx="2"/></svg>
    ,
    .default_width = 24,
    .default_height = 24,
    .icon_id = 60026,
    .reps = &.{.{ .size = 24, .view_width = 24, .view_height = 24, .shapes = &.{.{ .contours = &.{ .{ .points = &back, .closed = false }, .{ .points = &front, .closed = true } }, .stroke_width = 2 }} }},
};

pub const header_status_text_min_width: f32 = 180;
pub fn root(vertical: bool) ui.BoxStyle {
    return .{ .width = .fill(), .height = .fill(), .direction = if (vertical) .column else .row, .gap = 0, .flex_shrink = 0 };
}
pub fn pane(tokens: *const ui.ThemeTokens) ui.BoxStyle {
    var style = shell.pane(tokens);
    style.background = ui.Color.TRANSPARENT;
    return style;
}
// Sample the window backdrop, never the terminal text in the current target.
// Reapply only paint on theme changes to preserve the user's floating bounds.
pub fn floatingPaneTheme(node: *ui.Node, _: *const ui.ThemeTokens, allocator: @import("std").mem.Allocator) void {
    const glass: ?ui.GlassParams = if (theme.surfaceStyle() == .use_theme) null else theme.floatingTerminalGlass();
    @import("layer_materials.zig").card(node, .floating_terminal);
    shell.applyGlass(allocator, node, glass);
    node.setStyleInline(allocator, .{
        // Seed the first frame. The material policy resolves depth and overlap.
        .background = theme.baseColors().terminal.withAlpha(theme.layerAlpha(1)),
        .shadow = shell.terminalShadow(true),
        .border = shell.workspaceBorder(),
        .outline = shell.workspaceOutline(),
        .shape = shell.workspaceCardShape(),
        .inset_shadow = shell.cardHighlight(),
    });
}

pub fn header() ui.BoxStyle {
    return .{
        .width = .fill(),
        .height = .{ .px = 32 },
        .flex_shrink = 0,
        .direction = .row,
        .align_items = .center,
        .gap = 0,
        .padding = .{ .left = 10, .right = 8, .top = 5, .bottom = 5 },
        .background = ui.Color.TRANSPARENT,
        .overflow_hidden = true,
    };
}
pub fn control() ui.BoxStyle {
    return .{ .width = .{ .px = 22 }, .height = .{ .px = 22 }, .flex_shrink = 0, .border = .{ .radius = 6 } };
}
pub fn label() ui.TextStyle {
    return .{ .font_size = 12, .color = theme.current().fg_2, .selectable = false, .text_overflow = .ellipsis };
}
pub fn tab(active: bool) ui.BoxStyle {
    return .{ .width = .{ .px = 148 }, .height = .{ .px = 32 }, .flex_shrink = 0, .direction = .row, .align_items = .center, .gap = 6, .padding = .{ .left = 10, .right = 4 }, .background = if (active) theme.current().surface_2 else theme.current().surface_1, .border = .{ .radius = 8 } };
}

// The full gutter remains a resize target.
pub fn separator(comptime vertical: bool) fn (*const ui.ThemeTokens) ui.BoxStyle {
    return struct {
        fn style(_: *const ui.ThemeTokens) ui.BoxStyle {
            const spacing = gap();
            return .{ .width = if (vertical) .fill() else .{ .px = spacing }, .height = if (vertical) .{ .px = spacing } else .fill(), .flex_shrink = 0, .cursor = if (vertical) .ns_resize else .ew_resize, .hit_behavior = .@"opaque" };
        }
    }.style;
}
