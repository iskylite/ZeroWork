// GENERATED FILE, do not edit: generated from styles.yss; after editing the source run `zig build gen-yix` (yix-lsp regenerates it on save).
//! Button styles and rendering: frame = ControlShell recipe (variant colors and sizes in
//! control_shell/styles.yss) + caller style overrides; hover/pressed only change background
//! (consistent with recipe interaction states), 150ms transition. View in button.yix.
//!
//! The Zig functions here cover two cases YSS cannot express:
//! - Caller runtime overrides (base_style/hover_style/pressed_style are complete StyleOverride):
//!   must be merged into the color variant states, then hover/pressed background colors extracted
//!   (overriding only background still uses the variant hover color); cannot be split into style
//!   tuples by layer. Text color/font-size/font-weight overrides also apply to label, icon tint,
//!   and loading ring.
//! - Geometry computed from theme: row box height = font-size x line height multiplier, icon size =
//!   min(icon token, row box); needs current theme values.
const ui = @import("../../ui.zig");
const core = @import("../../core.zig");
const Color = core.Color;
const Border = core.Border;
const BoxStyle = core.BoxStyle;
const TextStyle = core.TextStyle;
const StyleOverride = core.StyleOverride;
const ThemeTokens = core.theme.ThemeTokens;
const ConditionalStyle = @import("../../recipe.zig").ConditionalStyle;
const shell = @import("../control_shell/mod.zig");
const spinner = @import("../spinner/_styles.yss.zig");
const material = @import("material.zig");

pub const ButtonVariant = shell.ControlVariant;
pub const ButtonSize = shell.ControlSize;

/// Frame: variant, size, icon layout, disabled, block-level, and caller override
pub const Shape = struct {
    variant: ButtonVariant,
    size: ButtonSize,
    icon_only: bool,
    icon_tint: ?Color,
    leading_icon: bool,
    disabled: bool,
    block: bool,
    style: StyleOverride,
    hover_style: ?StyleOverride,
    pressed_style: ?StyleOverride,
};

fn conditional(s: Shape, t: *const ThemeTokens) ConditionalStyle {
    const config: shell.ControlShellConfig = .{
        .size = s.size,
        .variant = s.variant,
        .disabled = s.disabled,
        .icon_only = s.icon_only,
        .leading_icon = s.leading_icon,
        .style = s.style,
        .hover_style = s.hover_style,
        .pressed_style = s.pressed_style,
    };
    return config.resolvedConditionalStyle(t);
}

// Read caller geometry before the ControlShell recipe supplies its token radius.
// A border shorthand used only for width/color has a zero-valued radius too;
// corner_radius = 0 is the unambiguous request for square corners.
fn callerRadius(style: StyleOverride) ?f32 {
    if (style.corner_radius) |radius| return radius;
    if (style.border) |border| if (border.radius > 0) return border.radius;
    return null;
}

