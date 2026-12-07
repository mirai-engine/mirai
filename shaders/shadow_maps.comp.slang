#include "native.slang"
// The first passes of the cull of the clusters the maps of the shadows draw
// in a frame (shadow_maps.slang, shadow_cull.slang), over the maps the frame
// draws: every level of the sun, and the tiles of the lights whose casters
// changed. By batch (params.phase CULL_PHASE_BATCHES), a thread a batch drawn
// and a map: one whose box the map draws lists its groups of slots for that
// map. By instance, a group for each group of the instances of the scene and
// each map, then one for each group listed, a thread an instance: one the map
// draws hands the clusters of the cut of the map that its levels can take
// (instance_clusters) to shadow_clusters.comp in chunks, as cull.comp hands
// those the view draws to cull_clusters.comp. What passes the capacity of a
// list is counted, and it grows for the frames after.
#include "trace.slang"
#include "cut.slang"
#include "shadow_maps.slang"
#include "shadow_cull.slang"
#include "cull_stats.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

[[vk::binding(SLOT_PASS0, 0)]] StructuredBuffer<uint4> shadow_data : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
// Up to CULL_CHUNK clusters of an instance for a map: the instance, the map
// (with SHADOW_ENTRY_REST), the first cluster and how many.
[[vk::binding(SLOT_PASS1, 0)]] RWStructuredBuffer<uint4> chunks : register(MIRAI_REGISTER(u, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] RWStructuredBuffer<uint> shadow_state : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS3, 0)]] RWStructuredBuffer<Stats_Block> stats : register(MIRAI_REGISTER(u, SLOT_PASS3), space0);
// The groups of slots of the batches listed: the group among those of the
// batches, and from bit SHADOW_GROUP_DRAW which of the maps drawn it is for.
[[vk::binding(SLOT_PASS4, 0)]] RWStructuredBuffer<uint> groups : register(MIRAI_REGISTER(u, SLOT_PASS4), space0);
#define SHADOW_GROUP_DRAW 24u

Shadow_Map shadow_draw_map(uint draw, out uint map) {
    map = shadow_word(shadow_data, params.draws + draw);
    return shadow_map_at(shadow_data, params.rows, map);
}

// The groups of the pass by instance that are of the scene: its instances, for each map drawn.
uint scene_work() { return params.scene_groups * params.draw_count; }

