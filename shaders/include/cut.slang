// The level of each chain of a mesh every view draws, and what hides a
// cluster from a view: the cull passes, the maps of the shadows and the
// vertices of the draws that do not go through them (glass, overlays) decide
// the same way. render/cluster.odin has the same choice on the CPU.
#ifndef MIRAI_CUT_SLANG
#define MIRAI_CUT_SLANG
#include "scene.slang"

// The longest axis an instance scales the space of its mesh by.
float instance_scale(Instance inst) {
    float3 c0 = float3(inst.world[0].x, inst.world[1].x, inst.world[2].x);
    float3 c1 = float3(inst.world[0].y, inst.world[1].y, inst.world[2].y);
    float3 c2 = float3(inst.world[0].z, inst.world[1].z, inst.world[2].z);
    return max(length(c0), max(length(c1), length(c2)));
}

// How much of an instance the raster fades out of the view, which it leaves
// out by pixels (fade_pixel_left): the body of the player of the view, one
// whose values fade it (its rows that are not blended), or an instance of a
// batch near the cull distance its batch was given.
float instance_fade(uint index, Instance inst) {
    float fade = max(view_body_fade(inst.meta.w), material_values_fade(inst.material_values));
    if (instance_batched(index)) fade = max(fade, batch_faded(batch_row(batch_of(index)), inst.bounds_min.xyz, inst.bounds_max.xyz));
    return fade;
}

// What a level is judged by: its error, or where a mask cuts the cards of
// its chain, what of it shows (asset.Mesh_Level.spread).
float level_error(Mesh mesh, uint level, bool masked) {
    uint word = mesh_level_word(mesh, level);
    float error = asfloat(indices[word + 2u]), spread = asfloat(indices[word + 3u]);
    return masked && spread > 0.0 ? spread : error;
}

// The detail of a chain under a transform, from where the player is
// (Frame_Data.detail_eye) whichever way any view looks: of its levels, the
// coarsest whose error in the space of its mesh is within frame.cut.x of the
// distance to the near side of its box, as a level from the finest and how
// far on to the next, up to the coarsest that is not empty. reach: how far a
// pose moves its vertices past that box. No finer than the finest the pools
// hold (Chain.detail).
float chain_wanted(Mesh mesh, Chain c, float4 world[3], float scale, float reach, bool masked) {
    float k = frame.cut.x;
    uint last = c.level_count - 2u;
    if (k <= 0.0) return 0.0;
    float3 mid = (c.bounds_min + c.bounds_max) * 0.5;
    float near = length(frame.detail_eye.xyz - transform_point(world, mid)) / max(scale, 1e-9) - length(c.bounds_max - mid) - reach;
    float allowed = k * max(near, 1e-9);
    float here = 0.0;
    for (uint j = 1u; j <= last; j++) {
        float next = level_error(mesh, c.first_level + j, masked);
        if (next > allowed) return float(j - 1u) + saturate((allowed - here) / max(next - here, 1e-12));
        here = next;
    }
    return float(last);
}

// The level of a chain an instance draws, of those of its mesh, and how far
// its vertices are on their way to the next (block_place); a pose holds its
// vertices where it has them, of the finest levels alone with
// POSE_FLAG_LEVEL0. wanted: the finest it asks for, from the finest of the chain.
struct Chain_Cut {
    uint level;
    float along;
    uint wanted;
};
Chain_Cut chain_cut(Instance inst, float scale, Mesh mesh, Chain c) {
    Chain_Cut cut;
    float reach = 0.0;
    bool posed = inst.pose_slot != INVALID;
    if (posed) {
        Pose_Slot p = pose_at(inst.pose_slot);
        if ((p.flags & POSE_FLAG_LEVEL0) != 0u) {
            cut.level = c.first_level + uint(c.detail);
            cut.along = 0.0;
            cut.wanted = 0u;
            return cut;
        }
        reach = p.lod_reach;
    }
    bool masked = (c.flags & CHAIN_FLAG_CARDS) != 0u && (inst.meta.w & INSTANCE_FLAG_ALPHA_TESTED) != 0u;
    // An instance its group spreads (scene_instance) is chosen for as it was given.
    float grown = inst.group_spacing > 1.0 ? inst.group_spacing : 1.0;
    float wanted = chain_wanted(mesh, c, inst.world, scale / grown, reach, masked);
    float detail = max(wanted, c.detail);
    cut.wanted = uint(wanted);
    cut.level = c.first_level + uint(detail);
    cut.along = posed ? 0.0 : frac(detail);
    return cut;
}
// Of the chain of a cluster.
Chain_Cut cluster_chain_cut(Instance inst, float scale, Mesh mesh, Cluster c) {
    return chain_cut(inst, scale, mesh, mesh_chain(mesh, cluster_chain(c)));
}
// Whether the cut of its chain under an instance takes a cluster.
bool cluster_in_cut(Instance inst, float scale, Mesh mesh, Cluster c) {
    return cluster_chain_cut(inst, scale, mesh, c).level == c.level;
}

