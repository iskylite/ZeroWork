//! Component state colors are part of the theme, never per-page color fixes.
//! Builtins and imported palettes use the same derivation and contrast policy.
const std = @import("std");
const ui = @import("ui");

pub const text_min: f64 = 4.5;
/// Four-step interaction ladder. Each floor is measured on the colour that
/// actually renders: state fills carry their material alpha, so a ratio checked
/// at 255 and then attenuated by 18-36% is not the ratio a user sees.
pub const hover_min: f64 = 1.18;
pub const pressed_min: f64 = 1.28;
pub const selected_min: f64 = 1.35;
pub const selected_hover_min: f64 = 1.03;
pub const focus_min: f64 = 1.15;
/// Legacy floor kept for callers that only need "distinguishable at all".
pub const state_min: f64 = 1.12;
pub const hover_amount: f32 = 0.09;
pub const pressed_amount: f32 = 0.18;
pub const graphic_min: f64 = 3.0;

pub const Palette = struct {
    control: ui.Color,
    action: ui.Color,
    disabled: ui.Color,
    hover: ui.Color,
    pressed: ui.Color,
    focus: ui.Color,
    selected: ui.Color,
    selected_hover: ui.Color,
    drop_target: ui.Color,
    primary: ui.Color,
    primary_to: ui.Color,
    primary_hover: ui.Color,
    primary_hover_to: ui.Color,
    primary_pressed: ui.Color,
    primary_pressed_to: ui.Color,
    primary_ink: ui.Color,
    danger: ui.Color,
    danger_hover: ui.Color,
    danger_pressed: ui.Color,
    danger_ink: ui.Color,
    tag: ui.Color,
    tag_ok: ui.Color,
    tag_warn: ui.Color,
    tag_danger: ui.Color,
    error_focus: ui.Color,
    muted_ink: ui.Color,
    choice_off: ui.Color,
    choice_on: ui.Color,
    choice_ink: ui.Color,
    choice_disabled_off: ui.Color,
    choice_disabled_on: ui.Color,
    choice_disabled_ink: ui.Color,
    choice_thumb_off: ui.Color,
    choice_disabled_thumb_off: ui.Color,
    range_track: ui.Color,
    range_fill: ui.Color,
    range_hover: ui.Color,
    range_drag: ui.Color,
    range_thumb: ui.Color,
    range_disabled: ui.Color,
    range_disabled_thumb: ui.Color,
    progress_ok: ui.Color,
    progress_warn: ui.Color,
    progress_danger: ui.Color,
    feedback_info: ui.Color,
    feedback_ok: ui.Color,
    feedback_warn: ui.Color,
    feedback_danger: ui.Color,
    search_match: ui.Color,
    search_match_ink: ui.Color,
    search_current: ui.Color,
    search_current_ink: ui.Color,
};

/// Inline regions are L1 tonal fills above the shared L0 canvas. Their RGB
/// semantics stay intact; only their own background alpha follows the role.
pub const material_roles = .{
    .{ "control", "well" },
    .{ "action", "surface_2" },
    .{ "disabled", "hover" },
    .{ "hover", "hover" },
    .{ "pressed", "well" },
    .{ "focus", "tab_on" },
    .{ "selected", "tab_on" },
    .{ "selected_hover", "well" },
    .{ "drop_target", "well" },
    .{ "tag", "well" },
    .{ "tag_ok", "well" },
    .{ "tag_warn", "well" },
    .{ "tag_danger", "well" },
    .{ "error_focus", "well" },
    .{ "feedback_info", "well" },
    .{ "feedback_ok", "well" },
    .{ "feedback_warn", "well" },
    .{ "feedback_danger", "well" },
};
pub const MaterialAlphas = struct {
    surface_2: u8 = 255,
    well: u8 = 255,
    overlay: u8 = 255,
    hover: u8 = 255,
    tab_on: u8 = 255,
};

pub fn materialize(base: Palette, colors: anytype) Palette {
    var value = base;
    inline for (material_roles) |mapping| @field(value, mapping[0]).a = @field(colors, mapping[1]).a;
    return value;
}

pub fn derive(c: anytype) Palette {
    return deriveWithAlphas(c, .{
        .surface_2 = c.surface_2.a,
        .well = c.well.a,
        .overlay = c.overlay.a,
        .hover = c.hover.a,
        .tab_on = c.tab_on.a,
    });
}

