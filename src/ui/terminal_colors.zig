//! Terminal text contrast and ANSI palette matching in the drawable's color space.
const std = @import("std");
const Color = @import("ui").Color;

const Channels = @Vector(3, f64);
const srgb_luminance: Channels = .{ 0.2126, 0.7152, 0.0722 };
const p3_luminance: Channels = .{ 0.2289745641, 0.6917385218, 0.0792869141 };

fn decode(value: f64) f64 {
    return if (value <= 0.04045) value / 12.92 else std.math.pow(f64, (value + 0.055) / 1.055, 2.4);
}

const linear_channels = table: {
    @setEvalBranchQuota(100_000);
    var values: [256]f64 = undefined;
    for (&values, 0..) |*value, byte| value.* = decode(@as(f64, @floatFromInt(byte)) / 255);
    break :table values;
};

fn encode(value: f64) u8 {
    const linear = std.math.clamp(value, 0, 1);
    const srgb = if (linear <= 0.0031308) linear * 12.92 else 1.055 * std.math.pow(f64, linear, 1.0 / 2.4) - 0.055;
    return @intFromFloat(@round(srgb * 255));
}

fn linearRgb(color: Color) Channels {
    return .{ linear_channels[color.r], linear_channels[color.g], linear_channels[color.b] };
}

const P3CacheEntry = struct {
    rgb: u24 = 0,
    out: Color = Color.BLACK,
    valid: bool = false,
};

threadlocal var p3_cache: [256]P3CacheEntry = @splat(.{});

/// sRGB and Display P3 share the transfer curve and D65 white point.
/// Convert the encoded RGB values before drawing on a Display P3 surface.
pub fn toDisplayP3(color: Color) Color {
    if (color.r == color.g and color.g == color.b) return color;
    const rgb_key: u24 = (@as(u24, color.r) << 16) | (@as(u24, color.g) << 8) | color.b;
    const slot_idx: usize = @intCast(((@as(u32, rgb_key) *% 2654435761) >> 24) & 0xff);
    const entry = &p3_cache[slot_idx];
    if (entry.valid and entry.rgb == rgb_key) {
        return .{ .r = entry.out.r, .g = entry.out.g, .b = entry.out.b, .a = color.a };
    }
    const rgb = linearRgb(color);
    const converted: Color = .{
        .r = encode(0.8224619687 * rgb[0] + 0.1775380313 * rgb[1]),
        .g = encode(0.0331941989 * rgb[0] + 0.9668058011 * rgb[1]),
        .b = encode(0.0170826307 * rgb[0] + 0.0723974407 * rgb[1] + 0.9105199286 * rgb[2]),
        .a = 255,
    };
    entry.* = .{ .rgb = rgb_key, .out = converted, .valid = true };
    return .{ .r = converted.r, .g = converted.g, .b = converted.b, .a = color.a };
}

fn okLab(color: Color, display_p3: bool) Channels {
    const rgb = linearRgb(color);
    // OKLab's RGB matrix takes linear sRGB. Keep out-of-sRGB components when
    // converting P3, since clipping would lose information before matching.
    const working: Channels = if (display_p3) .{
        1.2249401763 * rgb[0] - 0.2249401763 * rgb[1],
        -0.0420569547 * rgb[0] + 1.0420569547 * rgb[1],
        -0.0196375546 * rgb[0] - 0.0786360456 * rgb[1] + 1.0982736001 * rgb[2],
    } else rgb;
    const r, const g, const b = working;
    const l = std.math.cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b);
    const m = std.math.cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b);
    const s = std.math.cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);
    return .{
        0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
        1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
        0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s,
    };
}

fn distanceSquared(a: Channels, b: Channels) f64 {
    const delta = a - b;
    return @reduce(.Add, delta * delta);
}

pub const Palette = struct {
    const Entry = struct { color: Color, lab: Channels };

    entries: [16]Entry,
    display_p3: bool,

    pub fn init(colors: [16]Color) Palette {
        return prepare(colors, false);
    }

    /// The caller supplies P3-encoded source and palette values on this path.
    pub fn initDisplayP3(colors: [16]Color) Palette {
        return prepare(colors, true);
    }

    fn prepare(colors: [16]Color, display_p3: bool) Palette {
        var palette: Palette = .{ .entries = undefined, .display_p3 = display_p3 };
        for (colors, &palette.entries) |color, *entry| {
            entry.* = .{ .color = color, .lab = okLab(color, display_p3) };
        }
        return palette;
    }

    pub fn closest(self: *const Palette, value: Color) Color {
        const lab = okLab(value, self.display_p3);
        var nearest = self.entries[0].color;
        var best = std.math.inf(f64);
        for (&self.entries) |entry| {
            const distance = distanceSquared(entry.lab, lab);
            if (distance < best) {
                nearest = entry.color;
                best = distance;
                if (distance == 0) break;
            }
        }
        return nearest.withAlpha(value.a);
    }
};

fn luminance(color: Color, display_p3: bool) f64 {
    return @reduce(.Add, linearRgb(color) * (if (display_p3) p3_luminance else srgb_luminance));
}

