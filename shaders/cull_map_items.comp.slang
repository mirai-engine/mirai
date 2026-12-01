#include "native.slang"
// The items the maps of the lights may hold (cull.slang), with what may hold
// each, a bit each: the levels of the sun, the maps of the sky, the local
// lights and what surrounds the eye.
#define MIRAI_CULL_MAPS
#include "map_holds.slang"

[[vk::binding(SLOT_PASS1, 0)]] StructuredBuffer<Cull_Item> items : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] RWStructuredBuffer<uint2> singles : register(MIRAI_REGISTER(u, SLOT_PASS2), space0); // an item, its copy from CULL_SINGLE_COPY on, and what may hold it
[[vk::binding(SLOT_PASS3, 0)]] RWStructuredBuffer<uint3> chunks : register(MIRAI_REGISTER(u, SLOT_PASS3), space0);  // an item, its first copy, and what may hold it

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 local : SV_GroupThreadID) {
    uint at = dispatch_thread(group, local, CULL_GROUP);
    if (at == 0u) {
        cull_state[CULL_SINGLE_DISPATCH + 2u] = 1u;
        cull_state[CULL_CHUNK_DISPATCH + 2u] = 1u;
        cull_state[CULL_PICK_DISPATCH + 2u] = 1u;
        cull_state[CULL_LARGE_DISPATCH + 2u] = 1u;
    }
    if (at >= params.items) return;
    Cull_Item item = items[at];
    if (item.count == 0u) return;
    bool batched = (item.flags & ITEM_BATCH) != 0u;
    uint row = batched ? frame.instance_count + batch_of(frame.instance_count + item.base) : item.base;
    if ((instances[row].meta.w & INSTANCE_FLAG_HIDDEN) != 0u) return;
    float3 low = instances[row].bounds_min, high = instances[row].bounds_max.xyz;
    // The largest of a batch is as wide as it says; an instance alone, as its box.
    uint held = map_holds(low, high, batched ? instances[row].world_inv[2].w : length(high - low), (item.flags & ITEM_SHADOW) != 0u, instances[row].meta.x, instances[row].meta.w);
    if (held == 0u) return;
    uint count = batched ? min(batch_count(batch_row(batch_of(frame.instance_count + item.base))), item.count) : 1u;
    if (item.count <= CULL_FEW) {
        for (uint k = 0u; k < count; k++) singles[list_place(CULL_SINGLES, CULL_SINGLE_DISPATCH, CULL_GROUP)] = uint2(at | k << CULL_SINGLE_COPY, held);
        return;
    }
    for (uint first = 0u; first < count; first += CULL_GROUP) {
        uint place = list_place(CULL_CHUNKS, CULL_CHUNK_DISPATCH, 1u);
        if (place < params.chunks) chunks[place] = uint3(at, first, held);
    }
}
