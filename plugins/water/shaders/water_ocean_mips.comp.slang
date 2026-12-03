#include "native.slang"
// The levels of the maps of the spectral ocean (water.ocean_record), one a
// dispatch from the one before: each texel the average of the 2 x 2 under it,
// for the sheet to read waves no shorter than its cells (a box filter, as mip
// levels are). params.step is the level written.
#include <shared_constants.slang>
#include "water_ocean.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Ocean_Params> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
// [cascade][map] level 0, then the chains (ocean_level_first)
[[vk::binding(SLOT_PASS2, 0)]] RWStructuredBuffer<uint2> maps : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    uint level = params.step;
    uint side = OCEAN_SIZE >> level;
    if (level == 0u || level >= OCEAN_LEVELS || any(id.xy >= uint2(side)) || id.z >= OCEAN_CASCADES * OCEAN_MAPS) return;
    uint c = id.z / OCEAN_MAPS, m = id.z % OCEAN_MAPS;
    uint below = ocean_level_first(c, m, level - 1u);
    uint wide = side * 2u;
    uint2 at = id.xy * 2u;
    float4 sum = ocean_unpack(maps[below + at.y * wide + at.x]) + ocean_unpack(maps[below + at.y * wide + at.x + 1u])
        + ocean_unpack(maps[below + (at.y + 1u) * wide + at.x]) + ocean_unpack(maps[below + (at.y + 1u) * wide + at.x + 1u]);
    maps[ocean_level_first(c, m, level) + id.y * side + id.x] = ocean_pack(0.25 * sum);
}
