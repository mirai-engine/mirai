#include "native.slang"
// The columns of a cascade of the spectral ocean, a group each: their transform along z, and its eight fields
// into level 0 of the maps of the cascade (water_ocean.slang). Summed over the cascades at a place, A and B
// give the surface there and the Jacobian of the whole map. The third map carries the second moments of the
// two slopes for LEAN filtering. params.step is the cascade.
#include <shared_constants.slang>
#include "water_ocean_line.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Ocean_Params> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS1, 0)]] StructuredBuffer<Ocean_Fields> spectra : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> map_a : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS3, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> map_b : register(MIRAI_REGISTER(u, SLOT_PASS3), space0);
[[vk::binding(SLOT_PASS4, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> moments : register(MIRAI_REGISTER(u, SLOT_PASS4), space0);

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 thread : SV_GroupThreadID) {
    uint first = params.step * OCEAN_GRID + group.x * OCEAN_SIZE;
    Ocean_Fields v[4];
    for (uint k = 0u; k < 4u; k++) v[k] = spectra[first + ocean_line_from(thread.x, k)];
    ocean_line(thread.x, v);
    float l = params.choppiness;
    for (uint k = 0u; k < 4u; k++) {
        uint2 at = uint2(group.x, ocean_line_to(thread.x, k));
        float4 re = v[k].re, im = v[k].im;
        float2 slope = float2(im.y, re.z);
        map_a[at] = ocean_finite(float4(l * im.x, re.x, l * re.y, slope.y));
        map_b[at] = ocean_finite(float4(slope.x, l * im.w, l * im.z, l * re.w));
        moments[at] = ocean_finite(float4(slope * slope, slope.x * slope.y, params.slope));
    }
}