pub fn deriveWithAlphas(c: anytype, alphas: MaterialAlphas) Palette {
    const overlay = c.overlay.withAlpha(255);
    const well = c.well.withAlpha(255);
    const blended = ui.Color.lerp(overlay, well, 0.3);
    const control = if (contrast(overlay, blended) >= 1.1) blended else well;
    const action = ui.Color.lerp(overlay, c.fg_2.withAlpha(255), 0.12);
    const disabled = separate(action, &.{control}, &.{c.fg_3}, state_min);
    const inks = [_]ui.Color{ c.fg_1, c.fg_2 };
    const selected_inks = [_]ui.Color{ c.fg_1, c.fg_2, c.fg_3, c.accent_ink };
    const hover = separateRendered(c.hover.withAlpha(255), overlay, alphas.hover, &.{ overlay, action }, &inks, c.fg_1, c.fg_2, false, hover_min, 1.12);
    const pressed = separateRendered(hover, overlay, alphas.well, &.{hover}, &inks, c.fg_1, c.fg_2, false, pressed_min, 1.18);
    const dark = @as(u32, c.app.r) * 299 + @as(u32, c.app.g) * 587 + @as(u32, c.app.b) * 114 < 128000;
    const seed = ui.Color.lerp(overlay, c.accent.withAlpha(255), if (dark) 0.16 else 0.10);
    const selected = separateRendered(seed, overlay, alphas.tab_on, &.{overlay}, &selected_inks, c.fg_1, c.fg_2, true, selected_min, 1.22);
    const focus = separateRendered(seed, overlay, alphas.tab_on, &.{control}, &inks, c.fg_1, c.fg_2, false, focus_min, 1.15);
    const selected_hover = separateRendered(selected, overlay, alphas.well, &.{selected}, &selected_inks, c.fg_1, c.fg_2, false, state_min, 1.24);
    const drop_target = separateRendered(ui.Color.lerp(overlay, c.accent.withAlpha(255), 0.28), overlay, alphas.well, &.{selected}, &inks, c.fg_1, c.fg_2, false, focus_min, 1.22);
    const primary_ink = foreground(c.action_accent);
    const primary_pole = if (ui.Color.eql(primary_ink, ui.Color.WHITE)) ui.Color.BLACK else ui.Color.WHITE;
    const danger_ink = foreground(c.action_danger);
    const danger_pole = if (ui.Color.eql(danger_ink, ui.Color.WHITE)) ui.Color.BLACK else ui.Color.WHITE;
    const choice_off = separate(ui.Color.lerp(overlay, c.fg_2, 0.4), &.{ overlay, control, c.action_accent }, &.{}, 1.5);
    const choice_disabled_on = separate(ui.Color.lerp(c.action_accent, overlay, 0.55), &.{disabled}, &.{}, 1.5);
    const range_fill = separate(c.action_accent, &.{action}, &.{}, graphic_min);
    const range_hover = rangeStep(range_fill, action, range_fill);
    const range_drag = rangeStep(range_hover, action, range_hover);
    const range_disabled = separate(c.fg_3, &.{action}, &.{}, graphic_min);
    const feedback_info = readableTint(overlay, c.accent, c.accent_ink);
    const feedback_warn = readableTint(overlay, c.warn, c.warn_ink);
    const search_match = separate(feedback_warn, &.{c.terminal.withAlpha(255)}, &.{c.fg_1}, 1.5);
    const search_current = separate(c.action_accent, &.{ c.terminal.withAlpha(255), search_match }, &.{}, graphic_min);
    return .{
        .control = control,
        .action = action,
        .disabled = disabled,
        .hover = hover,
        .pressed = pressed,
        .focus = focus,
        .selected = selected,
        .selected_hover = selected_hover,
        .drop_target = drop_target,
        .primary = c.action_accent,
        .primary_to = c.action_accent_2,
        .primary_hover = ui.Color.lerp(c.action_accent, primary_pole, hover_amount),
        .primary_hover_to = ui.Color.lerp(c.action_accent_2, primary_pole, hover_amount),
        .primary_pressed = ui.Color.lerp(c.action_accent, primary_pole, pressed_amount),
        .primary_pressed_to = ui.Color.lerp(c.action_accent_2, primary_pole, pressed_amount),
        .primary_ink = primary_ink,
        .danger = c.action_danger,
        .danger_hover = ui.Color.lerp(c.action_danger, danger_pole, hover_amount),
        .danger_pressed = ui.Color.lerp(c.action_danger, danger_pole, pressed_amount),
        .danger_ink = danger_ink,
        .tag = control,
        .tag_ok = readableTint(overlay, c.ok, c.ok_ink),
        .tag_warn = readableTint(overlay, c.warn, c.warn_ink),
        .tag_danger = readableTint(overlay, c.danger, c.danger_ink),
        .error_focus = separate(readableTint(overlay, c.danger, c.danger_ink), &.{readableTint(overlay, c.danger, c.danger_ink)}, &.{c.danger_ink}, focus_min),
        .muted_ink = readableInk(c.fg_3, c.fg_1, &.{ hover, pressed, focus, selected, selected_hover, drop_target }),
        .choice_off = choice_off,
        .choice_on = c.action_accent,
        .choice_ink = primary_ink,
        .choice_disabled_off = disabled,
        .choice_disabled_on = choice_disabled_on,
        .choice_disabled_ink = foreground(choice_disabled_on),
        .choice_thumb_off = separate(overlay, &.{choice_off}, &.{}, graphic_min),
        .choice_disabled_thumb_off = foreground(disabled),
        .range_track = action,
        .range_fill = range_fill,
        .range_hover = range_hover,
        .range_drag = range_drag,
        .range_thumb = foreground(range_fill),
        .range_disabled = range_disabled,
        .range_disabled_thumb = foreground(range_disabled),
        .progress_ok = separate(c.ok, &.{action}, &.{}, graphic_min),
        .progress_warn = separate(c.warn, &.{action}, &.{}, graphic_min),
        .progress_danger = separate(c.danger, &.{action}, &.{}, graphic_min),
        .feedback_info = feedback_info,
        .feedback_ok = readableTint(overlay, c.ok, c.ok_ink),
        .feedback_warn = feedback_warn,
        .feedback_danger = readableTint(overlay, c.danger, c.danger_ink),
        .search_match = search_match,
        .search_match_ink = c.fg_1,
        .search_current = search_current,
        .search_current_ink = foreground(search_current),
    };
}

