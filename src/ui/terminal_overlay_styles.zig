//! Built-in `@` command catalogue, parameter popover and history completion
//! styles aligned with docs/UI_V4/builtin-commands.svg and global theme tokens.
const ui = @import("ui");
const theme = @import("app_theme.zig");
const completion = @import("completion.zig");

pub const catalogue_width: f32 = 520;
pub const catalogue_padding: f32 = 12;
pub const catalogue_gap: f32 = 6;
pub const catalogue_header_height: f32 = 26;
pub const catalogue_viewport_height: f32 = 266;
pub const catalogue_footer_height: f32 = 22;
pub const catalogue_row_height: f32 = 30;
pub const catalogue_row_gap: f32 = 2;
pub const catalogue_row_pitch: f32 = catalogue_row_height + catalogue_row_gap;
pub const catalogue_group_height: f32 = 18;
pub const catalogue_chrome_height: f32 = 2 * catalogue_padding + 2 * catalogue_gap + catalogue_header_height + catalogue_footer_height;

pub const param_width: f32 = 348;
pub const param_header_height: f32 = 26;
pub const param_footer_height: f32 = 20;
pub const param_row_height: f32 = 34;
pub const param_row_gap: f32 = 2;
pub const param_row_pitch: f32 = param_row_height + param_row_gap;

pub fn cataloguePanel() ui.BoxStyle {
    const c = theme.current();
    return .{
        .position = .absolute,
        .width = .{ .px = catalogue_width },
        .direction = .column,
        .gap = catalogue_gap,
        .padding = ui.Padding.all(catalogue_padding),
        .background = @import("search_glass.zig").readableCoat(c.overlay, 220),
        .glass = theme.popoverGlass(),
        .border = .{ .width = theme.glassRimWidth(), .color = theme.glassRim(), .radius = theme.radius.popover },
        .shadow = theme.floatingPaneShadow(),
        .overflow_hidden = true,
        .min_width = 0,
        .min_height = 0,
        .z_index = 30,
        .inset = .{ .left = .{ .px = 0 }, .top = .{ .px = 0 } },
    };
}
pub fn catalogueHeader() ui.BoxStyle {
    return .{
        .width = .fill(),
        .height = .{ .px = catalogue_header_height },
        .direction = .row,
        .align_items = .center,
        .gap = catalogue_gap,
        .padding = .{ .bottom = 4 },
        .border_bottom_width = 1,
        .border_bottom_color = theme.current().border.withAlpha(110),
        .flex_shrink = 0,
        .min_width = 0,
    };
}
pub fn catalogueFooter() ui.BoxStyle {
    return .{
        .width = .fill(),
        .height = .{ .px = catalogue_footer_height },
        .direction = .row,
        .align_items = .center,
        .gap = 6,
        .padding = .{ .top = 4 },
        .border_top_width = 1,
        .border_top_color = theme.current().border.withAlpha(110),
        .flex_shrink = 0,
        .min_width = 0,
    };
}
pub fn catalogueTitle() ui.TextStyle {
    return .{ .font_size = 12, .font_weight = 600, .line_height = 1.4, .color = theme.current().fg_1, .selectable = false, .text_overflow = .ellipsis };
}
pub fn catalogueSubtitle() ui.TextStyle {
    return .{ .font_size = 10, .font_weight = 400, .line_height = 1.4, .color = theme.current().fg_3, .selectable = false, .text_overflow = .ellipsis };
}
pub fn catalogueHint() ui.TextStyle {
    return .{ .font_size = 10, .font_weight = 400, .line_height = 1.5, .color = theme.current().fg_2, .selectable = false, .text_overflow = .ellipsis };
}
// A complete short count may paint into the footer's spare space. It must
// not enter the single-line ellipsis path on fractional glyph-width rounding.
pub fn catalogueCount() ui.TextStyle {
    var value = catalogueHint();
    value.text_overflow = .clip;
    return value;
}
pub fn catalogueRows() ui.BoxStyle {
    return .{ .width = .fill(), .direction = .column, .gap = catalogue_row_gap, .padding = .{ .right = 6 }, .min_width = 0, .flex_shrink = 0 };
}
pub fn catalogueGroupRow() ui.BoxStyle {
    return .{
        .width = .fill(),
        .height = .{ .px = catalogue_group_height },
        .direction = .row,
        .align_items = .center,
        .padding = .{ .left = 8, .right = 8, .top = 2 },
        .flex_shrink = 0,
        .min_width = 0,
    };
}
pub fn catalogueGroupText() ui.TextStyle {
    return .{ .font_size = 9.5, .font_weight = 600, .line_height = 1.3, .color = theme.current().fg_3, .selectable = false, .text_overflow = .ellipsis };
}
pub fn catalogueRow(selected: bool, hovered: bool) ui.BoxStyle {
    return .{
        .width = .fill(),
        .height = .{ .px = catalogue_row_height },
        .direction = .row,
        .align_items = .center,
        .gap = 6,
        .padding = .{ .left = 8, .right = 8 },
        .background = rowStateBackground(selected, hovered),
        .border = .{ .radius = 7 },
        .flex_shrink = 0,
        .min_width = 0,
    };
}
pub fn catalogueIcon() ui.Style {
    return .{ .width = .{ .px = 14 }, .height = .{ .px = 14 }, .flex_shrink = 0 };
}
pub fn catalogueName() ui.TextStyle {
    return .{ .font_size = 11, .font_weight = 600, .line_height = 18.0 / 11.0, .color = theme.current().accent_ink, .use_monospace_font = true, .selectable = false, .text_overflow = .ellipsis };
}
pub fn catalogueSignature() ui.TextStyle {
    return .{ .font_size = 10, .font_weight = 400, .line_height = 18.0 / 10.0, .color = theme.current().fg_3, .use_monospace_font = true, .selectable = false, .text_overflow = .ellipsis };
}
pub fn catalogueDescription() ui.TextStyle {
    return .{ .font_size = 11, .font_weight = 400, .line_height = 18.0 / 11.0, .color = theme.current().fg_1, .selectable = false, .text_overflow = .ellipsis };
}
pub fn statePill(active: bool) ui.BoxStyle {
    const c = theme.current();
    return .{
        .height = .{ .px = 18 },
        .padding = .{ .left = 6, .right = 6 },
        .direction = .row,
        .align_items = .center,
        .gap = 4,
        .background = if (active) c.accent.withAlpha(34) else theme.popupInset(),
        .border = .{ .radius = 9 },
        .flex_shrink = 0,
    };
}
pub fn statePillDot() ui.BoxStyle {
    return .{ .width = .{ .px = 5 }, .height = .{ .px = 5 }, .background = theme.current().accent, .border = .{ .radius = 2.5 }, .flex_shrink = 0 };
}
pub fn statePillText(active: bool) ui.TextStyle {
    const c = theme.current();
    return .{ .font_size = 9.5, .font_weight = 500, .line_height = 1.2, .color = if (active) c.accent_ink else c.fg_2, .selectable = false };
}

