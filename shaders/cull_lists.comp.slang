#include "native.slang"
// Each pick of a phase into the list of its draw (cull.slang).
//! variant maps MIRAI_CULL_MAPS=1
#include "cull.slang"

[[vk::binding(SLOT_PASS1, 0)]] StructuredBuffer<Cull_Draw> draws : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
#ifdef MIRAI_CULL_MAPS
[[vk::binding(SLOT_PASS2, 0)]] StructuredBuffer<uint4> picks : register(MIRAI_REGISTER(t, SLOT_PASS2), space0); // a copy, its draw of those of the targets, its shape and its face
#else
[[vk::binding(SLOT_PASS2, 0)]] StructuredBuffer<uint2> picks : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
#endif
[[vk::binding(SLOT_PASS3, 0)]] RWStructuredBuffer<uint> draw_starts : register(MIRAI_REGISTER(u, SLOT_PASS3), space0);
[[vk::binding(SLOT_PASS4, 0)]] RWStructuredBuffer<Listed> lists : register(MIRAI_REGISTER(u, SLOT_PASS4), space0);

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 local : SV_GroupThreadID) {
    uint at = dispatch_thread(group, local, CULL_GROUP);
    if (at >= cull_state[params.late != 0u ? CULL_LATE_PICKS : CULL_PICKS]) return;
#ifdef MIRAI_CULL_MAPS
    if (at >= params.capacity) return;
    uint4 pick = picks[at];
    uint shape = pick.z;
#else
    uint2 pick = picks[at];
    uint shape = copies[pick.x].shape;
#endif
    uint place;
    InterlockedAdd(draw_starts[pick.y], 1u, place);
    if (place >= params.capacity) return;
    Cull_Draw d = draws[pick.y % params.draws];
    Level l = levels[d.level];
    Listed entry;
    entry.copy = pick.x;
    entry.word = copy_posed(shape) ? copies[pick.x].places : l.word;
    entry.shape = shape;
    entry.triangle = (l.first_index + d.first) / 3u;
#ifdef MIRAI_CULL_MAPS
    if (pick.y / params.draws < MAP_TARGET_AROUND) entry.triangle = pick.w;
#endif
    lists[place] = entry;
}
