#include "native.slang"
// The candidates the pyramid of this frame does not hide (cull.slang).
#include "cull.slang"

[[vk::binding(SLOT_PASS1, 0)]] StructuredBuffer<uint2> candidates : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] RWStructuredBuffer<uint2> picks : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS3, 0)]] RWStructuredBuffer<uint> draw_counts : register(MIRAI_REGISTER(u, SLOT_PASS3), space0);
[[vk::binding(SLOT_PASS4, 0)]] Texture2D<float4> pyramid : register(MIRAI_REGISTER(t, SLOT_PASS4), space0);

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 local : SV_GroupThreadID) {
    uint at = dispatch_thread(group, local, CULL_GROUP);
    if (at >= cull_state[CULL_CANDIDATES]) return;
    uint2 pick = candidates[at];
    Copy c = copies[pick.x];
    Chain chain = chains[c.chain];
    float3 low, high;
    if (copy_posed(c.shape)) {
        Instance inst = instances[copy_index(c)];
        low = inst.bounds_min;
        high = inst.bounds_max.xyz;
    } else {
        box_transformed(c.world, (chain.bounds_min - chain.corner) / chain.span, (chain.bounds_max - chain.corner) / chain.span, low, high);
        if (instance_batched(copy_index(c))) {
            float reach = batch_reach(batch_row(batch_of(copy_index(c))));
            low -= reach;
            high += reach;
        }
    }
    if (pyramid_hides(pyramid, params.pyramid_levels, low, high, frame.view_proj_unjittered, frame.camera_position.xyz)) return;
    probe_drawn(copy_index(c), shape_level(c.shape));
    picks[list_place(CULL_LATE_PICKS, CULL_LATE_DISPATCH, CULL_GROUP)] = pick;
    InterlockedAdd(draw_counts[pick.y], 1u);
}
