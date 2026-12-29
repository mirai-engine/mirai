#include "native.slang"
//! per vertex program
// shadow: of a round of the maps of the shadows, whose list holds the
// clusters their cull hands each map (shadow_clusters.comp).
//! variant shadow MIRAI_RASTER_SHADOW=1
// cost: counts by mesh and material too (cost.slang), in the frame of a
// request alone, of the view and of the maps.
//! constant cost MIRAI_COST
// The vertices a round of the raster of the visibility target draws
// (raster_lists.slang), a group a cluster of those the round takes that no
// round listed yet: each of its vertices is placed once, where
// gbuffer_build.slang puts it, with what its pose, its islands and the
// vertex hook of a batch move it by. Drop triangles that cover no pixel
// (raster_triangle_shows) or fall entirely in finer sun levels, including
// the filter margin (shadow_inside_inner). The vertices of the remaining
// triangles take the next places of the list, in the order the
// cluster has them, and the entry keeps where they start, which triangles
// show and which vertices they use for raster_triangles.comp. A cluster
// whose vertices or triangles find no room in their lists is left to the
// next round, which starts them again; the last round of a view has none
// after it, and counts what it leaves out. What the view would hold in one
// round, what its clusters write and what the last leaves out, is what the
// lists grow to (CULL_RASTER_NEED). Of the maps, a cluster is placed
// as its map draws it (at rest or as its pose and the vertex hook have it,
// with its islands as the cut of its map sees them), and a triangle kept
// where it covers a texel center of the square of its map, of a closed mesh
// the faces toward the sun alone, else both; the rounds share the same lists
// as the view (Stats_Block.shadow_need).
// The stage itself leaves out a cluster whose entry names the slot of a
// program (raster_listed_slot: of an instance of a batch that the function
// vertex of that program moves, batch_program_slot): the stage of that
// program (raster_vertices__<program>) takes only the entries
// raster_programs.comp lists for its slot (params.slot), and places each
// vertex where that function puts it. A frame without such a batch runs this
// one alone.
#define MIRAI_BATCHES
#include "gbuffer_vertex.slang"
#include "visibility.slang"
#include "raster_lists.slang"
#include "cull_stats.slang"
#include "cost.slang"
#ifdef MIRAI_RASTER_SHADOW
#include "shadow_cull.slang"
#endif
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

// last: no round follows this one; margin: how far a device may move a
// corner as it places it on its grid, in pixels (raster_triangle_shows). Of
// the maps, those of shadow_cull.slang.
#ifndef MIRAI_RASTER_SHADOW
struct Params_Block {
    uint round; uint last; uint vertex_capacity; uint triangle_capacity;
    float margin; uint slot; uint moved_offset; uint moved_words;
};
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
#endif
[[vk::binding(SLOT_PASS0, 0)]] RWStructuredBuffer<uint> cull_state : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] RWStructuredBuffer<Stats_Block> stats : register(MIRAI_REGISTER(u, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] StructuredBuffer<Visible_Cluster> visible : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS3, 0)]] RWStructuredBuffer<Raster_Vertex> raster_vertices : register(MIRAI_REGISTER(u, SLOT_PASS3), space0);
// Of each tested bin, the triangles of each depth bucket (raster_depth_word).
[[vk::binding(SLOT_PASS4, 0)]] RWStructuredBuffer<uint> depth_buckets : register(MIRAI_REGISTER(u, SLOT_PASS4), space0);
[[vk::binding(SLOT_PASS5, 0)]] RWStructuredBuffer<uint> raster_entries : register(MIRAI_REGISTER(u, SLOT_PASS5), space0);
#ifdef MIRAI_PROGRAM_VERTEX
// The rows of the slots (abi.RASTER_PROGRAM_ROW_WORDS), then the entries of
// the round of each, from where its row says (raster_programs.comp).
[[vk::binding(SLOT_PASS9, 0)]] StructuredBuffer<uint> program_entries : register(MIRAI_REGISTER(t, SLOT_PASS9), space0);
#endif
#if defined(MIRAI_HOOK_VERTEX) && !defined(MIRAI_RASTER_SHADOW)
#define MIRAI_RASTER_MOVED
groupshared uint moved_positions;
[[vk::binding(SLOT_PASS6, 0)]] RWStructuredBuffer<uint> visible_moved : register(MIRAI_REGISTER(u, SLOT_PASS6), space0);
void store_position(uint at, float3 world) {
    [unroll] for (uint i = 0u; i < 3u; i++) visible_moved[at + i] = asuint(world[i]);
}
#endif
#include <extension_vertex.slang>
#include "gbuffer_build.slang"