fn rangeStep(seed: ui.Color, track: ui.Color, previous: ui.Color) ui.Color {
    for (1..256) |step| {
        for ([_]ui.Color{ ui.Color.BLACK, ui.Color.WHITE }) |pole| {
            const candidate = ui.Color.lerp(seed, pole, @as(f32, @floatFromInt(step)) / 255);
            if (contrast(candidate, track) >= graphic_min and contrast(candidate, previous) >= state_min) return candidate;
        }
    }
    return seed;
}

fn readableTint(parent: ui.Color, tint: ui.Color, ink: ui.Color) ui.Color {
    const seed = ui.Color.lerp(parent, tint, 0.09);
    if (contrast(seed, ink) >= text_min) return seed;
    return separate(seed, &.{}, &.{ink}, 1);
}

fn readableInk(seed: ui.Color, primary: ui.Color, backgrounds: []const ui.Color) ui.Color {
    for (0..256) |step| {
        const candidate = ui.Color.lerp(seed, primary, @as(f32, @floatFromInt(step)) / 255);
        var readable = true;
        for (backgrounds) |background| if (contrast(candidate, background) < text_min) {
            readable = false;
            break;
        };
        if (readable) return candidate;
    }
    return primary;
}

fn compositeOver(fg: ui.Color, bg: ui.Color, alpha: u8) ui.Color {
    if (alpha == 255) return fg.withAlpha(255);
    if (alpha == 0) return bg.withAlpha(255);
    var out = fg;
    const a: u32 = alpha;
    inline for (.{ "r", "g", "b" }) |channel| {
        const mixed = @as(u32, @field(fg, channel)) * a + @as(u32, @field(bg, channel)) * (255 - a);
        @field(out, channel) = @intCast((mixed + 127) / 255);
    }
    out.a = 255;
    return out;
}

