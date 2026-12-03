// What the display shows of exposed scene-linear Rec.709 (middle gray 0.18),
// encoded: Khronos PBR Neutral, or AgX where a view chooses it
// (Display_Transform of render, Gpu_Frame.tint.w).
#ifndef MIRAI_DISPLAY_SLANG
#define MIRAI_DISPLAY_SLANG
#include <shared_constants.slang>

float3 linear_to_srgb(float3 c) {
    return lerp(c * 12.92, 1.055 * pow(c, float3(1.0 / 2.4)) - 0.055, step(float3(0.0031308), c));
}

// Khronos PBR Neutral: the base color of a material comes out as it is up to
// its highlights, which roll off toward white.
float3 pbr_neutral(float3 color) {
    const float start = 0.8 - 0.04;
    const float desaturation = 0.15;
    float x = min(color.r, min(color.g, color.b));
    float offset = x < 0.08 ? x - 6.25 * x * x : 0.04;
    color -= offset;
    float peak = max(color.r, max(color.g, color.b));
    if (peak < start) return color;
    const float d = 1.0 - start;
    float new_peak = 1.0 - d * d / (peak + d - start);
    color *= new_peak / peak;
    float g = 1.0 - 1.0 / (desaturation * (peak - new_peak) + 1.0);
    return lerp(color, float3(new_peak, new_peak, new_peak), g);
}

// Sobotka's AgX with its default contrast, computed: the inset of its
// primaries, 16.5 stops of log2 around a pivot, the sixth-order fit of its
// contrast curve (Wrensch 2023), the outset back and its 2.2 power undone.
// Its pivot is the card a view is exposed for (MIDDLE_GRAY raised by
// EXPOSURE_BIAS), AGX_PIVOT_EV above it so that it shows as DISPLAY_GRAY, as
// with PBR Neutral: a scene keeps its brightness with either.
static const float AGX_PIVOT_EV = 0.0475727;
static const float AGX_LOW_EV = -10.0;
static const float AGX_HIGH_EV = 6.5;
float3 agx(float3 color) {
    // Rows: Rec.709 to the inset primaries, and the outset back (its inverse).
    const float3x3 inset = float3x3(
        0.842479062253094, 0.0784335999999992, 0.0792237451477643,
        0.0423282422610123, 0.878468636469772, 0.0791661274605434,
        0.0423756549057051, 0.0784336, 0.879142973793104);
    const float3x3 outset = float3x3(
        1.19687900512017, -0.0980208811401368, -0.0990297440797205,
        -0.0528968517574562, 1.15190312990417, -0.0989611768448433,
        -0.0529716355144438, -0.0980434501171241, 1.15107367264116);
    float pivot = MIDDLE_GRAY * exp2(EXPOSURE_BIAS + AGX_PIVOT_EV);
    float3 x = mul(inset, max(color, 1e-10));
    x = (clamp(log2(x / pivot), AGX_LOW_EV, AGX_HIGH_EV) - AGX_LOW_EV) / (AGX_HIGH_EV - AGX_LOW_EV);
    float3 x2 = x * x, x4 = x2 * x2;
    x = 15.5 * x4 * x2 - 40.14 * x4 * x + 31.96 * x4 - 6.868 * x2 * x + 0.4298 * x2 + 0.1191 * x - 0.00232;
    return pow(max(mul(outset, x), 0.0), 2.2);
}

// The encoded color of the display for an exposed scene-linear one, by the
// Display_Transform of a view (0 PBR Neutral, 1 AgX).
float3 display_encode_as(float3 scene_linear, float transform) {
    float3 c = max(scene_linear, 0.0);
    return linear_to_srgb(saturate(transform > 0.5 ? agx(c) : pbr_neutral(c)));
}

// The encoded color of PBR Neutral, that of previews, thumbnails and the UI.
float3 display_encode(float3 scene_linear) {
    return display_encode_as(scene_linear, 0.0);
}

#endif
