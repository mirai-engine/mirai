#include "native.slang"
// The draws with picks of a phase (cull.slang), one after the other in the
// arguments of their class, and where the list of each starts. maps: of each
// target of the maps, its draws apart.
//! variant maps MIRAI_CULL_MAPS=1
#include "cull.slang"

[[vk::binding(SLOT_PASS1, 0)]] StructuredBuffer<Cull_Draw> draws : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] RWStructuredBuffer<uint> draw_counts : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS3, 0)]] RWStructuredBuffer<uint> draw_starts : register(MIRAI_REGISTER(u, SLOT_PASS3), space0); // of each draw, where its next pick goes
[[vk::binding(SLOT_PASS4, 0)]] RWStructuredBuffer<uint> arguments : register(MIRAI_REGISTER(u, SLOT_PASS4), space0);   // DRAW_WORDS each

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 local : SV_GroupThreadID) {
    uint at = dispatch_thread(group, local, CULL_GROUP);
#ifdef MIRAI_CULL_MAPS
    if (at >= params.draws * MAP_TARGETS) return;
    uint target = at / params.draws;
#else
    if (at >= params.draws) return;
    uint target = params.late;
#endif
    uint count = draw_counts[at];
    if (count == 0u) return;
    // The next phase counts again from zero.
    draw_counts[at] = 0u;
    Cull_Draw d = draws[at % params.draws];
    uint start;
    InterlockedAdd(cull_state[CULL_LISTED], count, start);
    draw_starts[at] = start;
    // A level may have no triangle of a slot.
    if (d.index_count == 0u) return;
    uint slot;
    InterlockedAdd(arguments[target * CLASSES + d.draw_class], 1u, slot);
#ifdef MIRAI_CULL_MAPS
    uint head = MAP_TARGETS * CLASSES;
#else
    uint head = DRAWS_FIRST;
#endif
    uint word = head + (class_first_draw(d.draw_class) + slot + target * params.draws) * DRAW_WORDS;
    Level l = levels[d.level];
    arguments[word] = d.index_count;
    arguments[word + 1u] = count;
    arguments[word + 2u] = l.first_index + d.first;
    arguments[word + 3u] = 0u;
    arguments[word + 4u] = start;
    InterlockedAdd(cull_state[CULL_STATS], 1u);
    InterlockedAdd(cull_state[CULL_STATS + 1u], count);
    InterlockedAdd(cull_state[CULL_STATS + 2u], count * (d.index_count / 3u));
}