fn contrast(first: f64, second: f64) f64 {
    return (@max(first, second) + 0.05) / (@min(first, second) + 0.05);
}

fn mixChannel(from: u8, endpoint: u8, amount: u16) u8 {
    return @intCast((@as(u16, from) * (255 - amount) + @as(u16, endpoint) * amount + 127) / 255);
}

fn candidate(fg: Color, endpoint: u8, amount: u16) Color {
    return .{
        .r = mixChannel(fg.r, endpoint, amount),
        .g = mixChannel(fg.g, endpoint, amount),
        .b = mixChannel(fg.b, endpoint, amount),
        .a = fg.a,
    };
}

fn paint(fg: Color, bg: Color) Color {
    if (fg.a == 255) return fg;
    // BGRA8Unorm blends encoded RGB, then rounds to the nearest byte.
    return Color.rgb(
        mixChannel(bg.r, fg.r, fg.a),
        mixChannel(bg.g, fg.g, fg.a),
        mixChannel(bg.b, fg.b, fg.a),
    );
}

fn toward(fg: Color, bg: Color, endpoint: u8, background: f64, minimum: f64, display_p3: bool) Color {
    // Test the quantized, composited result. From a failing starting contrast,
    // only the final interval toward the endpoint can pass.
    var low: u16 = 1;
    var high: u16 = 255;
    while (low < high) {
        const mid = low + (high - low) / 2;
        const ink = paint(candidate(fg, endpoint, mid), bg);
        if (contrast(luminance(ink, display_p3), background) >= minimum) {
            high = mid;
        } else {
            low = mid + 1;
        }
    }
    return candidate(fg, endpoint, low);
}

const ContrastCacheEntry = struct {
    fg: u32 = 0,
    bg: u32 = 0,
    min_bits: u32 = 0,
    display_p3: bool = false,
    valid: bool = false,
    out: Color = Color.BLACK,
};

threadlocal var contrast_cache: [256]ContrastCacheEntry = @splat(.{});

fn packColor(c: Color) u32 {
    return (@as(u32, c.r) << 24) | (@as(u32, c.g) << 16) | (@as(u32, c.b) << 8) | c.a;
}

/// Pass the effective background after resolving background transparency.
/// The foreground is tested at full glyph coverage, preserving its alpha.
pub fn ensureContrast(fg: Color, bg: Color, minimum: f32, display_p3: bool) Color {
    if (minimum <= 1 or !std.math.isFinite(minimum) or fg.a == 0) return fg;
    const fg_u32 = packColor(fg);
    const bg_u32 = packColor(bg);
    const min_bits: u32 = @bitCast(minimum);
    const hash = (fg_u32 *% 2654435761) ^ (bg_u32 *% 2246822519) ^ (min_bits *% 3266489917) ^ (@as(u32, @intFromBool(display_p3)) << 24);
    const entry = &contrast_cache[(hash >> 24) & 0xff];
    if (entry.valid and entry.fg == fg_u32 and entry.bg == bg_u32 and entry.min_bits == min_bits and entry.display_p3 == display_p3) {
        return entry.out;
    }
    const result = ensureContrastUncached(fg, bg, minimum, display_p3);
    entry.* = .{ .fg = fg_u32, .bg = bg_u32, .min_bits = min_bits, .display_p3 = display_p3, .valid = true, .out = result };
    return result;
}

fn ensureContrastUncached(fg: Color, bg: Color, minimum: f32, display_p3: bool) Color {
    const background = luminance(bg, display_p3);
    if (contrast(luminance(paint(fg, bg), display_p3), background) >= minimum) return fg;

    const black = Color.BLACK.withAlpha(fg.a);
    const white = Color.WHITE.withAlpha(fg.a);
    const dark = contrast(luminance(paint(black, bg), display_p3), background);
    const light = contrast(luminance(paint(white, bg), display_p3), background);
    if (dark < minimum and light < minimum) {
        return if (dark >= light) black else white;
    }
    if (dark < minimum) return toward(fg, bg, 255, background, minimum, display_p3);
    if (light < minimum) return toward(fg, bg, 0, background, minimum, display_p3);

    const darker = toward(fg, bg, 0, background, minimum, display_p3);
    const lighter = toward(fg, bg, 255, background, minimum, display_p3);
    const lab = okLab(fg, display_p3);
    const dark_distance = distanceSquared(okLab(darker, display_p3), lab);
    const light_distance = distanceSquared(okLab(lighter, display_p3), lab);
    return if (dark_distance <= light_distance) darker else lighter;
}

