#include "native.slang"
// The draws of the passes that draw instances by themselves
// (render/cluster_draws.odin), a group an entry: of the clusters of its
// instance the pick of the pass takes, those that show go, in the order of
// its mesh, to the run of the list of the entry while it has room, and its
// draw (rhi.Draw_Indirect) takes CLUSTER_DRAW_VERTICES vertices of each
// (gbuffer_draw.slang), its first instance the instance. An entry takes the
// clusters of the materials of one Surface program, or of a decal one slot of
// its mesh. The picks of the cut take the clusters the cut of the view draws
// (cut.slang), tested by their boxes as the cull of the view tests them
// (cull_clusters.comp): in the frustum and, with occlusion, not hidden by the
// depth pyramid of this frame. A decal is left out whole where the view does
// not draw its instance. The highlight takes the finest levels of the chains
// the pools hold, whole.
#include "cut.slang"
#include "pyramid.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

// pick: CLUSTER_PICK_*; draw_first: the draw of the first entry.
struct Params_Block { uint count; uint hiz_levels; uint occlusion; uint pick; uint draw_first; uint pad0; uint pad1; uint pad2; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
// Of each entry: its instance; the slot of its mesh a decal draws, else the
// Surface program of the materials it draws (INVALID: all); the first of its
// run of the list and the room of the run.
[[vk::binding(SLOT_PASS0, 0)]] StructuredBuffer<uint4> entries : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> hiz : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] RWStructuredBuffer<uint> draws : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS3, 0)]] RWStructuredBuffer<uint> clusters : register(MIRAI_REGISTER(u, SLOT_PASS3), space0);

// The lanes whose cluster shows, a bit each, of the 64 of the group.
groupshared uint shown_lanes[2];

// Whether the view draws a decal of an instance: shown, in its layers, not
// faded out, in its frustum and not all behind its clip plane.
bool decal_drawn(uint index, Instance inst) {
    bool faded = max(view_body_fade(inst.meta.w), material_values_fade(inst.material_values)) >= 1.0
        || instance_batched(index) && batch_faded(batch_row(batch_of(index)), inst.bounds_min.xyz, inst.bounds_max.xyz) >= 1.0;
    float3 clipped = lerp(inst.bounds_min.xyz, inst.bounds_max.xyz, step(float3(0.0), frame.clip_plane.xyz));
    return (inst.meta.w & INSTANCE_FLAG_HIDDEN) == 0u && !faded
        && view_draws_layers(inst.meta.w >> INSTANCE_LAYERS_SHIFT, inst.meta.w)
        && frustum_visible(inst.bounds_min.xyz, inst.bounds_max.xyz)
        && dot(frame.clip_plane.xyz, clipped) + frame.clip_plane.w >= 0.0;
}

// The clusters the pick takes of an instance: those of the levels the cuts
// of its chains take, and of the highlight those of the finest levels of its
// chains the pools hold, from the first of those levels to past the last.
uint2 picked_clusters(Instance inst, Mesh mesh) {
    if (params.pick != CLUSTER_PICK_FINEST) return instance_clusters(inst, mesh);
    uint first = mesh.cluster_count, end = 0u;
    for (uint k = 0u; k < mesh.chain_count; k++) {
        Chain c = mesh_chain(mesh, k);
        uint2 level = mesh_level_clusters(mesh, c.first_level + uint(c.detail));
        first = min(first, level.x);
        end = max(end, level.x + level.y);
    }
    return first < end ? uint2(first, end - first) : uint2(0u, 0u);
}

// Whether an entry takes a cluster by its material: of its slot (a decal),
// else blended (the blends) and of its program. The program the highlight
// draws a material that does not blend with is 0: the coverage of such a
// material is its mask map, which the stage without a program reads.
bool cluster_filtered(Instance inst, Mesh mesh, Cluster c, uint filter) {
    if (params.pick == CLUSTER_PICK_DECAL) return cluster_slot(c) == filter;
    Material m = materials[material_of(inst, cluster_material(mesh, c))].shared;
    if (params.pick == CLUSTER_PICK_BLENDED && !material_blended(m)) return false;
    uint program = params.pick == CLUSTER_PICK_FINEST && !material_blended(m) ? 0u : m.program_id;
    return filter == INVALID || program == filter;
}

