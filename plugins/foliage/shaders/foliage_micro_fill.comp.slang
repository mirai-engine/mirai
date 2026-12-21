// Submit original transforms. The renderer selects triangle detail for each copy.
#include "foliage_micro.slang"
#include "batch_instance.slang"
#include "group_lod.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

[[vk::binding(SLOT_PASS0, 0)]] StructuredBuffer<Micro_Instance> micro_instances : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] StructuredBuffer<uint> micro_counts : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
// The u32 pool of the scene, where the batches are (render.pass_batch_target).
[[vk::binding(SLOT_PASS3, 0)]] RWStructuredBuffer<uint> pool : register(MIRAI_REGISTER(u, SLOT_PASS3), space0);
[[vk::binding(SLOT_PASS4, 0)]] StructuredBuffer<Micro_Slot> micro_slots : register(MIRAI_REGISTER(t, SLOT_PASS4), space0);
[[vk::binding(SLOT_PASS5, 0)]] StructuredBuffer<Micro_Look> micro_looks : register(MIRAI_REGISTER(t, SLOT_PASS5), space0);
// The slots of the tiles the view sees, a group of threads each along y.
[[vk::binding(SLOT_PASS6, 0)]] StructuredBuffer<uint> micro_seen : register(MIRAI_REGISTER(t, SLOT_PASS6), space0);
// Counters for visible instances and overflow.
[[vk::binding(SLOT_PASS7, 0)]] RWStructuredBuffer<uint> counters : register(MIRAI_REGISTER(u, SLOT_PASS7), space0);

// Whether a sphere of the world is within every plane of the frustum of the view.
bool micro_seen_by_view(float3 center, float radius) {
    for (int k = 0; k < 6; k++) {
        float4 plane = frame.frustum[k];
        if (dot(plane.xyz, center) + plane.w < -radius) return false;
    }
    return true;
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 dispatch_id : SV_DispatchThreadID, uint3 group_id : SV_GroupID) {
    uint slot_index = micro_seen[group_id.y];
    Micro_Slot slot = micro_slots[slot_index];
    uint i = dispatch_id.x;
    if (slot.info.w == MICRO_NOT_GENERATED || i >= min(micro_counts[slot_index], slot.info.y)) return;
    Micro_Look look = micro_looks[slot.info.z];
    if (look.target.z == 0u) return;
    Micro_Instance inst = micro_instances[slot.info.x + i];
    float3 local = micro_local(inst, slot);
    float3 pivot = transform_point(slot.world, local);
    // A sphere about where it stands that holds it however it is turned,
    // bent by the wind (a quarter of its size more), and as much as the one
    // a group keeps spreads (GROUP_SPREAD_MAX) until its group says.
    float largest = max(look.scale.y, look.scale.y * look.scale.w) * look.turn.w;
    float radius = ((length(look.sphere.xyz) + look.sphere.w) * largest + max(abs(look.offset.x), abs(look.offset.y)) * look.turn.w) * 1.25;
    if (!micro_seen_by_view(pivot, inst.group_rank != 0u ? radius * 8.35 : radius)) return;
    Micro_Place m = micro_place(inst, slot, look, local);
    float3 offset = m.place - look.anchor.xyz;
    // Skip only copies that the shared LOD would shrink to zero area, and
    // those it does not spread into the view.
    if (inst.group_rank != 0u) {
        float3 grown;
        if (!group_scale(look.anchor.w, inst.group_rank, m.place, grown)) return;
        if (!micro_seen_by_view(pivot, radius * max(grown.x, max(grown.y, grown.z)))) return;
    }
    uint lanes = WaveActiveCountBits(true), first = 0u;
    if (WaveIsFirstLane()) {
        InterlockedAdd(pool[look.target.y], lanes, first);
        InterlockedAdd(counters[0], lanes);
    }
    uint at = WaveReadLaneFirst(first) + WavePrefixCountBits(true);
    if (at >= look.target.z) {
        InterlockedAdd(counters[1], 1u);
        return;
    }
    batch_instance_write(pool, look.target.x + at * BATCH_WORDS, offset, m.rotation, m.size);
    pool[look.target.x + at * BATCH_WORDS + 5u] |= inst.group_rank << 16u;
}