fn passesWithTiers(color: ui.Color, references: []const ui.Color, inks: []const ui.Color, fg_1: ui.Color, fg_2: ui.Color, strict_tiers: bool, minimum: f64) bool {
    if (!passes(color, references, inks, minimum)) return false;
    if (strict_tiers and (contrast(color, fg_1) < 6.2 or contrast(color, fg_2) < 5.4)) return false;
    return true;
}

/// Solve the smallest adjustment toward either pole that satisfies both the
/// raw contrast invariants and the composited visibility at `alpha`.
fn separateRendered(
    seed: ui.Color,
    parent: ui.Color,
    alpha: u8,
    references: []const ui.Color,
    inks: []const ui.Color,
    fg_1: ui.Color,
    fg_2: ui.Color,
    strict_tiers: bool,
    rgb_min: f64,
    rendered_min: f64,
) ui.Color {
    var best_strict: ?ui.Color = null;
    var best_strict_rendered: f64 = -1;
    var best_relaxed: ?ui.Color = null;
    var best_relaxed_rendered: f64 = -1;

    for (0..256) |step| {
        const amount: f32 = @as(f32, @floatFromInt(step)) / 255;
        const poles = if (step == 0) [2]ui.Color{ seed, seed } else [2]ui.Color{ ui.Color.BLACK, ui.Color.WHITE };
        const count: usize = if (step == 0) 1 else 2;
        for (poles[0..count]) |pole| {
            const candidate = if (step == 0) seed else ui.Color.lerp(seed, pole, amount);
            const rendered = compositeOver(candidate, parent, alpha);
            const rendered_ok = passes(rendered, &.{}, inks, text_min);
            const vis = contrast(rendered, parent);
            if (passesWithTiers(candidate, references, inks, fg_1, fg_2, strict_tiers, rgb_min)) {
                if (rendered_ok and vis >= rendered_min) return candidate;
                if (rendered_ok and vis > best_strict_rendered) {
                    best_strict_rendered = vis;
                    best_strict = candidate;
                }
            } else if (passesWithTiers(candidate, references, inks, fg_1, fg_2, strict_tiers, 1.0)) {
                if (rendered_ok and vis > best_relaxed_rendered) {
                    best_relaxed_rendered = vis;
                    best_relaxed = candidate;
                }
            }
        }
    }
    return best_strict orelse best_relaxed orelse separate(seed, references, inks, rgb_min);
}

/// Make the smallest RGB adjustment toward either pole that satisfies the
/// component's actual foreground and neighboring state. No theme-name branches.
fn separate(seed: ui.Color, references: []const ui.Color, inks: []const ui.Color, minimum: f64) ui.Color {
    if (passes(seed, references, inks, minimum)) return seed;
    for (1..256) |step| {
        const amount: f32 = @as(f32, @floatFromInt(step)) / 255;
        for ([_]ui.Color{ ui.Color.BLACK, ui.Color.WHITE }) |pole| {
            const candidate = ui.Color.lerp(seed, pole, amount);
            if (passes(candidate, references, inks, minimum)) return candidate;
        }
    }
    // Arbitrary imports can be internally contradictory. Preserve their hue;
    // builtin/theme acceptance below rejects unsatisfiable published palettes.
    return seed;
}
fn passes(color: ui.Color, references: []const ui.Color, inks: []const ui.Color, minimum: f64) bool {
    for (references) |reference| if (contrast(color, reference) < minimum) return false;
    for (inks) |ink| if (contrast(color, ink) < text_min) return false;
    return true;
}
pub fn foreground(background: ui.Color) ui.Color {
    return if (contrast(background, ui.Color.WHITE) >= text_min) ui.Color.WHITE else ui.Color.BLACK;
}
pub fn contrast(a: ui.Color, b: ui.Color) f64 {
    const x = luminance(a);
    const y = luminance(b);
    return (@max(x, y) + 0.05) / (@min(x, y) + 0.05);
}
fn luminance(c: ui.Color) f64 {
    var result: f64 = 0;
    inline for (.{ "r", "g", "b" }, .{ 0.2126, 0.7152, 0.0722 }) |channel, weight| {
        const value = @as(f64, @floatFromInt(@field(c, channel))) / 255;
        result += weight * (if (value <= 0.04045) value / 12.92 else std.math.pow(f64, (value + 0.055) / 1.055, 2.4));
    }
    return result;
}