// Whether the pick takes a cluster of an instance and it shows.
bool cluster_picked(uint index, Instance inst, float scale, Mesh mesh, uint ordinal, uint filter) {
    Cluster c = mesh_cluster(mesh, ordinal);
    if (params.pick == CLUSTER_PICK_FINEST) return cluster_finest_resident(mesh, c) && cluster_filtered(inst, mesh, c, filter);
    if (!cluster_in_cut(inst, scale, mesh, c) || !cluster_filtered(inst, mesh, c, filter)) return false;
    // A cluster of a pose has a box where pose_bounds wrote one this frame; the instance stands for the others.
    bool posed = inst.pose_slot != INVALID;
    Posed_Bounds pose;
    if (posed && !posed_bounds(pose_at(inst.pose_slot), ordinal, pose)) return true;
    float3 low, high;
    if (posed) instance_world_box(inst, pose.low, pose.high, low, high);
    else cluster_world_box(inst, mesh, c, low, high);
    // What the vertex hook moves of an instance of a batch stays in its box grown by its reach.
    if (!posed && instance_batched(index)) {
        float reach = batch_reach(batch_row(batch_of(index)));
        low -= reach;
        high += reach;
    }
    if (!frustum_visible(low, high)) return false;
    return !(params.occlusion != 0u && pyramid_hides(hiz, params.hiz_levels, low, high, frame.view_proj_unjittered, frame.camera_position.xyz, frame.resolution));
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 lane : SV_GroupThreadID) {
    uint k = group.y * CLUSTER_DRAWS_ROW + group.x;
    if (k >= params.count) return;
    uint4 entry = entries[k];
    Instance inst = scene_instance(entry.x);
    Mesh mesh = meshes[instance_mesh(inst)];
    bool shown = entry.w > 0u;
    if (params.pick == CLUSTER_PICK_DECAL) shown = shown && decal_drawn(entry.x, inst);
    if (params.pick != CLUSTER_PICK_FINEST) {
        shown = shown && !(params.occlusion != 0u && pyramid_hides(hiz, params.hiz_levels, inst.bounds_min.xyz, inst.bounds_max.xyz,
            frame.view_proj_unjittered, frame.camera_position.xyz, frame.resolution));
    }
    uint2 range = shown ? picked_clusters(inst, mesh) : uint2(0u, 0u);
    float scale = instance_scale(inst);
    uint listed = 0u;
    for (uint at = 0u; at < range.y; at += MIRAI_GROUP_X) {
        if (lane.x < 2u) shown_lanes[lane.x] = 0u;
        GroupMemoryBarrierWithGroupSync();
        uint ordinal = range.x + at + lane.x;
        bool picked = at + lane.x < range.y && cluster_picked(entry.x, inst, scale, mesh, ordinal, entry.y);
        if (picked) InterlockedOr(shown_lanes[lane.x >> 5u], 1u << (lane.x & 31u));
        GroupMemoryBarrierWithGroupSync();
        uint low = shown_lanes[0], high = shown_lanes[1];
        uint below = lane.x < 32u ? countbits(low & ((1u << lane.x) - 1u)) : countbits(low) + countbits(high & ((1u << (lane.x - 32u)) - 1u));
        if (picked && listed + below < entry.w) clusters[entry.z + listed + below] = ordinal;
        listed = min(listed + countbits(low) + countbits(high), entry.w);
        GroupMemoryBarrierWithGroupSync();
    }
    if (lane.x != 0u) return;
    uint at = (params.draw_first + k) * 4u;
    draws[at] = listed * CLUSTER_DRAW_VERTICES;
    draws[at + 1u] = 1u;
    draws[at + 2u] = entry.z * CLUSTER_DRAW_VERTICES;
    draws[at + 3u] = entry.x;
}
