const ui = @import("ui");
const theme = @import("../../ui/app_theme.zig");

pub const tool_size: f32 = 24;
pub const bookmark_gap: f32 = 4;
pub const bookmark_min: f32 = 74;
pub const bookmark_max: f32 = 104;
pub const strip_max: f32 = 328;

pub fn chromeShell() ui.BoxStyle {
    const colors = theme.current();
    return .{
        .width = .fill(),
        .flex_shrink = 0,
        .direction = .column,
        .overflow = .hidden,
        .background = colors.surface_1,
        .glass = theme.chromeIslandGlass(),
        .border = .{ .width = theme.glassRimWidth(), .radius = 10, .color = theme.glassRim() },
    };
}

pub fn tabStrip() ui.BoxStyle {
    const colors = theme.current();
    return .{
        .width = .fill(),
        .height = .{ .px = 28 },
        .flex_shrink = 0,
        .direction = .row,
        .align_items = .center,
        .gap = 4,
        .padding = .{ .left = 6, .right = 6, .top = 2, .bottom = 2 },
        .background = colors.well.withAlpha(110),
    };
}

pub fn tabItem(active: bool) ui.BoxStyle {
    const colors = theme.current();
    return .{
        .width = .{ .fit = .{} },
        .min_width = 88,
        .max_width = 210,
        .height = .{ .px = 24 },
        .flex_shrink = 1,
        .direction = .row,
        .align_items = .center,
        .gap = 4,
        .padding = .{ .left = 8, .right = 4 },
        .background = if (active) colors.surface_1 else colors.well.withAlpha(90),
        .border = .{
            .width = if (active) 1 else 0,
            .radius = 7,
            .color = if (active) colors.border else ui.Color.TRANSPARENT,
        },
    };
}

pub fn toolbar() ui.BoxStyle {
    const colors = theme.current();
    return .{
        .width = .fill(),
        .height = .{ .px = 32 },
        .flex_shrink = 0,
        .direction = .row,
        .align_items = .center,
        .gap = 4,
        .padding = .{ .left = 6, .right = 6 },
        .background = colors.surface_1,
    };
}

pub fn bookmarkBar() ui.BoxStyle {
    const colors = theme.current();
    return .{
        .width = .fill(),
        .height = .{ .px = 26 },
        .flex_shrink = 0,
        .direction = .row,
        .align_items = .center,
        .gap = 4,
        .padding = .{ .left = 6, .right = 6 },
        .background = colors.well.withAlpha(70),
    };
}

pub fn address(focused: bool) ui.BoxStyle {
    return .{
        .width = .fill(),
        .min_width = 132,
        .height = .{ .px = 24 },
        .direction = .row,
        .align_items = .center,
        .gap = 5,
        .padding = .{ .left = 7, .right = 2 },
        .background = theme.current().well,
        .border = .{ .radius = 7, .width = if (focused) 1.5 else 0, .color = theme.current().accent_ink },
    };
}

pub fn document() ui.BoxStyle {
    return .{
        .width = .fill(),
        .height = .fill(),
        .min_height = 0,
        .overflow = .hidden,
        .align_items = .center,
        .justify = .center,
        .background = theme.current().surface_2,
        .border = .{ .radius = 10 },
    };
}

pub fn tool() ui.BoxStyle {
    return .{
        .width = .{ .px = tool_size },
        .height = .{ .px = tool_size },
        .min_width = tool_size,
        .flex_shrink = 0,
        .padding = ui.Padding.ZERO,
        .border = .{ .radius = 6 },
    };
}

pub fn toolHover() ?ui.BoxStyle {
    return .{ .background = theme.current().hover };
}

pub fn bookmark(width: f32, selected: bool) ui.BoxStyle {
    const colors = theme.current();
    return .{
        .width = .{ .px = width },
        .height = .{ .px = 20 },
        .flex_shrink = 0,
        .overflow = .hidden,
        .padding = .{ .left = 7, .right = 7 },
        .background = if (selected) colors.selection else colors.well,
        .border = .{ .radius = 5 },
    };
}

pub fn popupBadge() ui.BoxStyle {
    const colors = theme.current();
    return .{
        .width = .{ .fit = .{} },
        .height = .{ .px = 18 },
        .flex_shrink = 0,
        .padding = .{ .left = 6, .right = 6 },
        .background = colors.well,
        .border = .{ .radius = 9 },
    };
}

pub fn menuRow() ui.BoxStyle {
    return .{
        .width = .fill(),
        .height = .{ .px = 30 },
        .flex_shrink = 0,
        .overflow = .hidden,
        .justify = .start,
        .padding = .{ .left = 9, .right = 9 },
        .font_size = 12,
        .gap = 8,
    };
}

pub fn popover() ui.BoxStyle {
    const colors = theme.current();
    return .{
        .background = colors.overlay.withAlpha(255),
        .border = .{ .width = 1, .radius = 10, .color = colors.border },
        .shadow = theme.floatingShadow(),
    };
}
