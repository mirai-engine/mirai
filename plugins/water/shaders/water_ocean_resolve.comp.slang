#include "native.slang"
// The maps of a cascade of the spectral ocean from its eight fields, into
// level 0 of their textures: A = (lambda Dx, h, lambda Dz, lambda dDx/dz) and
// B = (dh/dx, dh/dz, lambda dDx/dx, lambda dDz/dz). Summed over the cascades
// at a place they give the surface there and the Jacobian of the whole map
// (water_ocean.slang). The third map carries the second moments of the two
// slopes in B for LEAN filtering. params.step is the cascade.
#include <shared_constants.slang>
#include "water_ocean.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Ocean_Params> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS1, 0)]] StructuredBuffer<float2> spectra : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> map_a : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS3, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> map_b : register(MIRAI_REGISTER(u, SLOT_PASS3), space0);
[[vk::binding(SLOT_PASS4, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> moments : register(MIRAI_REGISTER(u, SLOT_PASS4), space0);

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    uint c = params.step;
    if (any(id.xy >= uint2(OCEAN_SIZE)) || c >= OCEAN_CASCADES) return;
    uint texel = id.y * OCEAN_SIZE + id.x;
    float2 p0 = spectra[(c * 4u + 0u) * OCEAN_GRID + texel];
    float2 p1 = spectra[(c * 4u + 1u) * OCEAN_GRID + texel];
    float2 p2 = spectra[(c * 4u + 2u) * OCEAN_GRID + texel];
    float2 p3 = spectra[(c * 4u + 3u) * OCEAN_GRID + texel];
    float l = params.choppiness;
    map_a[id.xy] = ocean_finite(float4(l * p0.y, p0.x, l * p1.x, l * p3.y));
    float2 slope = float2(p1.y, p2.x);
    map_b[id.xy] = ocean_finite(float4(slope, l * p2.y, l * p3.x));
    moments[id.xy] = ocean_finite(float4(slope * slope, slope.x * slope.y, 0.0));
}