/// Frame height = padding_y x 2 + line height (slot minimum), no hardcoded height. Fit-width
/// buttons reject parent container stretch (prevents full-column expansion, centering pushes
/// content off-screen); block uses grow to fill actively (icon-only stays square, no stretch). No
/// interaction state when disabled.
pub fn root(s: Shape, t: *const ThemeTokens) ConditionalStyle {
    const cs = conditional(s, t);
    const r = cs.resolve(.{ .is_disabled = s.disabled });
    const glass_kind: ?material.Kind = if (t.button_glass == .none or s.disabled or r.glass != null)
        null
    else switch (s.variant) {
        .primary, .danger => .tinted,
        .secondary => .clear,
        .ghost => if (s.icon_only) .clear else null,
        .link, .field => null,
    };
    const tinted = s.variant == .primary or s.variant == .danger;
    const radius = callerRadius(s.style) orelse if (t.button_glass != .none and (tinted or (s.variant == .secondary and !s.icon_only)))
        @as(f32, 10)
    else if (glass_kind != null)
        999
    else
        r.corner_radius.?;
    const background = if (t.button_glass != .none and s.disabled and tinted)
        disabledTintedBackground(t)
    else
        r.background orelse Color.TRANSPARENT;
    var border: Border = r.border orelse .{};
    border.radius = radius;
    if (r.border_color) |c| border.color = c;
    if (r.border_width) |w| border.width = w;
    var base: BoxStyle = .{
        .width = if (s.block and !s.icon_only) .{ .grow = .{} } else r.width.?,
        .height = r.height.?,
        .direction = .row,
        .background = background,
        .border = border,
        .padding = r.padding.?,
        .align_items = .center,
        .justify = .center,
        .gap = r.gap.?,
        .cursor = r.cursor orelse (if (s.disabled) .not_allowed else .pointer),
        .hit_shape = .{ .rounded_rect = radius },
        .clip_shape = .{ .rounded_rect = radius },
        .opacity = r.opacity,
        .no_cross_stretch = if (s.block) null else true,
        .glass = if (!s.disabled and t.button_glass != .none) r.glass else null,
    };
    if (s.disabled) return .{ .base = base };
    const bg = cs.bgColors();
    if (glass_kind) |kind| {
        const text_ink = r.text_color orelse t.tokens.color.fg_primary;
        const ink = if (s.icon_only) s.icon_tint orelse text_ink else text_ink;
        const body = bg.normal;
        // Tool icons stay clean at rest. Their hover/press material is removed
        // by the normal conditional-style cascade when the pointer leaves.
        const idle = material.paint(kind, body, ink, .idle, t.button_glass);
        if (!s.icon_only or kind == .tinted) {
            base = base.merge(idle);
        } else if (idle.border_width.? > 0) {
            base = base.merge(.{ .border_width = idle.border_width, .border_color = idle.border_color });
        }
        var hover = material.paint(kind, if (bg.hover.a == 0) t.tokens.color.bg_hover else bg.hover, ink, .hover, t.button_glass);
        hover.background = bg.hover;
        var pressed = material.paint(kind, if (bg.pressed.a == 0) t.tokens.color.bg_active else bg.pressed, ink, .pressed, t.button_glass);
        pressed.background = bg.pressed;
        const focus = material.paint(kind, if (kind == .tinted) bg.hover else t.tokens.color.bg_focus, ink, .hover, t.button_glass);
        return .{ .base = base, .hover = hover, .active = pressed, .focus_visible = .{ .glass = focus.glass } };
    }
    return .{ .base = base, .hover = .{ .background = bg.hover, .glass = if (t.button_glass == .none) null else if (s.hover_style) |style| style.glass else null }, .active = .{ .background = bg.pressed, .glass = if (t.button_glass == .none) null else if (s.pressed_style) |style| style.glass else null } };
}

/// Background transitions between normal/hover/pressed states
pub const fade = ui.css(.{ .transition = ui.transition("background 70ms ease-out"), });

/// Loading ring canvas fills loading indicator box (box is square per size)
pub const spinner_canvas = ui.css(.{ .width = .fill, .height = .fill, });

/// Text and icon: color/font-size/font-weight from recipe (disabled state) and caller override
pub const Look = struct {
    variant: ButtonVariant,
    size: ButtonSize,
    disabled: bool,
    style: StyleOverride,
    tint: ?Color,
    icon_size: ?f32,
};

fn resolvedLook(l: Look, t: *const ThemeTokens) StyleOverride {
    const config: shell.ControlShellConfig = .{ .size = l.size, .variant = l.variant, .disabled = l.disabled };
    return config.resolvedConditionalStyle(t).resolve(.{ .is_disabled = l.disabled });
}

fn disabledTintedBackground(t: *const ThemeTokens) Color {
    return t.tokens.color.bg_secondary.withAlpha(255);
}

