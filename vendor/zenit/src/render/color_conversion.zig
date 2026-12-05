//! Renderer color-space conversion helpers.
//!
//! Kept outside the command encoder because these conversions are pure and are
//! shared by command encoding and the public render facade.

const std = @import("std");
const gpu = @import("gpu");

/// sRGB byte (0..255) to linear float, precomputed at comptime.
///
/// Every renderer call site feeds `u8 / 255.0`, so the whole domain is 256
/// points and the table is *exact* for them, not an approximation. This
/// matters because the transfer function is a `pow`, and encoding a
/// 20k-object frame used to call it three times per instance; `pow` showed up
/// as a visible share of frame time in profiles.
const srgb_to_linear_table: [256]f32 = blk: {
    @setEvalBranchQuota(2_000_000);
    var table: [256]f32 = undefined;
    for (&table, 0..) |*slot, i| {
        slot.* = srgbToLinearExact(@as(f32, @floatFromInt(i)) / 255.0);
    }
    break :blk table;
};

/// Table-driven conversion for the common byte-valued case.
pub inline fn srgbByteToLinear(v: u8) f32 {
    return srgb_to_linear_table[v];
}

/// Color bytes -> shader value. Blending done in sRGB encoded space (render target is non-_sRGB
/// format, consistent with AppKit,
/// see docs/SRGB_BLENDING_PLAN.md), so shader receives encoded values as-is, no linearization.
/// This is the sole entry point for CPU color into GPU; shaders needing linear light compute must
/// linearize explicitly.
pub fn byteToShader(v: u8) f32 {
    // All backends blend in sRGB encoded space (see gpu.color_format / shader_colors_encoded);
    // linear path kept only for shader_colors_encoded = false configurations.
    if (comptime !gpu.shader_colors_encoded) return srgbByteToLinear(v);
    return @as(f32, @floatFromInt(v)) / 255.0;
}

/// Packed sRGB bytes to shader RGBA floats (sRGB-encoded, see byteToShader).
pub fn toFloat4(c: anytype) [4]f32 {
    return .{
        byteToShader(c.r),
        byteToShader(c.g),
        byteToShader(c.b),
        @as(f32, @floatFromInt(c.a)) / 255.0,
    };
}

/// Packed sRGB bytes to the text renderer's color type (sRGB-encoded).
pub fn toRenderColor(c: anytype) @import("text_renderer.zig").Color {
    const rgba = toFloat4(c);
    return .{ .r = rgba[0], .g = rgba[1], .b = rgba[2], .a = rgba[3] };
}

/// Reference sRGB transfer function. Kept as the single source of truth so the
/// lookup table above is generated from exactly this curve.
pub fn srgbToLinearExact(v: f32) f32 {
    if (v <= 0.04045) return v / 12.92;
    return std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
}

/// sRGB to linear for arbitrary floats.
///
/// Inputs that land exactly on a `n/255` grid point (all renderer call sites)
/// are served from the comptime table; anything else falls back to the exact
/// curve, so off-grid callers keep full precision.
pub fn srgbToLinear(v: f32) f32 {
    if (v >= 0.0 and v <= 1.0) {
        const scaled = v * 255.0;
        const idx = @round(scaled);
        if (scaled == idx) return srgb_to_linear_table[@intFromFloat(idx)];
    }
    return srgbToLinearExact(v);
}

/// Convert between the two D65 RGB spaces. The render target keeps its
/// encoded BGRA8Unorm storage and the alpha channel stays in coverage space.
pub fn convertOutputColor(value: [4]f32, source_p3: bool, output_p3: bool) [4]f32 {
    if (source_p3 == output_p3 or (value[0] == value[1] and value[1] == value[2])) return value;
    const r = srgbToLinear(value[0]);
    const g = srgbToLinear(value[1]);
    const b = srgbToLinear(value[2]);
    const rgb: [3]f32 = if (output_p3)
        .{
            0.822462 * r + 0.177538 * g,
            0.033194 * r + 0.966806 * g,
            0.017083 * r + 0.072397 * g + 0.910520 * b,
        }
    else
        .{
            1.224940 * r - 0.224940 * g,
            -0.042057 * r + 1.042057 * g,
            -0.019638 * r - 0.078636 * g + 1.098274 * b,
        };
    return .{ encodeChannel(rgb[0]), encodeChannel(rgb[1]), encodeChannel(rgb[2]), value[3] };
}