// The pass by batch: a batch that casts and that the map draws lists its
// groups of slots after those of the scene in the dispatch by instance.
void cull_batch(uint thread) {
    uint b = thread / max(params.draw_count, 1u), draw = thread % max(params.draw_count, 1u);
    if (b >= frame.batches.z) return;
    Instance row = batch_row(b);
    if ((batch_classes(row) & RAY_SHADOWS) == 0u || (row.meta.w & (INSTANCE_FLAG_HIDDEN | INSTANCE_FLAG_BLENDED)) != 0u) return;
    uint map;
    Shadow_Map m = shadow_draw_map(draw, map);
    float sway = shadow_map_sways(m, batch_swayed(row)) ? batch_swayed(row) : 0.0;
    if (shadow_map_sun(m) && (frame.flags & FRAME_FLAG_VERTEX_PROGRAMS) != 0u) sway += batch_programmed_reach(row);
    float3 low = row.bounds_min.xyz - sway, high = row.bounds_max.xyz + sway;
    // None of its instances is wide enough for a texel of the map.
    if (batch_widest(row) < SHADOW_CASTER_TEXELS * shadow_map_texel(m, max(detail_span(shadow_map_detail(m), low, high).x, m.near))) return;
    if (!shadow_map_draws(m, low, high) || shadow_culled(m, low, high, batch_cull(row))) return;
    uint count = (batch_count(row) + BATCH_GROUP - 1u) / BATCH_GROUP, at;
    InterlockedAdd(shadow_state[CULL_SHADOW_GROUPS], count, at);
    uint kept = at >= params.group_capacity ? 0u : min(count, params.group_capacity - at);
    if (kept < count) InterlockedAdd(stats[0].dropped[CULL_LIST_SHADOW_GROUPS], count - kept);
    for (uint g = 0u; g < kept; g++) groups[at + g] = (batch_first(row) / BATCH_GROUP + g) | draw << SHADOW_GROUP_DRAW;
    if (kept > 0u) {
        uint total = scene_work() + at + kept;
        InterlockedMax(shadow_state[CULL_INSTANCE_DISPATCH], min(total, CULL_DISPATCH_X));
        InterlockedMax(shadow_state[CULL_INSTANCE_DISPATCH + 1u], (total + CULL_DISPATCH_X - 1u) / CULL_DISPATCH_X);
    }
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID, uint3 group_id : SV_GroupID, uint3 lane : SV_GroupThreadID) {
    if (params.phase == CULL_PHASE_BATCHES) {
        cull_batch(id.y * CULL_DISPATCH_X * MIRAI_GROUP_X + id.x);
        return;
    }
    uint group = group_id.y * CULL_DISPATCH_X + group_id.x, draw, instance;
    if (group < scene_work()) {
        draw = group / params.scene_groups;
        instance = (group % params.scene_groups) * MIRAI_GROUP_X + lane.x;
        if (instance >= frame.instance_count) return;
    } else {
        uint listed = group - scene_work();
        if (listed >= min(shadow_state[CULL_SHADOW_GROUPS], params.group_capacity)) return;
        uint word = groups[listed];
        draw = word >> SHADOW_GROUP_DRAW;
        instance = frame.instance_count + (word & ((1u << SHADOW_GROUP_DRAW) - 1u)) * BATCH_GROUP + lane.x;
    }
    uint map;
    Shadow_Map m = shadow_draw_map(draw, map);
    float cull = 0.0, swayed = 0.0;
    if (instance_batched(instance)) {
        Instance row = batch_row(batch_of(instance));
        // The slots after the last instance of a batch fill its last group.
        if (instance - frame.instance_count - batch_first(row) >= batch_count(row)) return;
        cull = batch_cull(row);
        if (shadow_map_sways(m, batch_swayed(row))) swayed = batch_swayed(row);
        // A level of the sun draws it where the function vertex of its programs puts it (batch_programmed).
        if (shadow_map_sun(m) && (frame.flags & FRAME_FLAG_VERTEX_PROGRAMS) != 0u) swayed += batch_programmed_reach(row);
    }
    Instance inst = scene_instance(instance);
    if ((inst.meta.w & INSTANCE_FLAG_HIDDEN) != 0u || (inst.meta.x & INSTANCE_UNSHADOWED) != 0u) return;
    // Glass casts no shadow in the maps, nor colors their light.
    if ((inst.meta.w & INSTANCE_FLAG_BLENDED) != 0u) return;
    Mesh mesh = meshes[instance_mesh(inst)];
    if (mesh.vertex_count == 0u || mesh.cluster_count == 0u) return;
    // What the vertex hook sways stays in its box grown by how far it sways now.
    float3 low = inst.bounds_min.xyz - swayed, high = inst.bounds_max.xyz + swayed;
    if (!shadow_map_draws(m, low, high) || shadow_culled(m, low, high, cull)) return;
    uint row = shadow_stat_row(map) * SHADOW_ROW_WORDS;
    InterlockedAdd(stats[0].shadow[SHADOW_STATS_INSTANCES], 1u);
    InterlockedAdd(stats[0].shadow_rows[row + SHADOW_ROW_INSTANCES + draw_kind(inst)], 1u);
    uint2 clusters = instance_clusters(shadow_map_detail(m), inst, mesh);
    uint count = (clusters.y + CULL_CHUNK - 1u) / CULL_CHUNK;
    uint base;
    InterlockedAdd(shadow_state[CULL_CHUNK_COUNT], count, base);
    uint kept = base >= params.chunk_capacity ? 0u : min(count, params.chunk_capacity - base);
    if (kept < count) InterlockedAdd(stats[0].dropped[CULL_LIST_SHADOW_CHUNKS], count - kept);
    // The tile of a light, which is kept, draws the instances of a batch at rest.
    uint what = map | (instance_batched(instance) && !shadow_map_sun(m) ? SHADOW_ENTRY_REST : 0u);
    for (uint k = 0u; k < kept; k++) {
        uint first = k * CULL_CHUNK;
        chunks[base + k] = uint4(instance, what, clusters.x + first, min(CULL_CHUNK, clusters.y - first));
    }
    if (kept > 0u) {
        uint total = base + kept;
        InterlockedMax(shadow_state[CULL_CHUNK_DISPATCH], min(total, CULL_DISPATCH_X));
        InterlockedMax(shadow_state[CULL_CHUNK_DISPATCH + 1u], (total + CULL_DISPATCH_X - 1u) / CULL_DISPATCH_X);
    }
}
