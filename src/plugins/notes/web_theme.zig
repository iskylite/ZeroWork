//! Shared WebKit theme token builder for Notes, external Markdown, and Scratchpad.
const std = @import("std");
const ui = @import("ui");
const web_surface = @import("web_surface.zig");
const S = @import("styles.zig");

pub const Options = struct {
    compact: bool = false,
    is_floating: bool = false,
    sidebar_only: bool = false,
    floating_sidebar_open: bool = false,
    dual_cards: bool = true,
    host_rail: bool = true,
    scratchpad: bool = false,
    external_file: bool = false,
};

pub fn build(opts: Options) web_surface.ThemeOptions {
    const mat = S.theme.materialParameters();
    const surface_style = S.theme.surfaceStyle();
    const high_contrast = ui.a11y.preferences.increaseContrast();
    const colors = S.theme.current();
    const base = S.theme.baseColors();
    const notes = S.theme.notesPreferences();
    const luma = @as(u32, base.app.r) * 299 + @as(u32, base.app.g) * 587 + @as(u32, base.app.b) * 114;
    const dark = luma < 128000;
    const is_matte = surface_style == .use_theme;
    const blur_l1: f32 = if (is_matte) 0 else @max(24.0, mat.blur);
    const blur_l2: f32 = if (is_matte) 0 else @max(18.0, mat.blur);
    const blur_l3: f32 = if (is_matte) 0 else @max(16.0, mat.blur);
    const glass_saturate: f32 = switch (surface_style) {
        .modern => 1.35,
        .blend_theme => 1.15,
        .use_theme => 1.0,
    };
    const l1_alpha: u8 = if (is_matte) 255 else if (mat.transparency > 0) @max(@as(u8, 128), @min(@as(u8, 232), S.theme.layerFinalAlpha(1))) else 236;
    const l2_alpha: u8 = if (is_matte) 255 else if (mat.transparency > 0) @max(@as(u8, 148), @min(@as(u8, 238), S.theme.layerFinalAlpha(2))) else 234;
    const l3_alpha: u8 = if (is_matte) 255 else if (mat.transparency > 0) @max(@as(u8, 168), @min(@as(u8, 242), S.theme.layerFinalAlpha(3))) else 238;
    const glass_rim = if (high_contrast)
        S.theme.glassRim()
    else if (is_matte)
        colors.border
    else
        ui.Color.WHITE.withAlpha(if (dark) 34 else 148);
    const sidebar_bg = if (!opts.is_floating or opts.sidebar_only)
        ui.Color.TRANSPARENT
    else if (is_matte)
        base.surface_1.withAlpha(if (dark) 92 else 110)
    else
        colors.surface_2.withAlpha(@max(@as(u8, 14), @as(u8, @intCast((@as(u16, colors.surface_2.a) * 140) / 255))));
    const pill_active = if (dark)
        colors.tab_on.withAlpha(242)
    else
        base.overlay.withAlpha(250);
    const reading_veil = if (!opts.is_floating and !opts.sidebar_only and !opts.scratchpad and !dark and mat.transparency > 0)
        base.terminal.withAlpha(38)
    else
        ui.Color.TRANSPARENT;
    var result: web_surface.ThemeOptions = .{
        .dark = dark,
        .compact = opts.compact,
        .surface_style = @tagName(surface_style),
        .increase_contrast = high_contrast,
        .bg = null,
        .sidebar_bg = sidebar_bg,
        .surface_card = colors.surface_2,
        .well = colors.well,
        .hover = colors.hover,
        .selection = @import("../../ui/sidebar_styles.zig").hostSelection(),
        .l1_bg = if (opts.scratchpad) ui.Color.TRANSPARENT else base.overlay.withAlpha(l1_alpha),
        .l2_bg = base.overlay.withAlpha(l2_alpha),
        .l3_bg = base.overlay.withAlpha(l3_alpha),
        .glass_rim = glass_rim,
        .shadow = colors.shadow,
        .blur_l1_px = blur_l1,
        .blur_l2_px = blur_l2,
        .blur_l3_px = blur_l3,
        .glass_saturate = glass_saturate,
        .card_radius_px = S.theme.radius.card(),
        .card_gap_px = S.shell_styles.layoutMetrics().gap,
        .ok = colors.ok,
        .accent_icon = colors.accent,
        .pill_track = S.shell_styles.tabCapsuleCoat(),
        .pill_active = pill_active,
        .reading_veil = reading_veil,
        .dual_cards = opts.dual_cards and !opts.is_floating and !opts.sidebar_only and !opts.scratchpad,
        .host_rail = opts.host_rail and !opts.is_floating and !opts.sidebar_only and !opts.scratchpad,
        .floating = opts.is_floating,
        .sidebar_only = opts.sidebar_only,
        .floating_sidebar_open = opts.is_floating and opts.floating_sidebar_open,
        .fg = colors.fg_1,
        .fg_muted = colors.fg_2,
        .fg_subtle = colors.fg_3,
        .accent = colors.accent_ink,
        .border = colors.border,
        .surface = colors.surface_1,
        .overlay = colors.overlay,
        .font_size_px = if (opts.scratchpad) @floatFromInt(std.math.clamp(notes.font_size -| 1, 12, 16)) else @floatFromInt(notes.font_size),
        .line_height = notes.line_height,
        .code_font_size_px = @floatFromInt(notes.code_font_size),
        .page_width_mode = if (opts.scratchpad) null else @tagName(notes.page_width),
        .page_width_px = if (opts.scratchpad) null else notes.page_width_px,
        .max_width_css = if (opts.scratchpad) "none" else null,
        .heading_numbering = if (opts.scratchpad) false else if (opts.external_file) null else notes.heading_numbering,
        .toc_mode = if (opts.scratchpad) "hidden" else @tagName(notes.toc_mode),
        .code_wrap = notes.code_wrap,
    };
    result.setFontSans(notes.fontFamily());
    result.setFontMono(notes.codeFontFamily());
    return result;
}

