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

// AgX as Blender shows it by default, in the form Godot computes for an SDR
// display (the AgX base of Eary Chow through the allenwp curve): Rec.709
// into the inset primaries of Rec.2020, the curve of each channel, clipped
// at the white of the display, and the outset back. The curve is a power
// toe below AGX_GRAY, which it keeps, with Blender's contrast, and a
// Reinhard shoulder over it that reaches white at 16.29, 6.5 stops higher.
// The card a view is exposed for (MIDDLE_GRAY raised by EXPOSURE_BIAS)
// enters it as AGX_CARD, so that it shows as DISPLAY_GRAY, as with PBR
// Neutral: a scene keeps its brightness with either.
static const float AGX_GRAY = 0.18;
static const float AGX_CONTRAST = 1.25;
// The toe x^c / (x^c + a) meets the shoulder at AGX_GRAY with its slope, for
// a white of 16.29: a = (1 / gray - 1) gray^c,
// slope = c gray^(c - 1) a / (gray^c + a)^2, w = (white - gray)^2 / (1 - gray) slope.
static const float AGX_TOE = 0.534111561;
static const float AGX_SLOPE = 1.025;
static const float AGX_SHOULDER = 324.415125;
float agx_curve(float x) {
    if (x < AGX_GRAY) {
        float t = pow(x, AGX_CONTRAST);
        return t / (t + AGX_TOE);
    }
    float s = x - AGX_GRAY;
    float sloped = AGX_SLOPE * s;
    return sloped * (1.0 + s / AGX_SHOULDER) / (1.0 + sloped / (1.0 - AGX_GRAY)) + AGX_GRAY;
}
float3 agx(float3 color) {
    // Rows: Rec.709 to the inset primaries, and the outset back to Rec.709.
    const float3x3 inset = float3x3(
        0.544814746488245, 0.373787398372697, 0.0813978551390581,
        0.140416948464053, 0.754137554567394, 0.105445496968552,
        0.0888104196149096, 0.178871756420858, 0.732317823964232);
    const float3x3 outset = float3x3(
        1.96488741169489, -0.855988495690215, -0.108898916004672,
        -0.299313364904742, 1.32639796461980, -0.0270845997150571,
        -0.164352742528393, -0.238183969428088, 1.40253671195648);
    float3 x = max(mul(inset, color * (AGX_CARD / (MIDDLE_GRAY * exp2(EXPOSURE_BIAS)))), 0.0);
    x = min(float3(agx_curve(x.r), agx_curve(x.g), agx_curve(x.b)), 1.0);
    return mul(outset, x);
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
