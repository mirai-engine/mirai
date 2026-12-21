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

// The error of a level of a mesh (asset.Mesh_Level.error).
float level_error(Mesh mesh, uint level) { return asfloat(indices[mesh_level_word(mesh, level) + 2u]); }

// The detail of a chain under an instance, from where the player is
// (Frame_Data.detail_eye) whichever way any view looks: of its levels, the
// coarsest whose error in the space of its mesh is within frame.cut.x of the
// distance to its box there, as a level from the finest and how far on to
// the next, up to the coarsest that is not empty. grown: how much its group
// widened the instance (scene_instance), chosen for as it was given; reach:
// how far a pose moves its vertices past that box. No finer than the finest
// the pools hold (Chain.detail).
float chain_wanted(Mesh mesh, Chain c, Instance inst, float scale, float grown, float reach) {
    float k = frame.cut.x;
    uint last = c.level_count - 2u;
    if (k <= 0.0) return 0.0;
    float3 eye = transform_point(inst.world_inv, frame.detail_eye.xyz) * grown;
    float3 away = eye - clamp(eye, c.bounds_min, c.bounds_max);
    float near = length(transform_vector(inst.world, away)) / max(scale, 1e-9) - reach;
    // Past one optical depth of the media the eye looks through
    // (Frame_Data.detail_footprint.zw), by at most twice as much.
    float optical = min(max(near, 0.0) * scale, frame.detail_footprint.w) * frame.detail_footprint.z;
    float allowed = k * max(near, 1e-9) * (1.0 + saturate((optical - 1.0) * 0.5));
    float here = 0.0;
    for (uint j = 1u; j <= last; j++) {
        float next = level_error(mesh, c.first_level + j);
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
    // An instance its group spreads (scene_instance) is chosen for as it was given.
    float grown = inst.group_spacing > 1.0 ? inst.group_spacing : 1.0;
    float wanted = chain_wanted(mesh, c, inst, scale, grown, reach);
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
// passes (cull_clusters.comp, shadow_clusters.comp), a test each and a thread
// a test, in rows of CULL_DISPATCH_X groups of CULL_TEST_GROUP: the instance
// in x; in y the cluster among those of its mesh and, from
// CULL_TEST_ORDINAL_BITS on, what the pass tells its tests apart by (the map
// of the shadows). However few clusters the cut of an instance takes far
// away, the threads of a group are as many tests. The lane of an instance
// writes all of its own: stores keep it waiting for none of them.
#define CULL_TEST_GROUP 64u
#define CULL_TEST_ORDINAL_BITS 26u

// The clusters the cuts of the chains of an instance take.
uint cut_cluster_count(Instance inst, float scale, Mesh mesh) {
    uint count = 0u;
    for (uint k = 0u; k < mesh.chain_count; k++) count += mesh_level_clusters(mesh, chain_cut(inst, scale, mesh, mesh_chain(mesh, k)).level).y;
    return count;
}

// Writes the first `kept` tests of the cuts of an instance (cut_cluster_count)
// from `base` on: the instance at `index`, told apart by `tag`.
void cut_tests_write(RWStructuredBuffer<uint2> tests, uint index, uint tag, Instance inst, float scale, Mesh mesh, uint base, uint kept) {
    uint tagged = tag << CULL_TEST_ORDINAL_BITS, at = 0u;
    for (uint k = 0u; k < mesh.chain_count && at < kept; k++) {
        uint2 run = mesh_level_clusters(mesh, chain_cut(inst, scale, mesh, mesh_chain(mesh, k)).level);
        for (uint j = 0u; j < run.y && at < kept; j++, at++) tests[base + at] = uint2(index, (run.x + j) | tagged);
    }
}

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
