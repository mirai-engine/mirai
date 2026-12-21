#include "native.slang"
// The tiles of DIRECT_TILE pixels a side of a view for the batches of
// direct_filter.comp. The union of held layers and thin transmission over
// nonempty pixels determines which single list receives the tile.
#define GBUFFER_NORMAL SLOT_PASS0
#include "gbuffer.slang"
#include "pixel.slang"
#define MIRAI_GROUP_X DIRECT_TILE
#define MIRAI_GROUP_Y DIRECT_TILE
#define MIRAI_GROUP_Z 1

// tiles: across and down the view.
struct Params_Block { uint2 tiles; uint coat; uint pad; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS4, 0)]] RWStructuredBuffer<uint> filter_tiles : register(MIRAI_REGISTER(u, SLOT_PASS4), space0);

groupshared uint tile_layers;

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_GroupID, uint3 local : SV_GroupThreadID, uint index : SV_GroupIndex) {
    if (index == 0u) tile_layers = 0u;
    GroupMemoryBarrierWithGroupSync();
    int2 p = int2(id.xy * uint(DIRECT_TILE) + local.xy);
    uint bits = 0u;
    if (all(p < int2(frame.resolution))) {
        bits = gbuffer_bits_unpack(gbuffer_normal_texel(p)) &
               (GBUFFER_TRANSMISSION_THIN | MATERIAL_LAYERS_HELD);
        [branch] if (bits != 0u) {
            if (depth_empty(g_depth.Load(int3(p, 0)).r)) bits = 0u;
        }
    }
    uint mask = WaveActiveBitOr(bits);
    if (WaveIsFirstLane() && mask != 0u) InterlockedOr(tile_layers, mask);
    GroupMemoryBarrierWithGroupSync();
    if (index != 0u) return;
    // Empty tiles still clear both outputs in the simple pass.
    uint list = tile_layers == 0u ? DIRECT_TILES_SIMPLE : DIRECT_TILES_LAYERED;
    if (params.coat != 0u && tile_layers == MATERIAL_LAYER_COAT) list = DIRECT_TILES_COAT;
    uint entry;
    InterlockedAdd(filter_tiles[list], 1u, entry);
    uint count = params.tiles.x * params.tiles.y;
    if (list == DIRECT_TILES_LAYERED) entry = count - 1u - entry;
    if (list == DIRECT_TILES_COAT) entry += count;
    filter_tiles[DIRECT_TILES_HEADER + entry] = id.x | (id.y << 16u);
}
