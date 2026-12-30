//! Live Bridge readback: session-mvdcsln0-2cvyti / page214:329905.
//! Theme340:1023115; font236:528529; image355:1291651 current540:*.
const ui = @import("ui");
pub const base = @import("../settings_styles.zig");
pub const theme = base.theme;
pub const ButtonStyle = base.ButtonStyle;
pub const g = struct {
    pub const gap: f32 = 6;
    pub const card_padding: f32 = 10;
    pub const card_radius: f32 = base.theme.radius.inset_card;
    pub const row: f32 = 52;
    pub const control: f32 = 32;
    pub const control_width: f32 = 220;
    pub const font_control_width: f32 = 240;
    pub const icon: f32 = 16;
    pub const tile_height: f32 = 56;
    pub const thumbnail_width: f32 = 40;
    pub const thumbnail_height: f32 = 28;
    pub const material_row: f32 = 32;
    pub const material_label: f32 = 140;
    pub const material_number: f32 = 100;
};
pub fn terminalPreview() ui.BoxStyle {
    return .{
        .width = .fill(),
        .height = .{ .px = 108 },
        .min_width = 0,
        .flex_shrink = 0,
        .direction = .column,
        .border = .{ .width = 1, .radius = 10 },
        .overflow = .hidden,
        .overflow_hidden = true,
    };
}
pub fn materialChoice() ButtonStyle {
    return .{
        .width = .{ .grow = .{} },
        .height = .{ .px = 90 },
        .padding = ui.Padding.all(6),
        .corner_radius = 10,
        .border_width = 1,
    };
}

pub fn materialChoicePaint(selected: bool) ui.BoxStyle {
    const c = theme.current();
    return .{
        .background = if (selected) theme.popupSelection() else theme.states().control,
        .border = .{ .radius = 10, .width = if (selected) 1.25 else 1, .color = if (selected) c.accent_ink else c.well_border },
    };
}

const MaterialPreviewColors = struct {
    window: ui.Color,
    toolbar: ui.Color,
    sidebar: ui.Color,
    terminal: ui.Color,
    edge: ui.Color,
    ink: ui.Color,
    accent: ui.Color,
    radius: f32,
};

