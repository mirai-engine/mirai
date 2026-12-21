#include "native.slang"
// Refract one equal share of the sun per surface texel onto each receiver
// plane. Accumulate its bilinear footprint where it lands, including folds.
#define WATER_STAGE
#include "scene.slang"
#include "water.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1
[[vk::binding(SLOT_PASS2, 0)]] RWStructuredBuffer<uint> flux : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);

void land(uint plane, int2 p, uint share) {
    uint2 at = uint2(p) & (water.texels - 1u);
    InterlockedAdd(flux[(plane * water.texels + at.y) * water.texels + at.x], share);
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    if (any(id.xy >= uint2(WATER_CAUSTIC_SAMPLES))) return;
    float side = water.caustic_body < 0 ? WATER_DETAIL_SIZE : water.caustic_side;
    float2 uv = (float2(id.xy) + 0.5) / float(WATER_CAUSTIC_SAMPLES);
    float2 source = uv * float(water.texels);
    float2 slope;
    if (water.caustic_body < 0) slope = water_detail_slope(uv * side, frame.time.x);
    else slope = water_ocean_map(bodies[water.caustic_body], water.caustic_cascade, 1u, uv, 0.0).xy;
    float3 normal = normalize(float3(-slope.x, 1.0, -slope.y));
    float3 ray = refract(-frame.sun_direction.xyz, normal, 1.0 / water.ior);
    // sun_through reads the pattern at the crossing of the flat ray.
    float3 still = water_sun_under(water.ior);
    float2 shift = (ray.xz / max(-ray.y, 0.2) - still.xz / max(-still.y, 0.2)) * (float(water.texels) / side);
    [loop] for (uint plane = 0u; plane < WATER_CAUSTIC_PLANES; plane++) {
        float2 x = source - 0.5 + shift * WATER_CAUSTIC_DEPTHS[plane];
        int2 p = int2(floor(x));
        float2 f = frac(x);
        // Split on each axis by subtraction so rounding never creates or loses light.
        uint lower = uint(round(float(WATER_PHOTON_UNITS) * (1.0 - f.y)));
        uint upper = WATER_PHOTON_UNITS - lower;
        uint left = uint(round(float(lower) * (1.0 - f.x)));
        uint right = uint(round(float(upper) * f.x));
        land(plane, p, left);
        land(plane, p + int2(1, 0), lower - left);
        land(plane, p + int2(0, 1), upper - right);
        land(plane, p + int2(1, 1), right);
    }
}