test "web_theme applies notes defaults (wide 1240px) and scratchpad overrides" {
    const prev = S.theme.notesPreferences();
    defer _ = S.theme.setNotesPreferences(.{
        .font_family = prev.fontFamily(),
        .font_size = prev.font_size,
        .line_height = prev.line_height,
        .code_font_sync_terminal = false,
        .code_font_family = prev.codeFontFamily(),
        .code_font_size = prev.code_font_size,
        .page_width = prev.page_width,
        .page_width_px = prev.page_width_px,
        .heading_numbering = prev.heading_numbering,
        .toc_mode = prev.toc_mode,
        .code_wrap = prev.code_wrap,
        .default_mode = prev.default_mode,
    }, prev.codeFontFamily());

    _ = S.theme.setNotesPreferences(.{}, "Fira Code");
    const std_opts = build(.{});
    try std.testing.expectEqualStrings("wide", std_opts.page_width_mode.?);
    try std.testing.expectEqual(@as(f32, 15), std_opts.font_size_px.?);
    try std.testing.expectEqualStrings("Fira Code", std_opts.font_mono_buf[0..std_opts.font_mono_len]);
    try std.testing.expectEqual(true, std_opts.heading_numbering.?);
    try std.testing.expectEqualStrings("rail", std_opts.toc_mode.?);

    const ext_opts = build(.{ .external_file = true });
    try std.testing.expect(ext_opts.heading_numbering == null);
    try std.testing.expectEqualStrings("wide", ext_opts.page_width_mode.?);

    const sp_opts = build(.{ .compact = true, .scratchpad = true });
    try std.testing.expectEqualStrings("none", sp_opts.max_width_css.?);
    try std.testing.expectEqual(false, sp_opts.heading_numbering.?);
    try std.testing.expectEqualStrings("hidden", sp_opts.toc_mode.?);
}
