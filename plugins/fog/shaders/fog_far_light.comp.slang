//! mirai needs nested_views
#include "native.slang"
//! variant hw MIRAI_HW_RT=1
// What of the sun reaches the media of each slice past the grid through the
// scene (fog.fog_record), in fog.far cells more along each column of the
// light of the grid, times a (1 where a medium crosses the cell, 0 where
// none does nor the eye sees it): fog_integrate lights the slices past the
// grid with it, so the rock that hides the sun from the grid hides it past it
// too. In each frame two places along the part of the ray of the cell in the
// slice that the volumes with a medium hold, the four over two frames, by the
// maps of the view and a ray where none holds the place, kept over frames by
// FOG_HISTORY_WEIGHT where the cell was; on a miss the four. Where what casts
// shadows changed on their way, it keeps nothing.
#define SUN_SHADOW_SLOT SLOT_PASS5
#include "media.slang"
#include <extension_hooks.slang>
#define FOG_VOLUMES_SLOT SLOT_PASS2
#define FOG_HISTORY
#define FOG_REACH
[[vk::binding(SLOT_PASS1, 0)]] Texture3D<float4> light_before : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS4, 0)]] Texture2D<float4> column_reach : register(MIRAI_REGISTER(t, SLOT_PASS4), space0);
[[vk::binding(SLOT_PASS9, 0)]] Texture2D<float> depth_before : register(MIRAI_REGISTER(t, SLOT_PASS9), space0);
#include "fog_cells.slang"
#define MIRAI_GROUP_X 4
#define MIRAI_GROUP_Y 4
#define MIRAI_GROUP_Z 4

[[vk::binding(SLOT_PASS0, 0)]] [[vk::image_format("rgba16f")]] RWTexture3D<float4> light_now : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS3, 0)]] Texture3D<uint> blocks : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);

// The k-th place of a cell past the grid the sun is taken at: on the part of
// its ray in the slice that the volumes with a medium hold; false where they
// hold none of it.
bool fog_far_point(uint3 id, uint k, out float3 at) {
    at = float3(0.0);
    float near = fog_cell_depth(float(id.z));
    bool last = id.z + 1u >= fog.grid.z + fog.far;
    float2 uv = (float2(id.xy) + sequence_point(uint2(id.x + id.z * 2039u, id.y), 11u, k)) / float2(fog.grid.xy);
    float far = last ? near + FOG_ENDLESS / length(view_ray(uv)) : fog_cell_depth(float(id.z + 1u));
    float3 a = position_from_depth(uv, near), b = position_from_depth(uv, far);
    float low = 1.0, high = 0.0;
    for (uint i = 0u; i < fog.grid.w; i++) {
        Fog_Volume v = fog_volumes[i];
        if (fog_carve(v, FOG_CARVE_DRY) || !(v.medium.a > 0.0)) continue;
        float start, end;
        fog_volume_segment(v, a, b, start, end);
        fog_start_segment(v, a, b, start);
        if (!(end > start)) continue;
        low = min(low, start);
        high = max(high, end);
    }
    if (!(high > low)) return false;
    float along = sequence_point(uint2(id.y + id.z * 3121u, id.x), 13u, k).x;
    at = lerp(a, b, lerp(low, high, along));
    return true;
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 cell : SV_DispatchThreadID, uint3 group : SV_GroupID) {
    uint3 id = uint3(cell.xy, fog.grid.z + cell.z);
    if (any(id.xy >= fog.grid.xy) || id.z >= fog.grid.z + fog.far) return;
    uint word = blocks.Load(int4(int3(group.xy, fog_blocks_along(fog.grid.z) + group.z), 0));
    if ((word & FOG_BLOCK_SEEN) == 0u || fog_hidden(id)) {
        light_now[id] = float4(0.0);
        return;
    }
    float4 before;
    bool held = fog_before(id, before) && before.a >= 0.99;
    media_across = fog_cell_depth(float(id.z)) * length(view_ray(float2(1.0) / float2(fog.grid.xy)) - view_ray(float2(0.0)));
    uint count = held ? 2u : FOG_SUN_POINTS;
    uint first = held ? (frame.frame_index & 1u) * 2u : 0u;
    bool changed = false;
    float3 through = float3(0.0);
    float taken = 0.0;
    [loop]
    for (uint k = 0u; k < count; k++) {
        float3 at;
        if (!fog_far_point(id, first + k, at)) continue;
        through += media_sun_through(at, changed);
        taken += 1.0;
    }
    float4 sun = taken > 0.0 ? float4(through / taken, 1.0) : float4(0.0);
    if (held && !changed && taken > 0.0) sun = lerp(sun, before, FOG_HISTORY_WEIGHT);
    light_now[id] = float4(finite_or_zero(sun.rgb), saturate(sun.a));
}