// Whether a cluster is of the finest level of its chain the pools hold.
bool cluster_finest_resident(Mesh mesh, Cluster c) {
    Chain ch = mesh_chain(mesh, cluster_chain(c));
    return c.level == ch.first_level + uint(ch.detail);
}

// The instance passes of a cull (cull.comp, shadow_maps.comp) hand the
// clusters of the level each chain of an instance takes to their cluster
// passes in chunks of up to CULL_CHUNK, a group each, in rows of
// CULL_DISPATCH_X groups: the instance in x, the first cluster << 6 and the
// count - 1 in y.
#define CULL_CHUNK 64u
uint chunks_of(uint clusters) { return (clusters + CULL_CHUNK - 1u) / CULL_CHUNK; }
uint2 chunk_make(uint instance, uint first, uint count) { return uint2(instance, (first << 6u) | (count - 1u)); }

// The clusters a draw of an instance that does not go through the cluster
// passes walks (glass, overlays), whose vertices leave out those the cut
// does not take (cluster_in_cut): the first and how many, from the first of
// the levels the chains take to past the last.
uint2 instance_clusters(Instance inst, Mesh mesh) {
    float scale = instance_scale(inst);
    uint first = mesh.cluster_count, end = 0u;
    for (uint k = 0u; k < mesh.chain_count; k++) {
        uint2 level = mesh_level_clusters(mesh, chain_cut(inst, scale, mesh, mesh_chain(mesh, k)).level);
        first = min(first, level.x);
        end = max(end, level.x + level.y);
    }
    return first < end ? uint2(first, end - first) : uint2(0u, 0u);
}

// A box of the space of a mesh in the world under an instance.
void instance_world_box(Instance inst, float3 a, float3 b, out float3 low, out float3 high) {
    float3 center = transform_point(inst.world, (a + b) * 0.5);
    float3 half_size = (b - a) * 0.5;
    float3 extent = float3(dot(abs(inst.world[0].xyz), half_size), dot(abs(inst.world[1].xyz), half_size), dot(abs(inst.world[2].xyz), half_size));
    low = center - extent;
    high = center + extent;
}

// The box in the world of a cluster under an instance.
void cluster_world_box(Instance inst, Mesh mesh, Cluster c, out float3 low, out float3 high) {
    float3 a, b;
    cluster_box(mesh, c, a, b);
    instance_world_box(inst, a, b, low, high);
}

// As cluster_backfacing (below), for a cone of the normals in the space of the mesh
// (axis) whose normals spread from it by the sine `cutoff`.
bool cone_backfacing(Instance inst, float scale, float3 cone_axis, float cutoff, float3 low, float3 high) {
    float3 c0 = float3(inst.world[0].x, inst.world[1].x, inst.world[2].x);
    float3 c1 = float3(inst.world[0].y, inst.world[1].y, inst.world[2].y);
    float3 c2 = float3(inst.world[0].z, inst.world[1].z, inst.world[2].z);
    if (min(length(c0), min(length(c1), length(c2))) < scale * 0.99) return false;
    float3 axis = normalize(transform_normal(inst.world_inv, cone_axis));
    float3 center = (low + high) * 0.5;
    float radius = length(high - low) * 0.5;
    if (frame.eye.w < 0.5) return dot(-frame.eye.xyz, axis) >= cutoff + 1e-3;
    float3 to = center - frame.eye.xyz;
    return dot(to, axis) >= cutoff * length(to) + radius;
}

// Whether the eye sees a cluster only from behind its normals: every
// direction from the eye to its box is within the cutoff of the cone around
// its axis. Its caller asks only of a cluster whose material is not seen from
// behind (Material.two_sided). An instance that stretches its mesh unevenly
// turns normals the cone does not hold: it is never left out.
bool cluster_backfacing(Instance inst, float scale, Cluster c, float3 low, float3 high) {
    if ((c.counts & CLUSTER_CONE) == 0u) return false;
    float2 packed = float2(float(int(c.cone_chain << 24u) >> 24), float(int(c.cone_chain << 16u) >> 24)) / 127.0;
    return cone_backfacing(inst, scale, oct_decode(max(packed, float2(-1.0))), float(int(c.counts) >> 24) / 127.0, low, high);
}
#endif
