#include "native.slang"
// What the lists of the cull grow from, kept as the most any view of the
// frame needed (Stats_Block.most_*), and what the maps of the shadows of the
// views drew, summed (Stats_Block.views_shadow). Each camera has its own
// cull state. The maps of a nested one count apart. One group per camera.
#include "scene.slang"
#include "cull_stats.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

// camera: 0 the view, 1 the cull of a nested one, 2 the maps of its sun.
struct Params_Block { uint camera; uint pad0; uint pad1; uint pad2; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS0, 0)]] RWStructuredBuffer<Stats_Block> stats : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] StructuredBuffer<uint> cull_state : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 lane : SV_GroupThreadID) {
    uint t = lane.x;
    if (params.camera != 1u && t < SHADOW_STATS) stats[0].views_shadow[t] += stats[0].shadow[t];
    if (t < CULL_LISTS) {
        // The maps count what they drop apart from the cull of the view they are of.
        uint dropped = cull_state[CULL_DROPPED + t];
        if (params.camera != 1u) dropped = max(dropped, stats[0].dropped[t]);
        stats[0].most_dropped[t] = max(stats[0].most_dropped[t], dropped);
    }
    if (t < 2u) {
        uint need = cull_state[CULL_RASTER_NEED + t];
        stats[0].most_raster_need[t] = max(stats[0].most_raster_need[t], need);
    }
}