#define VERTEX_TURNS (CLUSTER_VERTICES / MIRAI_GROUP_X)
#define TRIANGLE_TURNS (CLUSTER_TRIANGLES / MIRAI_GROUP_X)
#define USED_WORDS (CLUSTER_VERTICES / 32u)
#define SHOWN_WORDS (CLUSTER_TRIANGLES / 32u)

// Where the raster has each vertex of the cluster, in clip space.
groupshared float4 clips[CLUSTER_VERTICES];
// A bit a vertex a triangle that shows uses, and a bit a triangle that shows.
groupshared uint used[USED_WORDS];
groupshared uint used_first[USED_WORDS];
groupshared uint shown[SHOWN_WORDS];
// Its triangles smaller than a pixel (raster_triangle_shows).
groupshared uint small_count;
// Where the vertices of the cluster start in the list; INVALID: it is left out.
groupshared uint first_vertex;
// A list was full before the group began: the cluster goes to the next round as it is.
groupshared uint full;
#if defined(MIRAI_HOOK_VERTEX) && defined(MIRAI_RASTER_SHADOW)
// What the vertex hook moves the instance of the cluster by (gbuffer_moved).
groupshared float4 cluster_moved;
#endif

// What a cluster writes of each list, added to what the view, or the round
// of the maps, needs of them.
void raster_need(uint vertices, uint triangles) {
    uint before;
    InterlockedAdd(cull_state[CULL_RASTER_NEED], vertices, before);
#ifdef MIRAI_RASTER_SHADOW
    InterlockedMax(stats[0].shadow_need[0], before + vertices);
#endif
    InterlockedAdd(cull_state[CULL_RASTER_NEED + 1u], triangles, before);
#ifdef MIRAI_RASTER_SHADOW
    InterlockedMax(stats[0].shadow_need[1], before + triangles);
#endif
}

// A cluster that found no room in a list: the next round takes it, or, with
// none to follow, it is left out and what it lacked of each list is counted.
void cluster_left(uint e, uint vertices, uint triangles) {
    if (params.last == 0u) {
        InterlockedMin(cull_state[CULL_RASTER_PENDING], e);
        InterlockedMax(cull_state[CULL_RASTER_PENDING + 1u], e + 1u);
#ifndef MIRAI_RASTER_SHADOW
        InterlockedAdd(stats[0].raster[2], 1u);
#endif
        return;
    }
#ifdef MIRAI_RASTER_SHADOW
    InterlockedAdd(stats[0].shadow[SHADOW_STATS_LEFT], 1u);
#else
    if (vertices != 0u) InterlockedAdd(cull_state[CULL_DROPPED + CULL_LIST_RASTER_VERTICES], vertices);
    if (triangles != 0u) InterlockedAdd(cull_state[CULL_DROPPED + CULL_LIST_RASTER_TRIANGLES], triangles);
#endif
}