fn disabledTinted(l: Look, t: *const ThemeTokens) bool {
    return t.button_glass != .none and l.disabled and (l.variant == .primary or l.variant == .danger);
}

pub fn textColor(l: Look, t: *const ThemeTokens) Color {
    if (disabledTinted(l, t)) {
        const background = disabledTintedBackground(t);
        const muted = t.tokens.color.fg_tertiary;
        if (material.contrast(muted, background) >= 4.5) return muted;
        const foreground = t.tokens.color.fg_primary;
        if (material.contrast(foreground, background) >= 4.5) return foreground;
        return if (material.contrast(Color.WHITE, background) >= 4.5) Color.WHITE else Color.BLACK;
    }
    return l.style.text_color orelse resolvedLook(l, t).text_color orelse Color.hex(0xFFFFFF);
}

pub fn label(l: Look, t: *const ThemeTokens) TextStyle {
    const m = shell.metrics(t, l.size);
    return .{
        .color = textColor(l, t),
        .font_size = l.style.font_size orelse m.font_size,
        .line_height = m.line_height,
        .font_weight = l.style.font_weight orelse resolvedLook(l, t).font_weight orelse 500,
    };
}

pub fn icon(l: Look, t: *const ThemeTokens) BoxStyle {
    const size = l.icon_size orelse shell.metrics(t, l.size).icon_size;
    return .{ .width = .{ .px = size }, .height = .{ .px = size } };
}

/// Icon tint: follows text color when not explicitly provided
pub fn iconTint(l: Look, t: *const ThemeTokens) Color {
    return if (disabledTinted(l, t)) textColor(l, t) else l.tint orelse textColor(l, t);
}

pub const Slot = struct { size: ButtonSize, icon_only: bool };

/// Icon slot: minimum height is line height (icon-only: minimum icon_size is square)
pub fn iconSlot(s: Slot, t: *const ThemeTokens) BoxStyle {
    const m = shell.metrics(t, s.size);
    return .{
        .width = .{ .fit = .{} },
        .height = .{ .fit = .{} },
        .align_items = .center,
        .justify = .center,
        .min_width = if (s.icon_only) m.icon_size else null,
        .min_height = if (s.icon_only) m.icon_size else m.lineHeightPx(),
    };
}

/// Content slot: shrinks with label (frame justify=center centers overall), minimum height is line
/// height
pub fn contentSlot(size: ButtonSize, t: *const ThemeTokens) BoxStyle {
    return .{
        .width = .{ .fit = .{} },
        .height = .{ .fit = .{} },
        .direction = .row,
        .align_items = .center,
        .min_height = shell.metrics(t, size).lineHeightPx(),
    };
}

/// Loading indicator: square per icon_size
pub fn spinnerBox(size: ButtonSize, t: *const ThemeTokens) BoxStyle {
    const px = shell.metrics(t, size).icon_size;
    return .{ .width = .{ .px = px }, .height = .{ .px = px }, .align_items = .center, .justify = .center };
}

fn strokeOf(size: ButtonSize) f32 {
    return switch (size) {
        .xs, .sm => 1.5,
        .md => 2.0,
        .lg => 2.5,
    };
}

/// Loading indicator arc (same keyframes as Spinner), color follows text
pub fn drawSpinner(ctx: ui.DrawContext, l: Look, frame: ui.view.Frame) anyerror!void {
    const dl = ctx.display_list orelse return;
    const header = ctx.display_header orelse return;
    const arc = spinner.arcAt(frame.now_ms);
    try dl.append(.{ .arc = .{
        .header = header,
        .cx = ctx.local_w / 2.0,
        .cy = ctx.local_h / 2.0,
        .outer_radius = shell.metrics(frame.tokens, l.size).icon_size / 2.0,
        .stroke_width = strokeOf(l.size),
        .start_angle = arc.start,
        .end_angle = arc.end,
        .color = textColor(l, frame.tokens),
    } });
}

//# yix-map styles.yss
