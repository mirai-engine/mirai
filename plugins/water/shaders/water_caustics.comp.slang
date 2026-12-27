#include "native.slang"
// Irradiance on the receiver planes from water_photons. A flat sheet lands
// one whole share per texel. Integrate over the sun disc at each depth.
#define WATER_STAGE
#include "scene.slang"
#include "water.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1
[[vk::binding(SLOT_PASS0, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> planes : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> deepest : register(MIRAI_REGISTER(u, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] StructuredBuffer<uint> flux : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);

float light_at(uint plane, int2 p) {
    uint2 at = uint2(p) & (WATER_CAUSTIC_TEXELS - 1u);
    float ratio = float(WATER_CAUSTIC_TEXELS) / float(WATER_CAUSTIC_SAMPLES);
    return float(flux[(plane * WATER_CAUSTIC_TEXELS + at.y) * WATER_CAUSTIC_TEXELS + at.x]) * (ratio * ratio / float(WATER_PHOTON_UNITS));
}

float light_sample(uint plane, float2 x) {
    int2 p = int2(floor(x));
    float2 f = frac(x);
    return lerp(lerp(light_at(plane, p), light_at(plane, p + int2(1, 0)), f.x),
                lerp(light_at(plane, p + int2(0, 1)), light_at(plane, p + int2(1, 1)), f.x), f.y);
}

float caustic_plane(uint plane, uint2 at, float width) {
    float r = WATER_CAUSTIC_DEPTHS[plane] * width;
    float sum = light_at(plane, int2(at));
    if (r > 0.0) {
        // Photon splats and the receiver's bilinear read already soften the focus.
        // Sample the inner half of the disc and keep the flat-sheet mean at one.
        for (uint t = 0u; t < 6u; t++) {
            float angle = float(t) * 1.0471976;
            float2 off = float2(cos(angle), sin(angle)) * (0.5 * r);
            sum += light_sample(plane, float2(at) + off);
        }
        sum /= 7.0;
    }
    return min(sum, 6.0);
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    if (any(id.xy >= uint2(WATER_CAUSTIC_TEXELS))) return;
    float radius = tan(water.sun_radius / water.ior);
    if (water.caustic_body >= 0) {
        float finer = 0.0;
        for (uint c = water.caustic_cascade + 1u; c < 4u; c++) finer += max(bodies[water.caustic_body].waves[c].w, 0.0);
        float spread = 2.0 * (1.0 - 1.0 / water.ior) * sqrt(0.5 * finer);
        radius = sqrt(radius * radius + spread * spread);
    }
    float width = (water.flags & WATER_CAUSTICS_SHARP) != 0u ? 0.0
        : radius * float(WATER_CAUSTIC_TEXELS) / (water.caustic_side * max(-water_sun_under(water.ior).y, 0.2));
    float4 four;
    [loop] for (uint i = 0u; i < 4u; i++) four[i] = caustic_plane(i, id.xy, width);
    planes[id.xy] = four;
    deepest[id.xy] = float4(caustic_plane(4u, id.xy, width), 0.0, 0.0, 1.0);
}