// What the count of a request adds of a cluster as its round decides it: of
// the view, the cluster and its triangles once it is drawn or left out for
// good, and the triangles that show of one drawn; of the maps, the triangles
// of one drawn into its map.
void raster_cost(Visible_Cluster entry, uint mesh, bool listed, uint shown, uint triangles) {
#ifdef MIRAI_RASTER_SHADOW
    if (listed) cost_add(mesh, entry.material, COST_SHADOW_TRIANGLES, shown);
#else
    if (!listed && params.last == 0u) return;
    cost_add(mesh, entry.material, COST_CLUSTERS, 1u);
    cost_add(mesh, entry.material, COST_TRIANGLES, triangles);
    if (listed) cost_add(mesh, entry.material, COST_RASTER_TRIANGLES, shown);
#endif
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 lane : SV_GroupThreadID) {
    uint g = raster_group(group);
#ifdef MIRAI_PROGRAM_VERTEX
    uint slot_row = params.slot * RASTER_PROGRAM_ROW_WORDS;
    if (g >= program_entries[slot_row + RASTER_PROGRAM_COUNT]) return;
    uint e = program_entries[RASTER_PROGRAM_WORDS + program_entries[slot_row + RASTER_PROGRAM_OFFSET] + g];
    uint record = e * RASTER_ENTRY_WORDS;
#else
    if (g >= cull_state[CULL_RASTER_COUNT]) return;
    uint e = cull_state[CULL_RASTER_FIRST] + g;
    uint record = e * RASTER_ENTRY_WORDS;
    if (!raster_round_pending(raster_entries[record + RASTER_ENTRY_ROUND])) return;
    if (raster_listed_slot(raster_entries[record + RASTER_ENTRY_BIN]) != 0u) return;
#endif
    Visible_Cluster entry = visible[e];
#ifdef MIRAI_RASTER_SHADOW
    entry.program = shadow_level(entry.program);
#endif

    Cluster c = cluster_at(entry.cluster);
    Instance inst = scene_instance<true>(entry.instance);
    // A list is full for good once it is passed: no vertex is placed for a
    // cluster it has no room for, which a round after takes. The last finds
    // what the cluster would write, which it counts.
    if (lane.x == 0u) {
        full = params.last == 0u && (cull_state[CULL_RASTER_VERTICES] >= params.vertex_capacity || cull_state[CULL_RASTER_TRIANGLES] >= params.triangle_capacity) ? 1u : 0u;
        if (full != 0u) cluster_left(e, 0u, 0u);
#if defined(MIRAI_HOOK_VERTEX) && defined(MIRAI_RASTER_SHADOW)
        // The maps leave the vertex hook of a batch out, but where they draw
        // one that sways as it sways (shadow_map_moves).
        bool hooked = full == 0u && instance_batched(entry.instance) && shadow_map_sways(sun_level(entry.program), frame.cut.z)
            && batch_sway(batch_row(batch_of(entry.instance))) > 0.0
            && shadow_map_moves(sun_level(entry.program), batch_swayed(batch_row(batch_of(entry.instance))));
        cluster_moved = hooked ? gbuffer_moved(entry.instance, inst, inst.world, frame.time.x) : float4(0.0);
#endif
    }
    GroupMemoryBarrierWithGroupSync();
    if (full != 0u) return;
    Mesh mesh = meshes[instance_mesh(inst)];
    Cluster_Block b = visible_block(mesh, c, entry);
    uint vertex_count = cluster_vertex_count(c), triangle_count = cluster_triangle_count(c);
    uint bin = cull_listed_bin(raster_entries[record + RASTER_ENTRY_BIN]);
    // What mirrors its mesh, or a view that mirrors the world, turns its winding around.
    bool mirrored = instance_mirrored(inst) != view_mirrored();
#ifdef MIRAI_RASTER_SHADOW
    // The square of its map in the atlas.
    Shadow_Map map = sun_level(entry.program);
    float4 window = shadow_atlas_window(map);
    float2 resolution = shadow_atlas_size(map);
    // Along every line of the light the first face of a closed mesh it meets
    // turns toward the sun, so the faces turned away add no depth the map
    // keeps. An open mesh, or a tested one whose front its mask may cut away,
    // draws both. The axes of a map turn the other way from those of a view
    // (shadow_map_local), so a face toward the sun winds clockwise there,
    // whether or not the view mirrors the world.
    bool two_sided = (mesh.flags & MESH_FLAG_CLOSED) == 0u || (bin & RASTER_BIN_TESTED) != 0u;
    bool turned = !view_mirrored();
    Gbuffer_Cluster k = (Gbuffer_Cluster)0;
    k.posed = INVALID;
    k.first_vertex = 0u;
    if (inst.pose_slot != INVALID) {
        Pose_Slot p = pose_at(inst.pose_slot);
        if ((p.flags & POSE_FLAG_SWAYS) == 0u || shadow_map_sways(map, frame.cut.w)) {
            k.posed = p.posed_word;
            k.first_vertex = p.first_vertex;
        }
    }
    k.along = entry.along;
#ifdef MIRAI_HOOK_VERTEX
    k.moved = cluster_moved;
#endif
#ifdef GBUFFER_PROGRAMMED
    k.material = entry.material;
    gbuffer_cluster_program(k, entry.instance, inst);
#endif
#else
    float4 window = float4(0.0, 0.0, frame.resolution);
    float2 resolution = frame.resolution;
    bool two_sided = (bin & RASTER_BIN_TWO_SIDED) != 0u;
    bool turned = false;
    Gbuffer_Cluster k = gbuffer_cluster_of(entry.instance, inst, mesh, entry.material, entry.along);
#ifdef MIRAI_HOOK_VERTEX
    if (instance_batched(entry.instance)) gbuffer_visible_moved(k, e);
#endif
#endif

    float3 positions[VERTEX_TURNS];
    for (uint turn = 0u; turn < VERTEX_TURNS; turn++) {
        uint local = lane.x + turn * MIRAI_GROUP_X;
        positions[turn] = float3(0.0);
        if (local >= vertex_count) continue;
        positions[turn] = gbuffer_local_place(inst, mesh, c, b, k, local).world;
#ifdef MIRAI_RASTER_SHADOW
        float4 inside;
        float4 projected = shadow_map_clip(map, shadow_map_local(map, positions[turn]));
        positions[turn] = projected.xyz;
        clips[local] = shadow_atlas_clip(map, projected, inside);
#else
        clips[local] = view_clip(positions[turn]);
#endif
    }
    if (lane.x < USED_WORDS) used[lane.x] = 0u;
    if (lane.x < SHOWN_WORDS) shown[lane.x] = 0u;
    if (lane.x == 0u) small_count = 0u;
    GroupMemoryBarrierWithGroupSync();

    for (uint turn = 0u; turn < TRIANGLE_TURNS; turn++) {
        uint t = lane.x + turn * MIRAI_GROUP_X;
        if (t >= triangle_count) continue;
        uint3 corners = block_triangle(b, t);
        // Those draw their triangles the other way round, so that their front faces stay front.
        if (mirrored) corners = corners.xzy;
        if (corners.x == corners.y || corners.y == corners.z || corners.x == corners.z) continue;
        bool small;
        float4 pixels;
        uint3 wound = turned ? corners.xzy : corners;
        bool shows = raster_triangle_shows(clips[wound.x], clips[wound.y], clips[wound.z], two_sided, window, resolution, params.margin, small, pixels);
        uint smalls = WaveActiveCountBits(small);
        if (WaveIsFirstLane() && smalls != 0u) InterlockedAdd(small_count, smalls);
        if (!shows) continue;
#ifdef MIRAI_RASTER_SHADOW
        // The window already counts rows up from the bottom, like the map span.
        float texel = shadow_map_texel(map);
        float2 center = map.span.xy + (0.5 * (pixels.xy + pixels.zw + 1.0) - window.xy) * texel;
        float2 extent = 0.5 * (pixels.zw - pixels.xy) * texel;
        if (shadow_inside_inner(map, center, extent)) continue;
#endif
        InterlockedOr(shown[t >> 5u], 1u << (t & 31u));
        InterlockedOr(used[corners.x >> 5u], 1u << (corners.x & 31u));
        InterlockedOr(used[corners.y >> 5u], 1u << (corners.y & 31u));
        InterlockedOr(used[corners.z >> 5u], 1u << (corners.z & 31u));
    }
    GroupMemoryBarrierWithGroupSync();

    if (lane.x == 0u) {
        uint vertices = 0u, triangles = 0u;
        for (uint word = 0u; word < USED_WORDS; word++) {
            used_first[word] = vertices;
            vertices += countbits(used[word]);
        }
        for (uint word = 0u; word < SHOWN_WORDS; word++) triangles += countbits(shown[word]);
        uint first = 0u, before = 0u;
        bool listed = true;
        if (triangles != 0u) {
            InterlockedAdd(cull_state[CULL_RASTER_VERTICES], vertices, first);
            InterlockedAdd(cull_state[CULL_RASTER_TRIANGLES], triangles, before);
            bool room = first + vertices <= params.vertex_capacity, room_triangles = before + triangles <= params.triangle_capacity;
            listed = room && room_triangles;
            if (listed || params.last != 0u) raster_need(vertices, triangles);
            if (listed) {
#ifdef MIRAI_RASTER_SHADOW
                InterlockedAdd(stats[0].shadow[SHADOW_STATS_VERTICES], vertices);
                InterlockedAdd(stats[0].shadow[SHADOW_STATS_RASTER_TRIANGLES], triangles);
#else
                InterlockedAdd(stats[0].raster[0], vertices);
                InterlockedAdd(stats[0].raster[1], triangles);
#endif
                InterlockedAdd(cull_state[CULL_RASTER_COUNTS + raster_bin_index(bin)], triangles);
                if (raster_bin_sorted(bin)) {
                    uint bucket = cull_listed_bucket(raster_entries[record + RASTER_ENTRY_BIN]);
                    InterlockedAdd(depth_buckets[raster_depth_word(bin & RASTER_BIN_TWO_SIDED, bucket)], triangles);
                }
            } else {
                cluster_left(e, room ? 0u : vertices, room_triangles ? 0u : triangles);
            }
        }
        if (MIRAI_COST) raster_cost(entry, instance_mesh(inst), listed, triangles, triangle_count);
        // Once: a cluster left to the next round is tested again there.
        uint kind = draw_kind(inst);
#ifdef MIRAI_RASTER_SHADOW
        uint row = entry.program * SHADOW_ROW_WORDS;
        if (listed && triangles != 0u) {
            InterlockedAdd(stats[0].shadow[SHADOW_STATS_RASTERED + kind], triangles);
            InterlockedAdd(stats[0].shadow_rows[row + SHADOW_ROW_RASTERED + kind], triangles);
        }
        if (listed && small_count != 0u) {
            InterlockedAdd(stats[0].shadow[SHADOW_STATS_SMALL + kind], small_count);
            InterlockedAdd(stats[0].shadow_rows[row + SHADOW_ROW_SMALL + kind], small_count);
        }
#else
        if (listed && triangles != 0u) InterlockedAdd(stats[0].rastered[kind], triangles);
        if (listed && small_count != 0u) InterlockedAdd(stats[0].small[kind], small_count);
#endif
        first_vertex = listed && triangles != 0u ? first : INVALID;
#ifdef MIRAI_RASTER_MOVED
        // A cluster owns its range only in the round that draws it. Keep local
        // indices for the resolve. Surface programs also change the attributes.
        moved_positions = 0u;
        if (first_vertex != INVALID && instance_batched(entry.instance)) {
            if (params.slot == 0u && (any(k.moved != 0.0) || any(k.before != 0.0))) {
                uint begin;
                InterlockedAdd(cull_state[CULL_MOVED_VERTICES], vertex_count, begin);
                uint stride = gbuffer_position_stride();
                if (begin + vertex_count <= params.moved_words / stride)
                    moved_positions = params.moved_offset + begin * stride;
            }
            visible_moved[e * MOVED_CLUSTER_WORDS] = moved_positions;
        }
#endif
        if (listed) {
            raster_entries[record + RASTER_ENTRY_VERTICES] = first;
            raster_entries[record + RASTER_ENTRY_TRIANGLES] = triangles;
            raster_entries[record + RASTER_ENTRY_ROUND] = raster_round_word(params.round, mirrored);
            for (uint word = 0u; word < SHOWN_WORDS; word++) raster_entries[record + RASTER_ENTRY_SHOWN + word] = shown[word];
            for (uint word = 0u; word < USED_WORDS; word++) raster_entries[record + RASTER_ENTRY_USED + word] = used[word];
        }
    }
    GroupMemoryBarrierWithGroupSync();

    if (first_vertex == INVALID) return;
    for (uint turn = 0u; turn < VERTEX_TURNS; turn++) {
        uint local = lane.x + turn * MIRAI_GROUP_X;
        if (local >= vertex_count || (used[local >> 5u] & (1u << (local & 31u))) == 0u) continue;
        uint place = first_vertex + raster_rank(used[local >> 5u], used_first[local >> 5u], local);
        Raster_Vertex v;
        v.position = positions[turn];
#ifdef MIRAI_RASTER_MOVED
        if (moved_positions != 0u) {
            uint at = moved_positions + local * gbuffer_position_stride();
            store_position(at, v.position);
            if ((frame.flags & FRAME_FLAG_MOTION) != 0u && !k.still) {
                // Where its instance stood, moved as the hook did then.
                inst.world = inst.prev_world;
                k.moved = k.before;
                store_position(at + 3u, gbuffer_local_place(inst, mesh, c, b, k, local).world);
            }
        }
#endif
        v.source = raster_source(e, local);
#ifdef MIRAI_RASTER_SHADOW
        if ((bin & RASTER_BIN_TESTED) == 0u) v.source = entry.program;
#endif
        raster_vertices[place] = v;
    }
}