pub fn materialPreviewColors(tokens: @import("../theme_registry.zig").UiTokens, mode: theme.SurfaceStyle) MaterialPreviewColors {
    const window = ui.Color.hex(@intCast(tokens.app >> 8));
    const sidebar = ui.Color.hex(@intCast(tokens.surface_1 >> 8));
    const toolbar = ui.Color.hex(@intCast(tokens.surface_2 >> 8));
    const terminal = ui.Color.hex(@intCast(tokens.terminal >> 8));
    const accent = ui.Color.hex(@intCast(tokens.accent >> 8));
    const ink = ui.Color.hex(@intCast(tokens.fg_2 >> 8));
    const edge = ui.Color.hex(@intCast(tokens.border >> 8));
    const tint: f32 = switch (mode) {
        .modern => 0.27,
        .blend_theme => 0.10,
        .use_theme => 0,
    };
    return .{
        .window = ui.Color.lerp(window, accent, tint),
        .toolbar = ui.Color.lerp(toolbar, ink, tint * 0.65),
        .sidebar = ui.Color.lerp(sidebar, accent, tint * 0.6),
        .terminal = ui.Color.lerp(terminal, accent, tint * 0.3),
        .edge = ui.Color.lerp(edge, ink, tint),
        .ink = ink,
        .accent = accent,
        .radius = if (mode == .use_theme) 2 else 4,
    };
}
pub fn column(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .column, .gap = g.gap, .flex_shrink = 0, .min_width = 0 };
}
pub const card = base.section;
pub const header = base.sectionHeader;
pub const label = base.label;
pub const value = base.value;
pub const note = base.note;
pub const errorNote = base.errorNote;
pub fn pageTitle(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 13, .font_weight = 600, .line_height = 20.0 / 13.0, .color = theme.current().fg_1 };
}
pub fn row(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .min_height = g.row, .padding = .{ .top = 10, .bottom = 10 }, .direction = .row, .align_items = .center, .gap = 16, .flex_shrink = 0, .min_width = 0 };
}
pub fn labelGroup(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .flex = 1, .min_width = 0, .direction = .column, .gap = 3, .align_items = .start };
}
pub fn control(width: f32, height: f32) ButtonStyle {
    const c = theme.current();
    const border = base.inputBorder(false, false);
    return .{ .width = .{ .px = width }, .height = .{ .px = height }, .background = base.inputFill(), .text_color = c.fg_1, .font_size = 11.5, .font_weight = 400, .padding = .{ .left = 10, .right = 8 }, .corner_radius = 7, .border_width = border.width, .border_color = border.color, .flex_shrink = 0 };
}
pub fn field(width: f32, height: f32) ui.BoxStyle {
    return .{ .width = .{ .px = width }, .height = .{ .px = height }, .min_width = 0, .background = base.inputFill(), .padding = .{ .left = 10, .right = 8 }, .border = base.inputBorder(false, false), .flex_shrink = 0 };
}
pub fn plainButton(width: f32, height: f32, selected: bool) ButtonStyle {
    const c = theme.current();
    return .{ .width = .{ .px = width }, .height = .{ .px = height }, .padding = .ZERO, .background = if (selected) theme.popupSelection() else ui.Color.TRANSPARENT, .text_color = if (selected) c.accent_ink else c.fg_2, .corner_radius = 7, .border_width = 0, .font_size = 10.5, .font_weight = 400 };
}
pub fn menu(width: f32, padding: f32, gap: f32) ui.BoxStyle {
    const c = theme.current();
    return .{ .width = .{ .px = width }, .height = .{ .fit = .{} }, .direction = .column, .gap = gap, .padding = .{ .left = padding, .right = padding, .top = padding, .bottom = padding }, .background = c.overlay, .border = .{ .width = 0, .radius = 14 }, .shadow = .{ .blur = 28, .offset_y = 10, .color = c.shadow } };
}
pub fn menuRow(height: f32, selected: bool) ButtonStyle {
    var s = plainButton(200, height, selected);
    s.width = .fill();
    s.padding = .{ .left = 8, .right = 8 };
    s.font_size = 12;
    s.text_color = theme.current().fg_1;
    s.direction = .row;
    s.justify = .start;
    s.align_items = .center;
    s.gap = 6;
    return s;
}
pub fn notice(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 28 }, .direction = .row, .align_items = .center, .gap = 6, .flex_shrink = 0 };
}
pub const tuneInput = base.tuneInput;
pub fn thumbnail(background: ui.Color) ui.BoxStyle {
    return .{ .width = .{ .px = g.thumbnail_width }, .height = .{ .px = g.thumbnail_height }, .direction = .row, .align_items = .center, .gap = 2, .padding = .{ .left = 3, .right = 3 }, .background = background, .border = .{ .radius = 5 }, .flex_shrink = 0 };
}
pub fn dismissedTheme(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 44 }, .direction = .row, .align_items = .center, .gap = 8, .padding = .{ .left = 8, .right = 8 }, .background = theme.current().surface_2, .border = .{ .radius = 7 }, .flex_shrink = 0 };
}
pub fn previewBadge(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .{ .px = 88 }, .height = .{ .px = 22 }, .direction = .row, .align_items = .center, .justify = .center, .background = theme.popupSelection(), .border = .{ .radius = 6 }, .flex_shrink = 0 };
}
pub fn tile(width: f32, selected: bool) ButtonStyle {
    var s = plainButton(width, g.tile_height, selected);
    s.background = if (selected) base.selectionBackground(false) else theme.current().well;
    s.corner_radius = 8;
    s.direction = .row;
    s.align_items = .center;
    s.justify = .start;
    s.padding = .{ .left = 8, .right = 30 };
    s.gap = 8;
    return s;
}
pub fn tileTitle(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 10.5, .font_weight = 500, .line_height = 15.0 / 10.5, .color = theme.current().fg_1, .text_overflow = .ellipsis };
}
pub fn tileIdentity(_: *const ui.ThemeTokens) ui.TextStyle {
    return .{ .font_size = 9.5, .line_height = 14.0 / 9.5, .color = theme.current().fg_2, .text_overflow = .ellipsis };
}
pub fn materialRow(_: *const ui.ThemeTokens) ui.BoxStyle {
    var s = row(undefined);
    s.height = .{ .px = 32 };
    s.min_height = 32;
    s.padding = .ZERO;
    s.gap = 6;
    return s;
}
pub fn previewBar(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .px = 48 }, .direction = .row, .align_items = .center, .padding = .{ .left = 12, .right = 12 }, .gap = 8, .background = theme.current().overlay, .border = .{ .radius = 14 }, .flex_shrink = 0 };
}

pub fn backgroundPair(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .row, .flex_wrap = .wrap, .gap = 16, .padding = .{ .top = 4, .bottom = 8 }, .flex_shrink = 0, .min_width = 0 };
}
pub fn backgroundField(_: *const ui.ThemeTokens) ui.BoxStyle {
    return .{ .width = .{ .px = 280 }, .height = .{ .px = 32 }, .flex_shrink = 0, .direction = .row, .align_items = .center, .gap = 8 };
}

pub fn stripSwatches() ui.BoxStyle {
    return .{ .width = .fill(), .height = .fill(), .direction = .row, .align_items = .center, .gap = 3, .min_width = 0 };
}
pub fn stripSwatch(color: ui.Color) ui.BoxStyle {
    return .{ .width = .{ .px = 12 }, .height = .{ .px = 18 }, .background = color, .border = .{ .width = 0.5, .color = theme.current().border, .radius = 2 }, .flex_shrink = 0 };
}

pub fn stripFavorite(selected: bool) ButtonStyle {
    var style = plainButton(18, 18, selected);
    style.background = if (selected) theme.popupSelection() else theme.current().well;
    style.corner_radius = 5;
    return style;
}
