#include "native.slang"
// Two levels of the three maps of a cascade of the spectral ocean
// (water.ocean_record) from the level before them, each texel the average of
// the 2 x 2 under it, for the sheet to read waves no shorter than its cells
// and the material by the footprint of its pixels (a box filter, as mip levels
// are). params.step is the first level written; the second, its next, comes
// of the first in group memory.
#include <shared_constants.slang>
#include "water_ocean.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Ocean_Params> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
// Of maps A, B and the moments: the level before, then the two written.
[[vk::binding(SLOT_PASS0, 0)]] Texture2D<float4> below_a : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> below_b : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float4> below_m : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS3, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> first_a : register(MIRAI_REGISTER(u, SLOT_PASS3), space0);
[[vk::binding(SLOT_PASS4, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> first_b : register(MIRAI_REGISTER(u, SLOT_PASS4), space0);
[[vk::binding(SLOT_PASS5, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> first_m : register(MIRAI_REGISTER(u, SLOT_PASS5), space0);
[[vk::binding(SLOT_PASS6, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> second_a : register(MIRAI_REGISTER(u, SLOT_PASS6), space0);
[[vk::binding(SLOT_PASS7, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> second_b : register(MIRAI_REGISTER(u, SLOT_PASS7), space0);
[[vk::binding(SLOT_PASS8, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> second_m : register(MIRAI_REGISTER(u, SLOT_PASS8), space0);

groupshared float4 kept[OCEAN_MAPS][MIRAI_GROUP_Y][MIRAI_GROUP_X];

float4 average(Texture2D<float4> below, uint2 at) {
    int2 p = int2(at * 2u);
    return 0.25 * (below.Load(int3(p, 0)) + below.Load(int3(p + int2(1, 0), 0))
        + below.Load(int3(p + int2(0, 1), 0)) + below.Load(int3(p + int2(1, 1), 0)));
}

float4 quad(uint m, uint2 l) {
    return 0.25 * (kept[m][l.y][l.x] + kept[m][l.y][l.x + 1u] + kept[m][l.y + 1u][l.x] + kept[m][l.y + 1u][l.x + 1u]);
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID, uint3 local : SV_GroupThreadID) {
    uint level = params.step;
    if (level == 0u || level >= OCEAN_LEVELS) return;
    uint side = OCEAN_SIZE >> level;
    bool inside = all(id.xy < uint2(side));
    float4 a = float4(0.0), b = float4(0.0), m = float4(0.0);
    if (inside) {
        a = ocean_finite(average(below_a, id.xy));
        b = ocean_finite(average(below_b, id.xy));
        m = ocean_finite(average(below_m, id.xy));
        first_a[id.xy] = a;
        first_b[id.xy] = b;
        first_m[id.xy] = m;
    }
    kept[0][local.y][local.x] = a;
    kept[1][local.y][local.x] = b;
    kept[2][local.y][local.x] = m;
    GroupMemoryBarrierWithGroupSync();
    if (level + 1u >= OCEAN_LEVELS || !inside || any((local.xy & 1u) != 0u)) return;
    uint2 at = id.xy / 2u;
    second_a[at] = ocean_finite(quad(0u, local.xy));
    second_b[at] = ocean_finite(quad(1u, local.xy));
    second_m[at] = ocean_finite(quad(2u, local.xy));
}