test "terminal colors map to the nearest 16-color theme entry and preserve alpha" {
    var colors: [16]Color = @splat(Color.WHITE);
    colors[0] = Color.BLACK;
    colors[1] = Color.hex(0xbc2c36);
    colors[2] = Color.hex(0x238762);
    colors[3] = Color.hex(0x164fd9);
    const palette = Palette.init(colors);
    for (colors) |color| try std.testing.expectEqual(color.withAlpha(80), palette.closest(color.withAlpha(80)));
    try std.testing.expectEqual(colors[1].withAlpha(110), palette.closest(Color.hex(0xd93544).withAlpha(110)));
    try std.testing.expectEqual(colors[2], palette.closest(Color.hex(0x28986b)));
    try std.testing.expectEqual(colors[3], palette.closest(Color.hex(0x235cde)));

    for (&colors) |*color| color.* = toDisplayP3(color.*);
    const p3 = Palette.initDisplayP3(colors);
    try std.testing.expectEqual(colors[1], p3.closest(toDisplayP3(Color.hex(0xd93544))));
}

test "terminal colors keep the first ANSI entry at equal OKLab distance" {
    var palette = Palette.init(@splat(Color.WHITE));
    // An exact symmetric tie around black cannot depend on encoded rounding.
    palette.entries[0] = .{ .color = Color.hex(0x222222), .lab = .{ 0.5, 0, 0 } };
    palette.entries[1] = .{ .color = Color.hex(0x555555), .lab = .{ -0.5, 0, 0 } };
    try std.testing.expectEqual(palette.entries[0].color, palette.closest(Color.BLACK));
}

test "terminal colors enforce contrast where quantized paint can reach it" {
    const blue = Color.hex(0x1d246a);
    const yellow = Color.hex(0xffef80);
    try std.testing.expectEqual(blue, ensureContrast(blue, Color.BLACK, 1, false));
    try std.testing.expectEqual(Color.WHITE, ensureContrast(Color.WHITE, Color.BLACK, 21, false));
    const on_dark = ensureContrast(blue, Color.BLACK, 4.5, false);
    const on_light = ensureContrast(yellow, Color.WHITE, 4.5, false);
    try std.testing.expectEqual(blue.a, on_dark.a);
    const dark_ratio = contrast(luminance(on_dark, false), 0);
    const light_ratio = contrast(luminance(on_light, false), 1);
    try std.testing.expect(dark_ratio >= 4.5 and dark_ratio < 4.6);
    try std.testing.expect(light_ratio >= 4.5 and light_ratio < 4.6);

    const middle = Color.hex(0x767676);
    try std.testing.expectEqual(Color.BLACK, ensureContrast(blue, middle, 21, false));
    try std.testing.expectEqual(Color.WHITE, ensureContrast(middle, Color.hex(0x757575), 21, false));
}

test "terminal colors evaluate half-alpha text after compositing" {
    const faint = Color.hex(0xa6c2ef).withAlpha(128);
    try std.testing.expectEqual(faint, ensureContrast(faint, Color.BLACK, 1, false));
    try std.testing.expectEqual(faint.withAlpha(0), ensureContrast(faint.withAlpha(0), Color.BLACK, 4.5, false));
    try std.testing.expectEqual(Color.hex(0x808080), paint(Color.WHITE.withAlpha(128), Color.BLACK));
    try std.testing.expectEqual(Color.hex(0x7f7f7f), paint(Color.BLACK.withAlpha(128), Color.WHITE));
    try std.testing.expect(contrast(luminance(faint, false), 0) >= 4.5);
    try std.testing.expect(contrast(luminance(paint(faint, Color.BLACK), false), 0) < 4.5);

    const corrected = ensureContrast(faint, Color.BLACK, 4.5, false);
    const ratio = contrast(luminance(paint(corrected, Color.BLACK), false), 0);
    try std.testing.expectEqual(faint.a, corrected.a);
    try std.testing.expect(ratio >= 4.5 and ratio < 4.6);

    const high_on_dark = ensureContrast(faint, Color.BLACK, 7, false);
    const high_on_light = ensureContrast(faint, Color.WHITE, 4.5, false);
    try std.testing.expectEqual(Color.WHITE.withAlpha(128), high_on_dark);
    try std.testing.expectEqual(Color.BLACK.withAlpha(128), high_on_light);
    try std.testing.expect(contrast(luminance(paint(high_on_dark, Color.BLACK), false), 0) < 7);
    try std.testing.expect(contrast(luminance(paint(high_on_light, Color.WHITE), false), 1) < 4.5);
}

test "terminal colors convert sRGB originals and use the actual P3 luminance" {
    try std.testing.expectEqual(Color.rgba(234, 51, 35, 127), toDisplayP3(Color.rgba(255, 0, 0, 127)));
    try std.testing.expectEqual(Color.rgb(117, 251, 76), toDisplayP3(Color.rgb(0, 255, 0)));
    try std.testing.expectEqual(Color.rgb(0, 0, 245), toDisplayP3(Color.rgb(0, 0, 255)));
    const grey = Color.rgba(12, 12, 12, 13);
    try std.testing.expectEqual(grey, toDisplayP3(grey));

    const red = Color.rgb(255, 0, 0);
    try std.testing.expectEqual(red, ensureContrast(red, Color.WHITE, 3.9, false));
    const corrected = ensureContrast(red, Color.WHITE, 3.9, true);
    try std.testing.expect(!Color.eql(red, corrected));
    try std.testing.expect(contrast(luminance(corrected, true), 1) >= @as(f32, 3.9));
}
