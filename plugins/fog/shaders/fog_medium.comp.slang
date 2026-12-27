//! mirai needs nested_views
//! variant fields FOG_FIELDS=1
#include "native.slang"
// The medium of each cell of the grid of the view this frame (fog.fog_record),
// the first of the passes of the cells: what the volumes hold at a point of
// the cell, the same place in every frame, with the wisps of the variable
// ones as they are now; none in a cell behind everything its column and those
// around it see. And the word of each block in the blocks texture
// (fog_cells.slang FOG_BLOCK_*): whether a cell of it holds a medium or
// glows, which lights may reach it and whether what
// lights it changed since the frame before, for the passes after it to light
// only what needs it, each block as the class it is. It empties the places of
// the lists of fog_blocks.comp.
#include "media.slang"
#define FOG_VOLUMES_SLOT SLOT_PASS2
#define FOG_NOISE_SLOT SLOT_PASS7
#define FOG_DEPTH
#define FOG_REACH
#define FOG_FIELD_SLOT SLOT_PASS8

[[vk::binding(SLOT_PASS3, 0)]] Texture2D<float4> column_reach : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);
[[vk::binding(SLOT_PASS6, 0)]] Texture2D<float4> linear_depth : register(MIRAI_REGISTER(t, SLOT_PASS6), space0);
#include "fog_cells.slang"
#define MIRAI_GROUP_X 4
#define MIRAI_GROUP_Y 4
#define MIRAI_GROUP_Z 4

// rgb what the medium of the cell scatters in a metre, a what it stops.
// With fields, x holds their combined fog_amount, y the extinction of the
// fields alone, and z is for their integral (fog_integrate).
[[vk::binding(SLOT_PASS0, 0)]] [[vk::image_format("rgba16f")]] RWTexture3D<float4> medium_now : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS4, 0)]] [[vk::image_format("r32ui")]] RWTexture3D<uint> blocks : register(MIRAI_REGISTER(u, SLOT_PASS4), space0);

groupshared uint fog_block_bits;

// The lists of a cell can stand a group for lights before reaching its leaves
// (grid_lights_lighting), so bound the root by its own reach.
bool fog_root_reaches(uint root, float3 center, float radius) {
    Light_Node node = light_nodes[root];
    float3 delta = node.center_radius.xyz - center;
    float reach = node.power_reach.w + radius;
    return node.scattering > 0.0 && dot(delta, delta) < reach * reach;
}

// Whether the cut of the lights with shadows (light_cut) may give a point of
// the sphere any light: one of them reaches it by its range and its cone, or
// so many may be in range of a point that groups stand for them, which light
// past the cones of their lights. It counts them as light_cut does.
bool fog_cut_reaches(float3 center, float radius) {
    uint depth = 0u;
    uint at = 0u;
    uint known = 0u;
    [loop]
    while (true) {
        Light_Node node = light_nodes[at];
        float distance = length(node.center_radius.xyz - center);
        if (distance < node.power_reach.w + radius && node.scattering > 0.0) {
            if ((node.flags & LIGHT_NODE_LEAF) != 0u) {
                // From a leaf that walk holds no group to open.
                if (lights_reach_sphere_under(at, center, radius, LIGHT_SHARE_SCATTERED)) return true;
            } else {
                if (distance - radius + node.center_radius.w <= 0.9 * node.range_low) known += node.flags >> LIGHT_NODE_COUNT_SHIFT;
                if (known > MEDIA_LIGHT_BUDGET || depth >= LIGHT_TREE_DEPTH || !light_node_opens(node, at)) return true;
                light_pending[depth] = node.child;
                depth++;
                at++;
                continue;
            }
        }
        if (depth == 0u) return false;
        depth--;
        at = light_pending[depth];
    }
    return false;
}

bool fog_change_reaches(uint i, float3 center, float radius) {
    float4 sphere = frame.scatter_changes[i];
    float3 delta = sphere.xyz - center;
    float reach = sphere.w + radius;
    return dot(delta, delta) <= reach * reach;
}

