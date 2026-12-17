#include "native.slang"
// The maps of each cascade of the spectral ocean from its eight fields, as
// halves for the renderer to copy into their textures: A = (lambda Dx, h,
// lambda Dz, lambda dDx/dz) and B = (dh/dx, dh/dz, lambda dDx/dx,
// lambda dDz/dz). Summed over the cascades at a place they give the surface
// there and the Jacobian of the whole map (water_ocean.slang). The third
// map carries the second moments of the two slopes in B for LEAN filtering.
#include <shared_constants.slang>
#include "water_ocean.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Ocean_Params> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS1, 0)]] StructuredBuffer<float2> spectra : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
// [cascade][map][row][column]
[[vk::binding(SLOT_PASS2, 0)]] RWStructuredBuffer<uint2> maps : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    if (any(id.xy >= uint2(OCEAN_SIZE)) || id.z >= OCEAN_CASCADES) return;
    uint texel = id.y * OCEAN_SIZE + id.x;
    float2 p0 = spectra[(id.z * 4u + 0u) * OCEAN_GRID + texel];
    float2 p1 = spectra[(id.z * 4u + 1u) * OCEAN_GRID + texel];
    float2 p2 = spectra[(id.z * 4u + 2u) * OCEAN_GRID + texel];
    float2 p3 = spectra[(id.z * 4u + 3u) * OCEAN_GRID + texel];
    float l = params.choppiness;
    uint first = id.z * OCEAN_MAPS * OCEAN_GRID + texel;
    maps[first] = ocean_pack(float4(l * p0.y, p0.x, l * p1.x, l * p3.y));
    float2 slope = float2(p1.y, p2.x);
    maps[first + OCEAN_GRID] = ocean_pack(float4(slope, l * p2.y, l * p3.x));
    maps[first + 2u * OCEAN_GRID] = ocean_pack(float4(slope * slope, slope.x * slope.y, 0.0));
}