pub fn parameterPanel() ui.BoxStyle {
    const c = theme.current();
    return .{
        .position = .absolute,
        .width = .{ .px = param_width },
        .direction = .column,
        .gap = 5,
        .padding = ui.Padding.all(10),
        .background = @import("search_glass.zig").readableCoat(c.overlay, 220),
        .glass = theme.popoverGlass(),
        .border = .{ .width = theme.glassRimWidth(), .color = theme.glassRim(), .radius = theme.radius.popover },
        .shadow = theme.floatingPaneShadow(),
        .z_index = 35,
        .hit_behavior = .@"opaque",
        .overflow_hidden = true,
    };
}
pub fn parameterHeader() ui.BoxStyle {
    return .{
        .width = .fill(),
        .height = .{ .px = param_header_height },
        .direction = .row,
        .align_items = .center,
        .gap = 6,
        .padding = .{ .left = 4, .right = 4, .bottom = 4 },
        .border_bottom_width = 1,
        .border_bottom_color = theme.current().border.withAlpha(110),
        .flex_shrink = 0,
        .min_width = 0,
    };
}
pub fn parameterFooter() ui.BoxStyle {
    return .{
        .width = .fill(),
        .height = .{ .px = param_footer_height },
        .direction = .row,
        .align_items = .center,
        .padding = .{ .left = 4, .right = 4, .top = 4 },
        .border_top_width = 1,
        .border_top_color = theme.current().border.withAlpha(110),
        .flex_shrink = 0,
        .min_width = 0,
    };
}

pub fn panelPaint() ui.BoxStyle {
    const c = theme.current();
    return .{
        .background = @import("search_glass.zig").readableCoat(c.overlay, 220),
        .glass = theme.popoverGlass(),
        .border_color = theme.glassRim(),
        .shadow = theme.floatingPaneShadow(),
    };
}

pub fn rowBackground(selected: bool) ui.Color {
    return if (selected) @import("search_glass.zig").readableCoat(theme.popupSelection(), 225) else ui.Color.TRANSPARENT;
}

pub fn rowStateBackground(selected: bool, hovered: bool) ui.Color {
    if (selected) return rowBackground(true);
    if (hovered) return theme.states().hover;
    return ui.Color.TRANSPARENT;
}

pub fn badgeForeground(source: completion.Source) ui.Color {
    const c = theme.current();
    return switch (source) {
        .history => c.ok_ink,
        .path => c.accent_ink,
        .builtin => c.fg_2,
    };
}

pub fn badgeBackground(source: completion.Source) ui.Color {
    const c = theme.current();
    return switch (source) {
        .history => c.ok.withAlpha(26),
        .path => c.accent.withAlpha(26),
        .builtin => c.surface_2,
    };
}

pub fn timestampText(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 11, .line_height = 2, .color = theme.current().fg_2, .use_monospace_font = true, .wrap = .none };
}