// What of the lights a block may take, and whether what it takes of them
// changed since the frame before: a light that moved near it, one an
// extension writes that reaches it now or reached it then, the sun that
// moved, or what casts its shadows that changed on the way of its light.
uint fog_block_lights(float3 center, float3 extent) {
    uint flags = 0u;
    float radius = length(extent);
    if (frame.moved.w > LIGHT_MOVES_MAX) flags |= FOG_BLOCK_CHANGED;
    else {
        for (uint i = 0u; i < frame.moved.w; ++i)
            if (fog_change_reaches(i, center, radius)) flags |= FOG_BLOCK_CHANGED;
    }
    if (frame.light_nodes != 0u) {
        if (fog_cut_reaches(center, radius)) flags |= FOG_BLOCK_LOCAL | FOG_BLOCK_SHADOWED;
        if (frame.shadowless_lights != 0u && fog_root_reaches(frame.shadowless_lights, center, radius)) flags |= FOG_BLOCK_LOCAL;
    }
    if (frame.dynamic_lights.x != 0u) {
        if (dynamic_lights_reach(center - extent, center + extent)) flags |= FOG_BLOCK_LOCAL | FOG_BLOCK_CHANGED;
        else if (dynamic_lights_reach(center - extent, center + extent, true)) flags |= FOG_BLOCK_CHANGED;
    }
    if (fog_sun_lights() && ((frame.moved.z & MOVED_SUN) != 0u ||
        occluder_changed(center, frame.sun_direction.xyz, FLT_MAX, INVALID, FLT_MAX, extent)))
        flags |= FOG_BLOCK_CHANGED;
    return flags;
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID, uint3 group : SV_GroupID, uint index : SV_GroupIndex) {
    if (index == 0u) fog_block_bits = 0u;
    GroupMemoryBarrierWithGroupSync();
    float3 block_center, block_extent;
    fog_group_bounds(id, block_center, block_extent);
    uint2 volumes = fog_group_volumes(block_center, block_extent);
    uint bits = 0u;
    if (all(id.xy < fog.grid.xy) && id.z < fog.grid.z) {
        float4 medium = float4(0.0);
        if (!fog_hidden(id)) {
            float2 uv;
            float depth;
            float3 center = fog_cell_center(id, uv, depth);
            float width, radius, footprint;
            fog_cell_size(id, uv, depth, center, width, radius, footprint);
            float near = fog_slice_depth(float(id.z)), far = fog_slice_depth(float(id.z + 1u));
            float4 mean;
            float3 shafts, local_shafts, glow;
            float4 field_loss;
            float g;
            float2 dims;
            medium = fog_medium(center, footprint, position_from_depth(uv, near),
                                view_ray(uv) * (far - near), volumes, true, mean, shafts, local_shafts, glow, g, field_loss, dims);
#ifdef FOG_FIELDS
            medium.rgb = float3(fog_amount(medium), field_loss.a, 0.0);
#endif
            if (fog_amount(float4(mean.rgb + shafts, mean.a)) > 0.0 || any(glow > 0.0)) bits |= FOG_BLOCK_MEDIUM;
            if (any(glow > 0.0)) bits |= FOG_BLOCK_GLOWS;
        }
        medium_now[id] = float4(finite_or_zero(medium.rgb), isfinite(medium.a) ? max(medium.a, 0.0) : 0.0);
    }
    if (bits != 0u) InterlockedOr(fog_block_bits, bits);
    GroupMemoryBarrierWithGroupSync();
    if (index == 0u) {
        uint word = fog_block_bits;
#ifdef FOG_FIELDS
        if (fog_set_any(volumes & fog.fields)) word |= FOG_BLOCK_CHANGED | FOG_BLOCK_FIELD;
#endif
        if ((word & FOG_BLOCK_MEDIUM) != 0u) word |= fog_block_lights(block_center, block_extent);
        blocks[group] = word;
        blocks[fog_mask_at(0u, group)] = volumes.x;
        blocks[fog_mask_at(1u, group)] = volumes.y;
        uint at = fog_block_index(group);
        blocks[fog_list_at(FOG_LIST_LIT, at)] = FOG_LIST_NONE;
        blocks[fog_list_at(FOG_LIST_CUT, at)] = FOG_LIST_NONE;
    }
}
