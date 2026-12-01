#include "native.slang"
// The items of the scene a view may show (cull.slang).
#include "cull.slang"

[[vk::binding(SLOT_PASS1, 0)]] StructuredBuffer<Cull_Item> items : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] RWStructuredBuffer<uint> singles : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);  // an item each, its copy from CULL_SINGLE_COPY on
[[vk::binding(SLOT_PASS3, 0)]] RWStructuredBuffer<uint2> chunks : register(MIRAI_REGISTER(u, SLOT_PASS3), space0);  // an item, and its first copy

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 local : SV_GroupThreadID) {
    uint at = dispatch_thread(group, local, CULL_GROUP);
    if (at == 0u) {
        cull_state[CULL_SINGLE_DISPATCH + 2u] = 1u;
        cull_state[CULL_CHUNK_DISPATCH + 2u] = 1u;
        cull_state[CULL_PICK_DISPATCH + 2u] = 1u;
        cull_state[CULL_LATE_DISPATCH + 2u] = 1u;
        cull_state[CULL_CANDIDATE_DISPATCH + 2u] = 1u;
    }
    if (at >= params.items) return;
    Cull_Item item = items[at];
    if (item.count == 0u) return;
    bool batched = (item.flags & ITEM_BATCH) != 0u;
    if (params.only != 0u && (batched || item.base + 1u != params.only)) return;
    Instance inst = batched ? batch_row(batch_of(frame.instance_count + item.base)) : instances[item.base];
    uint flags = inst.meta.w;
    bool shown = (flags & INSTANCE_FLAG_HIDDEN) == 0u && view_draws(inst.meta.x, flags);
    bool inside = box_in_view(inst.bounds_min, inst.bounds_max.xyz);
    if (!batched) probe_note(item.base, CULL_PROBE_TESTED | (shown ? CULL_PROBE_SHOWN : 0u) | (inside ? CULL_PROBE_INSIDE : 0u));
    if (!shown || !inside) return;
    uint count = batched ? min(batch_count(inst), item.count) : 1u;
    if (item.count <= CULL_FEW) {
        for (uint k = 0u; k < count; k++) singles[list_place(CULL_SINGLES, CULL_SINGLE_DISPATCH, CULL_GROUP)] = at | k << CULL_SINGLE_COPY;
        return;
    }
    for (uint first = 0u; first < count; first += CULL_GROUP) {
        uint place = list_place(CULL_CHUNKS, CULL_CHUNK_DISPATCH, 1u);
        if (place < params.chunks) chunks[place] = uint2(at, first);
    }
}
