const ui = @import("ui");
pub const theme = @import("app_theme.zig");
const search_glass = @import("search_glass.zig");

pub const width: f32 = 560;
pub const margin: f32 = 16;
pub const search_height: f32 = 48;
pub const mode_height: f32 = 30;
pub const row_height: f32 = 42;
pub const visible_rows: usize = 8;

pub const ButtonStyle = @FieldType(ui.widgets.ControlShellConfig, "style");

pub fn panel(w: f32, h: f32) ui.BoxStyle {
    return .{
        .width = .{ .px = w },
        .height = .{ .px = h },
        .direction = .column,
        .background = search_glass.readableCoat(theme.current().overlay, 220),
        .glass = theme.floatingPaneGlass(),
        .border = .{ .width = theme.glassRimWidth(), .color = theme.glassRim(), .radius = theme.radius.dialog },
        .shadows = ui.ShadowList.of(&.{theme.floatingPaneShadow()}),
        .overflow = .hidden,
        .flex_shrink = 0,
    };
}

pub fn body() ui.BoxStyle {
    return .{ .width = .fill(), .height = .fill(), .direction = .column, .gap = 8, .padding = ui.Padding.all(12), .min_height = 0 };
}

pub fn search() ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = search_height }, .padding = .{ .left = 8, .right = 8 }, .background = ui.Color.TRANSPARENT, .border = .{ .width = 0 }, .flex_shrink = 0, .min_width = 0 };
}

pub fn modeTray() ui.BoxStyle {
    return .{
        .width = .{ .fit = .{} },
        .max_width = 536,
        .direction = .row,
        .flex_wrap = .wrap,
        .gap = 3,
        .padding = ui.Padding.all(3),
        .background = theme.popupInset(),
        .border = .{ .radius = 18 },
        .flex_shrink = 0,
        .min_width = 0,
    };
}

pub fn modeButton(selected: bool) ButtonStyle {
    var paint: ButtonStyle = if (selected) .{ .background = theme.popupSelection(), .border = .{ .width = theme.glassRimWidth(), .color = theme.glassRim(), .radius = 15 } } else .{ .background = ui.Color.TRANSPARENT };
    paint.height = .{ .px = mode_height };
    paint.padding = .{ .left = 9, .right = 9 };
    paint.corner_radius = 15;
    paint.font_size = 11.5;
    paint.font_weight = if (selected) 600 else 400;
    paint.text_color = if (selected) theme.current().fg_1 else theme.current().fg_2;
    paint.flex_shrink = 0;
    return paint;
}

pub fn list() ui.BoxStyle {
    return .{ .width = .fill(), .height = .fill(), .flex = 1, .min_height = 0, .min_width = 0, .flex_shrink = 1 };
}

pub fn row(selected: bool) ButtonStyle {
    return .{
        .width = .fill(),
        .height = .{ .px = row_height - 2 },
        .padding = .{ .left = 9, .right = 9 },
        .direction = .row,
        .align_items = .center,
        .justify = .start,
        .gap = 9,
        // A solid readable coat keeps the selected row visible. A glass coat on
        // top of it would attenuate the selection to a third of its alpha, which
        // is what made the highlighted candidate disappear.
        .background = if (selected) search_glass.readableCoat(theme.popupSelection(), 225) else ui.Color.TRANSPARENT,
        .glass = null,
        .corner_radius = 10,
        .border_width = 0,
        .min_width = 0,
        .flex_shrink = 0,
    };
}

pub fn hover() ButtonStyle {
    return .{ .background = theme.states().hover };
}

pub fn text(secondary: bool) ui.TextStyle {
    return .{
        .font_size = if (secondary) 10.5 else 12.5,
        .font_weight = if (secondary) 400 else 500,
        .line_height = 1.25,
        .color = if (secondary) theme.current().fg_2 else theme.current().fg_1,
        .selectable = false,
        .text_overflow = .ellipsis,
    };
}

pub fn shortcut() ui.BoxStyle {
    return .{ .height = .{ .px = 20 }, .padding = .{ .left = 6, .right = 6 }, .align_items = .center, .justify = .center, .background = theme.popupInset(), .border = .{ .radius = 5 }, .flex_shrink = 0 };
}
