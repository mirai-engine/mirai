// What the two cull passes share (cull.comp by instance, cull_clusters.comp by
// cluster): their parameters, the state of the view they count in
// (render.Gpu_Cull_State), the tests of clusters one hands the other
// (cut_tests_write), and the tests of a box against the frustum and the depth
// pyramid.
#ifndef MIRAI_CULL_COMMON_SLANG
#define MIRAI_CULL_COMMON_SLANG
#include "pyramid.slang"

struct Params_Block {
    uint phase;
    uint occlusion;          // 1: depth pyramid test enabled for this phase
    uint hiz_levels;
    uint programs;           // the Surface programs whose resolve draws a cluster turns on: the largest program id, plus one (0: none)
    uint4 glass_groups;      // dispatch size of the glass shading passes
    uint test_capacity;      // of the tests of clusters the instance pass hands over
    uint visible_capacity;   // of the visible list, both phases together
    uint candidate_capacity; // of the clusters phase 0 found hidden
    uint probe;              // the instance whose cull the stats keep (Stats_Block.probe), plus one; 0: none
};
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);

// The words of render.Gpu_Cull_State: CULL_* of the shared constants.
#include "cull_bins.slang"
[[vk::binding(SLOT_PASS0, 0)]] RWStructuredBuffer<uint> cull_state : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);
#include "cull_stats.slang"
[[vk::binding(SLOT_PASS1, 0)]] RWStructuredBuffer<Stats_Block> stats : register(MIRAI_REGISTER(u, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float4> hiz : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
// The tests of clusters of the instances (cut_tests_write): x the instance, y the cluster among those of its mesh.
[[vk::binding(SLOT_PASS5, 0)]] RWStructuredBuffer<uint2> tests : register(MIRAI_REGISTER(u, SLOT_PASS5), space0);

// Where a box of the world of an instance was in the frame before: under its
// transform then. Phase 0 tests that box against the pyramid of the frame
// before, which drew the instance there: what moves is not hidden by where
// it was.
void box_before(Instance inst, float3 low, float3 high, out float3 before_low, out float3 before_high) {
    before_low = low;
    before_high = high;
    // One that did not move was where it is.
    if (all(inst.prev_world[0] == inst.world[0]) && all(inst.prev_world[1] == inst.world[1]) && all(inst.prev_world[2] == inst.world[2])) return;
    // The transform from where it is to where it was: prev_world * world_inv.
    float4 back[3];
    [ForceUnroll] for (int row = 0; row < 3; row++) {
        float4 p = inst.prev_world[row];
        back[row] = p.x * inst.world_inv[0] + p.y * inst.world_inv[1] + p.z * inst.world_inv[2] + float4(0.0, 0.0, 0.0, p.w);
    }
    box_transformed(back, low, high, before_low, before_high);
}

#ifdef MIRAI_HOOK_VERTEX
#include <extension_vertex.slang>
#endif

// How far what moves an instance of a batch takes a point of it no higher
// than `top` in the world from where it rests: the vertex hook as it moves
// the instance now (mirai_batch_reach), never past the reach its batch was
// given, and the function vertex of its programs; batch_reach holds both at
// their most.
float batch_moved_reach(Instance row, Instance inst, float top) {
    float reach = batch_reach(row);
#ifdef MIRAI_HOOK_VERTEX
    float3 pivot = float3(inst.world[0].w, inst.world[1].w, inst.world[2].w);
    float4 moved = mirai_batch_instance(pivot, batch_vertex(row), frame.time.x);
    float hooked = any(moved != 0.0) ? mirai_batch_reach(moved, top - pivot.y) : 0.0;
    reach = min(reach, hooked + batch_programmed_reach(row));
#endif
    return reach;
}

// True when the box is entirely behind the farthest depth the pyramid of the
// pass holds over its footprint (pyramid.slang).
bool occluded(float3 bmin, float3 bmax, float4x4 view_proj, float3 eye) {
    return pyramid_hides(hiz, params.hiz_levels, bmin, bmax, view_proj, eye);
}
#endif