fn encodeChannel(linear: f32) f32 {
    const v = std.math.clamp(linear, 0, 1);
    return if (v <= 0.0031308) 12.92 * v else 1.055 * std.math.pow(f32, v, 1.0 / 2.4) - 0.055;
}

pub fn encodedLumaByte(value: [4]f32, display_p3: bool) u8 {
    const weights: [3]f32 = if (display_p3) .{ 0.2290, 0.6917, 0.0793 } else .{ 0.2126, 0.7152, 0.0722 };
    const luma = value[0] * weights[0] + value[1] * weights[1] + value[2] * weights[2];
    return @intFromFloat(@round(std.math.clamp(luma, 0, 1) * 255));
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "srgb lookup table is bit-exact against the reference curve for all bytes" {
    // The table replaced a per-instance `pow` call. It is only a safe swap if
    // it reproduces the reference curve exactly, not approximately.
    var i: u16 = 0;
    while (i <= 255) : (i += 1) {
        const v = @as(f32, @floatFromInt(i)) / 255.0;
        try testing.expectEqual(srgbToLinearExact(v), srgbByteToLinear(@intCast(i)));
        try testing.expectEqual(srgbToLinearExact(v), srgbToLinear(v));
    }
}

test "srgbToLinear keeps exact curve for off-grid inputs" {
    for ([_]f32{ 0.01, 0.03, 0.0404, 0.2, 0.333, 0.75, 0.999 }) |v| {
        try testing.expectEqual(srgbToLinearExact(v), srgbToLinear(v));
    }
}

test "srgbToLinear endpoints and out-of-range inputs stay well defined" {
    try testing.expectEqual(@as(f32, 0.0), srgbToLinear(0.0));
    try testing.expectApproxEqAbs(@as(f32, 1.0), srgbToLinear(1.0), 1e-6);
    // Out-of-range must not index the table.
    try testing.expectEqual(srgbToLinearExact(-0.5), srgbToLinear(-0.5));
    try testing.expectEqual(srgbToLinearExact(1.5), srgbToLinear(1.5));
}

test "toFloat4 passes sRGB-encoded channels straight through (blend in encoded space)" {
    const c = .{ .r = @as(u8, 255), .g = @as(u8, 0), .b = @as(u8, 128), .a = @as(u8, 64) };
    const f = toFloat4(c);
    try testing.expectEqual(@as(f32, 1.0), f[0]);
    try testing.expectEqual(@as(f32, 0.0), f[1]);
    // Encoded value into shader as-is: 128 not linearized (linearized = 0.2158, blending
    // brighter—AppKit reads 128)
    try testing.expectApproxEqAbs(@as(f32, 128.0 / 255.0), f[2], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 64.0 / 255.0), f[3], 1e-6);
}

test "Display P3 preserves common-gamut color and native wide-gamut bytes" {
    const srgb_red: [4]f32 = .{ 1, 0, 0, 0.66 };
    const converted = convertOutputColor(srgb_red, false, true);
    try testing.expectApproxEqAbs(@as(f32, 0.91749), converted[0], 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 0.20029), converted[1], 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 0.13856), converted[2], 0.0001);
    const restored = convertOutputColor(converted, true, false);
    for (srgb_red, restored) |expected, component| try testing.expectApproxEqAbs(expected, component, 0.0001);

    const p3_green: [4]f32 = .{ 0, 1, 0, 1 };
    try testing.expectEqual(p3_green, convertOutputColor(p3_green, true, true));
    try testing.expect(convertOutputColor(p3_green, false, true)[0] > 0.4);
    const clipped = convertOutputColor(p3_green, true, false);
    for (p3_green, clipped) |expected, component| try testing.expectApproxEqAbs(expected, component, 1e-6);
}
