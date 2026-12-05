#include <metal_stdlib>
using namespace metal;

// D65 linear primaries, with the sRGB transfer curve in both spaces.
// Keep the matrix aligned with render/color_conversion.zig.
static inline float3 srgb_to_display_p3(float3 rgb) {
    const float3 linear = select(rgb / 12.92, powr((rgb + 0.055) / 1.055, float3(2.4)), rgb > 0.04045);
    const float3 p3 = saturate(float3(
        dot(linear, float3(0.822462, 0.177538, 0.0)),
        dot(linear, float3(0.033194, 0.966806, 0.0)),
        dot(linear, float3(0.017083, 0.072397, 0.910520))
    ));
    return select(p3 * 12.92, 1.055 * powr(p3, float3(1.0 / 2.4)) - 0.055, p3 > 0.0031308);
}
