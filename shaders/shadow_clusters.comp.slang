#include "native.slang"
// cost: counts by mesh and material too (cost.slang), in the frame of a
// request alone.
//! constant cost MIRAI_COST
// The second pass of the cull of the maps of the shadows (shadow_cull.slang):
// a group for each chunk shadow_maps.comp handed over, a thread for each of
// its clusters. A cluster in the cut of its map, at the detail of its texel,
// that the map draws (shadow_map_draws: its box, at rest or posed by the skin
// this frame, reaches the volume of the map, is wide enough for its texels
// and, of a level of the sun, covers a square of it a receiver of the view
// reads and casts into the view) goes to the list the lists
// of the raster draw into the atlas (raster_lists.slang): in the tested
// raster bin those of masked materials, which their coverage decides, or in
// that of the program that decides it (mask_program_slot), all of
// them two-sided, with the slot of the program whose stage places them
// (batch_program_slot) where the map shows what it moves. One past the room
// of the list is left out and counted, and the list grows for the frames
// after.
#define SHADOW_RECEIVERS_SLOT SLOT_PASS6
#include "trace.slang"
#include "cut.slang"
#include "shadow_maps.slang"
#include "visibility.slang"
#include "raster_lists.slang"
#include "shadow_cull.slang"
#include "batch_cull.slang"
#include "cull_stats.slang"
#include "cost.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

[[vk::binding(SLOT_PASS1, 0)]] StructuredBuffer<uint4> chunks : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
// The state of the cull (render.Gpu_Cull_State): the chunks, the clusters
// listed, and the entries the round of the raster takes.
[[vk::binding(SLOT_PASS2, 0)]] RWStructuredBuffer<uint> shadow_state : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS3, 0)]] RWStructuredBuffer<Stats_Block> stats : register(MIRAI_REGISTER(u, SLOT_PASS3), space0);
// The clusters to draw, and of each what the passes of
// the raster keep (abi.RASTER_ENTRY_WORDS): its raster bin.
[[vk::binding(SLOT_PASS4, 0)]] RWStructuredBuffer<Visible_Cluster> entries : register(MIRAI_REGISTER(u, SLOT_PASS4), space0);
[[vk::binding(SLOT_PASS5, 0)]] RWStructuredBuffer<uint> raster_entries : register(MIRAI_REGISTER(u, SLOT_PASS5), space0);

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 lane : SV_GroupThreadID) {
    uint chunk = group.y * CULL_DISPATCH_X + group.x;
    if (chunk >= min(shadow_state[CULL_CHUNK_COUNT], params.chunk_capacity)) return;
    uint4 work = chunks[chunk];
    if (lane.x >= work.w) return;
    uint instance = work.x, map = shadow_level(work.y), k = work.z + lane.x;
    if (map >= sun_levels()) return;
    Instance inst = scene_instance(instance);
    Mesh mesh = meshes[instance_mesh(inst)];
    Cluster c = mesh_cluster(mesh, k);
    Shadow_Map m = sun_level(map);
    Detail detail = shadow_map_detail(m);
    if (!cluster_in_cut(detail, inst, instance_scale(inst), mesh, k, c, frame.cut.x)) return;
    float3 low, high;
    bool tightened = false;
    // Its box; of a pose not known yet, that of its instance.
    if (inst.pose_slot == INVALID) {
        cluster_world_box(inst, mesh, c, low, high);
        // What the vertex hook sways stays in its box grown by how far it sways
        // now, and what the function vertex of its programs moves, by its
        // reach, where the map draws it so (shadow_map_grown).
        if (instance_batched(instance)) {
            Instance row = batch_row(batch_of(instance));
            float growth = shadow_map_grown(m, row);
            float grown = batch_cull_reach(row, inst, high.y, growth);
            tightened = grown < growth;
            low -= grown;
            high += grown;
        }
    } else {
        Posed_Bounds pose;
        if (posed_bounds(pose_at(inst.pose_slot), k, pose)) instance_world_box(inst, pose.low, pose.high, low, high);
        else { low = inst.bounds_min.xyz; high = inst.bounds_max.xyz; }
    }
    if (!shadow_map_draws(map, m, low, high, tightened)) return;
    bool tested = ((inst.tested >> cluster_slot(c)) & 1u) != 0u || shadow_fade(work.y) != 0u;
    Cluster_Block b = cluster_block(mesh, c);
    Visible_Cluster entry;
    entry.instance = instance;
    entry.cluster = mesh_cluster_word(mesh, k);
    entry.program = work.y;
    entry.material = material_of(inst, cluster_material(mesh, c));
    entry.vertices = b.vertices;
    entry.triangles = b.triangles;
    entry.page = cluster_page_word(mesh, c);
    entry.along = cluster_along(detail, inst, instance_scale(inst), mesh, c, frame.cut.x);
    uint base = 0u;
    uint listed = WaveActiveCountBits(true);
    if (WaveIsFirstLane()) InterlockedAdd(shadow_state[CULL_LISTED], listed, base);
    uint slot = WaveReadLaneFirst(base) + WavePrefixCountBits(true);
    if (slot >= params.entry_capacity) {
        InterlockedAdd(stats[0].dropped[CULL_LIST_SHADOW_ENTRIES], 1u);
        InterlockedAdd(stats[0].shadow[SHADOW_STATS_LEFT], 1u);
        return;
    }
    entries[slot] = entry;
    // Both faces are drawn whatever the bin. The function vertex of its program
    // places it in a level of the sun whose texel shows what it moves; at rest
    // elsewhere, where that motion is under half a texel.
    float reach = instance_batched(instance) ? batch_programmed_reach(batch_row(batch_of(instance))) : 0.0;
    uint programmed = shadow_map_moves(m, reach) ? batch_program_slot(instance, entry.material) : 0u;
    float depth = dot(0.5 * (low + high) - m.origin, m.forward);
    float distance = saturate((depth - m.near) / (m.far - m.near));
    uint bucket = tested ? uint(distance * float(RASTER_DEPTH_BUCKETS - 1u)) : 0u;
    uint bin = RASTER_BIN_TWO_SIDED;
    if (tested) {
        Material row = material_row(entry.material, inst.material_values);
        bin |= RASTER_BIN_TESTED | raster_bin_of_program(mask_program_slot(row.alpha_mode, row.program_id));
    }
    raster_entries[slot * RASTER_ENTRY_WORDS + RASTER_ENTRY_BIN] = raster_listed_word(cull_listed_word(bin, bucket), programmed);
    raster_entries[slot * RASTER_ENTRY_WORDS + RASTER_ENTRY_ROUND] = 0u;
    // One chunk and sun level per group.
    uint last = WaveActiveMax(slot);
    uint kept = WaveActiveCountBits(true), masked = WaveActiveCountBits(tested);
    uint triangles = WaveActiveSum(cluster_triangle_count(c));
    if (WaveIsFirstLane()) {
        InterlockedMax(shadow_state[CULL_RASTER_PENDING + 1u], last + 1u);
        if (masked > 0u) InterlockedAdd(stats[0].shadow[SHADOW_STATS_MASKED], masked);
        if (kept > masked) InterlockedAdd(stats[0].shadow[SHADOW_STATS_CLUSTERS], kept - masked);
        InterlockedAdd(stats[0].shadow[SHADOW_STATS_TRIANGLES], triangles);
        InterlockedAdd(stats[0].shadow_rows[map * SHADOW_ROW_WORDS + SHADOW_ROW_CLUSTERS], kept);
    }
    if (MIRAI_COST) cost_add(instance_mesh(inst), entry.material, COST_SHADOW_CLUSTERS, 1u);
}
