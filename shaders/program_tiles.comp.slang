#include "native.slang"
// The tiles of PROGRAM_TILE pixels of each Surface program of a view, and the
// indirect draw of each program over its tiles (resolve.vert). A program out
// of the view has no tiles. Phase 0, a group a tile: the programs its pixels
// show. Phase 1, one thread: where the tiles of each program start and its
// draw. Phase 2, a thread a tile: its place among those of its programs.
#include "visibility.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

// programs: the largest program id, plus one. detailed: the depth is that of the raster of the view, and programs take their detail.
struct Params_Block { uint2 tiles; uint programs; uint phase; uint detailed; uint pad0; uint pad1; uint pad2; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
// Of each tile, its programs plus one, 0 past the last.
[[vk::binding(SLOT_PASS0, 0)]] RWStructuredBuffer<uint> tile_programs : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);
// The draw of each program, four words (vertices, instances, first vertex, first instance), then of each program where its next tile goes.
[[vk::binding(SLOT_PASS1, 0)]] RWStructuredBuffer<uint> program_draws : register(MIRAI_REGISTER(u, SLOT_PASS1), space0);
// The tiles of each program, x | y << 16.
[[vk::binding(SLOT_PASS2, 0)]] RWStructuredBuffer<uint> program_tiles : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);
// The detail of each Surface program by its id, metres; 0: none (render.program_details).
[[vk::binding(SLOT_PASS3, 0)]] StructuredBuffer<float> program_details : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);
[[vk::binding(SLOT_PASS4, 0)]] Texture2D<float> depth : register(MIRAI_REGISTER(t, SLOT_PASS4), space0);

#define PROGRAM_WORDS (PROGRAM_CAPACITY / 32u)
groupshared uint shown[PROGRAM_WORDS]; // a bit for each program the tile shows

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 thread : SV_DispatchThreadID, uint local : SV_GroupIndex) {
    if (params.phase == 1u) {
        if (any(group.xy != 0u) || local != 0u) return;
        uint start = 0u;
        for (uint p = 0u; p < params.programs; p++) {
            uint count = program_draws[p * 4u + 1u];
            program_draws[p * 4u] = 6u;
            program_draws[p * 4u + 2u] = 0u;
            program_draws[p * 4u + 3u] = start;
            program_draws[params.programs * 4u + p] = start;
            start += count;
        }
        return;
    }
    if (params.phase == 2u) {
        if (any(thread.xy >= params.tiles)) return;
        uint first = (thread.y * params.tiles.x + thread.x) * PROGRAM_TILE_PROGRAMS;
        for (uint k = 0u; k < PROGRAM_TILE_PROGRAMS; k++) {
            uint program = tile_programs[first + k];
            if (program == 0u) break;
            uint place;
            InterlockedAdd(program_draws[params.programs * 4u + program - 1u], 1u, place);
            program_tiles[place] = thread.x | (thread.y << 16u);
        }
        return;
    }
    uint words = (params.programs + 31u) / 32u;
    if (local < words) shown[local] = 0u;
    GroupMemoryBarrierWithGroupSync();
    if (all(thread.xy < uint2(frame.resolution))) {
        uint2 id = visibility.Load(int3(int2(thread.xy), 0));
        if (id.x != 0u) {
            uint shows = materials[copies[id.x - 1u].material].shared.program_id;
            float detail = params.detailed != 0u && shows != 0u ? program_details[shows] : 0.0;
            float span = detail > 0.0 ? pixel_span(float2(thread.xy) + 0.5, depth.Load(int3(int2(thread.xy), 0))) : 0.0;
            uint program = pixel_program(shows, detail, thread.xy, span);
            InterlockedOr(shown[program >> 5u], 1u << (program & 31u));
        }
    }
    GroupMemoryBarrierWithGroupSync();
    if (local != 0u) return;
    uint first = (group.y * params.tiles.x + group.x) * PROGRAM_TILE_PROGRAMS;
    uint count = 0u;
    for (uint word = 0u; word < words; word++) {
        for (uint bits = shown[word]; bits != 0u && count < PROGRAM_TILE_PROGRAMS; bits &= bits - 1u) {
            uint program = word * 32u + firstbitlow(bits);
            InterlockedAdd(program_draws[program * 4u + 1u], 1u);
            tile_programs[first + count] = program + 1u;
            count++;
        }
    }
    if (count < PROGRAM_TILE_PROGRAMS) tile_programs[first + count] = 0u;
}
