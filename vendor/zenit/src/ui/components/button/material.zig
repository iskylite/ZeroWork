//! Opt-in liquid paint for the standard Button interaction and accessibility node.
const std = @import("std");
const core = @import("../../core.zig");
const preferences = @import("../../a11y/preferences.zig");
const Color = core.Color;

pub const Kind = enum { tinted, clear };
pub const State = enum { idle, hover, pressed };

const standard_veil: u8 = 231;
const modern_veil: u8 = 222;

fn luminance(color: Color) f64 {
    const weights = [_]f64{ 0.2126, 0.7152, 0.0722 };
    var value: f64 = 0;
    for ([_]u8{ color.r, color.g, color.b }, weights) |byte, weight| {
        const c = @as(f64, @floatFromInt(byte)) / 255;
        value += weight * (if (c <= 0.04045) c / 12.92 else std.math.pow(f64, (c + 0.055) / 1.055, 2.4));
    }
    return value;
}

pub fn contrast(a: Color, b: Color) f64 {
    const x = luminance(a);
    const y = luminance(b);
    return (@max(x, y) + 0.05) / (@min(x, y) + 0.05);
}

/// Enclose the center of the glass surface over any backdrop. The absorption
/// branch lies between black and white, and the veil's remainder transmits
/// the backdrop; the gloss at the rim sits outside the label's content area.
pub fn bodyBounds(veil: Color, absorption: f32) [2]Color {
    const exposed = 1 - (1 - absorption) * (@as(f32, @floatFromInt(veil.a)) / 255);
    var low = veil.withAlpha(255);
    var high = low;
    inline for (.{ "r", "g", "b" }) |channel| {
        const v: f32 = @floatFromInt(@field(veil, channel));
        @field(low, channel) = @intFromFloat(@floor(v * (1 - exposed)));
        @field(high, channel) = @intFromFloat(@ceil(v * (1 - exposed) + 255 * exposed));
    }
    return .{ low, high };
}

fn readable(ink: Color, veil: Color, absorption: f32, dark_body: bool) bool {
    const bounds = bodyBounds(veil, absorption);
    const edge = bounds[if (dark_body) 1 else 0];
    return (if (dark_body) luminance(edge) < luminance(ink) else luminance(edge) > luminance(ink)) and contrast(edge, ink) >= 4.5;
}

fn coating(seed: Color, ink: Color, veil: u8, absorption: f32) Color {
    const candidate = seed.withAlpha(veil);
    const dark_body = luminance(seed) <= luminance(ink);
    if (readable(ink, candidate, absorption, dark_body)) return candidate;
    const pole = if (dark_body) Color.BLACK else Color.WHITE;
    if (!readable(ink, pole.withAlpha(veil), absorption, dark_body)) {
        return if (contrast(Color.BLACK, ink) >= contrast(Color.WHITE, ink)) Color.BLACK else Color.WHITE;
    }
    var low: f32 = 0;
    var high: f32 = 1;
    for (0..9) |_| {
        const mid = (low + high) * 0.5;
        const sample = Color.lerp(seed.withAlpha(255), pole, mid).withAlpha(veil);
        if (readable(ink, sample, absorption, dark_body)) high = mid else low = mid;
    }
    return Color.lerp(seed.withAlpha(255), pole, high).withAlpha(veil);
}

/// The caller supplies the semantic ink and tint. Only the coating is adjusted
/// to cover the possible backdrop RGB without crossing the WCAG text minimum.
pub fn paint(kind: Kind, seed: Color, ink: Color, state: State, skin: core.theme.ThemeTokens.ButtonGlass) core.BoxStyle {
    const increased = preferences.increaseContrast();
    const matte = skin == .matte or preferences.reduceTransparency() or increased;
    const veil_alpha: u8 = if (matte) 255 else if (skin == .modern) modern_veil else standard_veil;
    const tinted = kind == .tinted;
    var absorption: f32 = if (tinted and !matte) 0.07 else 0;
    const coat = coating(seed, ink, veil_alpha, absorption);
    if (coat.a == 255) absorption = 0;
    const gloss: f32 = switch (state) {
        .idle => if (tinted) 0.25 else 0.14,
        .hover => if (tinted) 0.32 else 0.22,
        .pressed => if (tinted) 0.38 else 0.30,
    };
    const reduced_motion = preferences.reduceMotion();
    const scale: f32 = if (state == .pressed and !reduced_motion) 0.98 else 1;
    const dark_surface = luminance(coat) < 0.35;
    return .{
        .background = seed,
        .glass = .{
            .backdrop_blur = if (matte) 0 else 10,
            .tint_mode = if (tinted) .absorption else .surface,
            .glass_tint = if (tinted) seed.withAlpha(255) else coat,
            .tint_amount = if (tinted) absorption else 1,
            .base_veil = if (tinted) coat else null,
            .glass_intensity = if (matte) 0.10 else 0.72,
            .specular_opacity = if (matte) 0 else gloss,
            .specular_saturation = 1.0,
            .refraction_level = if (matte) 0 else if (reduced_motion) 0.25 else switch (state) {
                .idle => 0.25,
                .hover => 0.32,
                .pressed => 0.19,
            },
            .blur_level = 0.9,
            .warp_gain = if (matte) 0 else 0.18,
            .surface = .convex_plate,
            .bezel_width = 0.13,
            .bottom_surface = .flat,
            .bottom_bezel_width = 0.08,
            .lens_bezel_px = if (matte) 4.0 else 9.0,
            .lens_height_px = if (matte) 0.0 else 7.0,
            .lens_base_px = if (matte) 0.0 else 15.0,
            .lens_edge_blur = 0.85,
            .native_tint_mode = if (tinted and !matte) 1 else 0,
            .native_tint_dark = if (dark_surface) 1.0 else 0.0,
            .native_tint_chroma_base = if (dark_surface) 0.851218159 else 0.139988433,
            .native_tint_chroma_slope = if (dark_surface) -0.546423593 else 0.280662395,
            .native_rim_offset = if (matte) 0 else if (dark_surface) 38.0 / 255.0 else 198.0 / 255.0,
            .native_rim_luma = if (matte) 0 else if (dark_surface) 1.38 else 0.25,
            .native_rim_chroma = if (matte) 0 else if (tinted) 2.4 else if (dark_surface) 2.2 else 1.4,
            .native_rim_ratio = if (matte) 0 else if (dark_surface) 0.575 else 0.60,
            // A button refracts the surface it sits on, not the window behind
            // it. Inside an overlay layer the default window-backdrop capture
            // resolves the shape's antialiased edge against that backdrop, which
            // paints the window content through the rounded corners of every
            // dialog and popover button.
            .capture_current_target = true,
            // This recipe handles the preferences itself, preserving dark
            // semantic ink over a dark or light matte as appropriate.
            .a11y_exempt = true,
        },
        .border_width = if (increased) 1 else if (state == .pressed) 0.75 else 0,
        .border_color = ink.withAlpha(if (increased) 255 else 42),
        .scale_x = scale,
        .scale_y = scale,
    };
}
