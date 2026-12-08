#include "native.slang"
// The entries of a round of the raster (raster_lists.slang) that the stage of
// a program places (raster_listed_slot: of an instance of a batch the function
// vertex of that program moves), listed apart by slot, so the stage of each
// program takes its own alone (raster_vertices__<program>) and that of the
// engine leaves them out. Only in a frame with such programs, after
// raster_round.comp, in four passes over the rows of the slots
// (abi.RASTER_PROGRAM_ROW_WORDS) that start the buffer of the lists, the
// entries after them: begin (one group) sizes the passes over the entries of
// the round, a thread an entry; count tallies the pending entries of each
// slot, one atomic a slot a group; offsets (one group) gives each slot its run
// of the list and the dispatch of its stage, a group an entry in rows of
// CULL_DISPATCH_X (raster_group); scatter writes each entry into the run of
// its slot. An entry left to the next round is listed again by that round.
#include "scene.slang"
#include "raster_lists.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1
#define RASTER_PROGRAMS_BEGIN 0u
#define RASTER_PROGRAMS_COUNT 1u
#define RASTER_PROGRAMS_OFFSETS 2u
#define RASTER_PROGRAMS_SCATTER 3u

// mode: RASTER_PROGRAMS_*; slots: the slots of the frame (vertex_program_slot).
struct Params_Block { uint mode; uint slots; uint pad0; uint pad1; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS0, 0)]] StructuredBuffer<uint> cull_state : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS5, 0)]] StructuredBuffer<uint> raster_entries : register(MIRAI_REGISTER(t, SLOT_PASS5), space0);
[[vk::binding(SLOT_PASS9, 0)]] RWStructuredBuffer<uint> program_entries : register(MIRAI_REGISTER(u, SLOT_PASS9), space0);

// The entries of each slot a group holds, then where they start in the run of their slot.
groupshared uint group_tally[VERTEX_PROGRAM_SLOTS + 1u];

// The dispatch of `count` groups in rows of CULL_DISPATCH_X at word `at`.
void dispatch_write(uint at, uint count) {
    program_entries[at] = min(count, CULL_DISPATCH_X);
    program_entries[at + 1u] = (count + CULL_DISPATCH_X - 1u) / CULL_DISPATCH_X;
    program_entries[at + 2u] = 1u;
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 lane : SV_GroupThreadID) {
    uint slots = min(params.slots, VERTEX_PROGRAM_SLOTS);
    if (params.mode == RASTER_PROGRAMS_BEGIN) {
        for (uint s = 1u + lane.x; s <= slots; s += MIRAI_GROUP_X) program_entries[s * RASTER_PROGRAM_ROW_WORDS + RASTER_PROGRAM_TALLY] = 0u;
        if (lane.x == 0u) dispatch_write(RASTER_PROGRAM_DISPATCH, (cull_state[CULL_RASTER_COUNT] + MIRAI_GROUP_X - 1u) / MIRAI_GROUP_X);
        return;
    }
    if (params.mode == RASTER_PROGRAMS_OFFSETS) {
        if (lane.x != 0u) return;
        uint running = 0u;
        for (uint s = 1u; s <= slots; s++) {
            uint row = s * RASTER_PROGRAM_ROW_WORDS, count = program_entries[row + RASTER_PROGRAM_TALLY];
            program_entries[row + RASTER_PROGRAM_COUNT] = count;
            program_entries[row + RASTER_PROGRAM_OFFSET] = running;
            program_entries[row + RASTER_PROGRAM_CURSOR] = 0u;
            dispatch_write(row + RASTER_PROGRAM_DISPATCH, count);
            running += count;
        }
        return;
    }
    // Count and scatter: a thread an entry of the round, the slot of a pending one.
    for (uint s = lane.x; s <= slots; s += MIRAI_GROUP_X) group_tally[s] = 0u;
    GroupMemoryBarrierWithGroupSync();
    uint i = raster_group(group) * MIRAI_GROUP_X + lane.x;
    uint e = cull_state[CULL_RASTER_FIRST] + i, slot = 0u;
    if (i < cull_state[CULL_RASTER_COUNT]) {
        uint record = e * RASTER_ENTRY_WORDS;
        if (raster_round_pending(raster_entries[record + RASTER_ENTRY_ROUND])) slot = raster_listed_slot(raster_entries[record + RASTER_ENTRY_BIN]);
        if (slot > slots) slot = 0u;
    }
    uint mine = 0u;
    if (slot != 0u) InterlockedAdd(group_tally[slot], 1u, mine);
    GroupMemoryBarrierWithGroupSync();
    uint word = params.mode == RASTER_PROGRAMS_COUNT ? RASTER_PROGRAM_TALLY : RASTER_PROGRAM_CURSOR;
    for (uint s = 1u + lane.x; s <= slots; s += MIRAI_GROUP_X) {
        uint taken = group_tally[s], at = 0u;
        if (taken != 0u) InterlockedAdd(program_entries[s * RASTER_PROGRAM_ROW_WORDS + word], taken, at);
        group_tally[s] = at;
    }
    if (params.mode == RASTER_PROGRAMS_COUNT) return;
    GroupMemoryBarrierWithGroupSync();
    if (slot == 0u) return;
    uint row = slot * RASTER_PROGRAM_ROW_WORDS;
    program_entries[RASTER_PROGRAM_WORDS + program_entries[row + RASTER_PROGRAM_OFFSET] + group_tally[slot] + mine] = e;
}
