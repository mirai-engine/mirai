// What the cull of the maps of the shadows (shadow_maps.comp by batch and by
// instance, shadow_clusters.comp by cluster) and the raster of their clusters
// into the atlas (raster_lists.slang, vis_raster.vert) share: their
// parameters, the maps a frame draws and where a map lies in the atlas. A
// map is a view of its own: a caster is tested against its volume, its
// texel and, of a level of the sun, what of its shadow the camera can see,
// never against what hides it from the camera.
#ifndef MIRAI_SHADOW_CULL_SLANG
#define MIRAI_SHADOW_CULL_SLANG
#include "cut.slang"
#include "shadow_maps.slang"
// Shared with render.Shadow_Params. A draw index is the sun level.
struct Params_Block {
    uint draw_count; uint phase; uint plane_count; uint reserved;
    uint scene_groups; uint group_capacity; uint chunk_capacity; uint entry_capacity;
    uint round; uint last; uint vertex_capacity; uint triangle_capacity;
    float margin; uint slot; uint pad1; uint pad2;
    float4 planes[12];
};
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
// A caster narrower than this many texels of a map, where it comes nearest
// its light, is not drawn into it: the filter of the map leaves nothing of
// what it would hide. One of the finest levels, and from 1.5 to 2 in the
// coarse ones, by the pixels an instance of the view shows from (frame.cut.y).
float shadow_caster_texels(Shadow_Map m) {
    float finest = shadow_map_texel(sun_level(0u));
    float coarse = frame.cut.y > 0.0 ? clamp(frame.cut.y, 1.5, 2.0) : 1.0;
    return lerp(1.0, coarse, smoothstep(2.0 * finest, 8.0 * finest, shadow_map_texel(m)));
}

// The level and the distance fade of the caster travel together from the
// instance cull through the cluster list to the tested raster.
uint shadow_draw(uint level, float fade) { return level | (uint(fade * 65535.0 + 0.5) << 16u); }
uint shadow_level(uint draw) { return draw & 65535u; }
uint shadow_fade(uint draw) { return draw >> 16u; }

// The width and height of the atlas a map lies in, texels.
float2 shadow_atlas_size(Shadow_Map m) { return float2(m.rect.w & 0xFFFFu, m.rect.w >> 16u); }

// Move a projected point to the square of the map in the atlas.
// inside: how far it lies within
// each side of that square, which the clip distances of a draw keep its
// triangles to.
float4 shadow_atlas_clip(Shadow_Map m, float4 clip, out float4 inside) {
    inside = float4(clip.x + clip.w, clip.w - clip.x, clip.y + clip.w, clip.w - clip.y);
    // From -1 to 1 over the map to its square of the atlas, row 0 on top.
    float2 atlas = shadow_atlas_size(m);
    float2 side = float(m.rect.z) / atlas;
    float2 corner = float2(m.rect.xy) / atlas;
    return float4((2.0 * corner.x + side.x) * clip.w - clip.w + side.x * clip.x,
        clip.w - (2.0 * corner.y + side.y) * clip.w + side.y * clip.y, clip.z, clip.w);
}

// The square of a map as pixels of the atlas from its lower left corner: the
// first column and row, then one past the last (raster_triangle_shows).
float4 shadow_atlas_window(Shadow_Map m) {
    float bottom = shadow_atlas_size(m).y - float(m.rect.y + m.rect.z);
    return float4(float(m.rect.x), bottom, float(m.rect.x + m.rect.z), bottom + float(m.rect.z));
}

// The first two sun levels take the view's error in texels. At eight times
// the finest width a filtered shadow allows twice that error. Both the
// instance range and the cluster cut use this same footprint.
Detail shadow_map_detail(Shadow_Map m) {
    Detail d;
    float across = (m.span.z - m.span.x) / float(max(m.rect.z, 1u));
    float finest = shadow_map_texel(sun_level(0u));
    across *= 1.0 + smoothstep(2.0 * finest, 8.0 * finest, across);
    d.eye = float4(m.origin, 0.0);
    d.footprint = float4(across, 0.0, 0.0, 0.0);
    d.axis = m.forward;
    return d;
}

// Test against the view extruded toward the sun (render.shadow_caster_planes),
// including the edges where a ray enters one face only after leaving another.
bool shadow_unseen_by_view(float3 center, float3 half_size, float reach) {
    for (uint i = 0u; i < params.plane_count; i++) {
        float4 plane = params.planes[i];
        float extent = dot(abs(plane.xyz), half_size);
        if (dot(plane.xyz, center) + plane.w + extent < -reach) return true;
    }
    return false;
}

#ifdef SHADOW_RECEIVERS_SLOT
// The squares of each level of the sun the receivers of the view read
// (shadow_receivers.comp), and the farthest its rays reach around the eye.
[[vk::binding(SHADOW_RECEIVERS_SLOT, 0)]] StructuredBuffer<uint> shadow_receivers : register(MIRAI_REGISTER(t, SHADOW_RECEIVERS_SLOT), space0);
#endif

// Whether a receiver of the view reads a square of level `level` that a
// footprint on its axes, from its low to its high corner, covers: what a
// caster hides lies in its footprint, along the light.
bool shadow_received(uint level, Shadow_Map m, float2 low, float2 high) {
#ifdef SHADOW_RECEIVERS_SLOT
    int2 first, last;
    if (!shadow_receiver_tiles(m, low, high, first, last)) return false;
    for (int y = first.y; y <= last.y; y++) {
        if ((shadow_receivers[shadow_receiver_word(level, y)] & shadow_receiver_row(first, last, y)) != 0u) return true;
    }
    return false;
#else
    return true;
#endif
}

// The whole footprint on the map axes lies inside the finer levels.
bool shadow_inside_inner(Shadow_Map m, float2 center, float2 extent) {
    float2 eye = shadow_map_local(m, frame.camera_position.xyz).xy;
    return all(abs(center - eye) + extent < sun_level_inner(m));
}

// A level draws only the ring its receivers sample, and of it the squares
// they read. Project the box once for the square, the footprint and the
// inner hole. A long box parallel to the sun can be smaller than a texel. A
// caster beyond the near plane still shadows the map at its nearest depth.
bool shadow_map_draws(uint level, Shadow_Map m, float3 low, float3 high, bool tightened = false) {
    float3 center = 0.5 * (low + high), half_size = 0.5 * (high - low);
    float3 c = shadow_map_local(m, center);
    float2 e = float2(dot(half_size, abs(m.right)), dot(half_size, abs(m.up)));
    if (any(c.xy + e < m.span.xy) || any(c.xy - e > m.span.zw)) return false;
    if (c.z - dot(half_size, abs(m.forward)) > m.far) return false;
    float texel = shadow_map_texel(m);
    // Motion over half a texel already passed the size test. Tighten only
    // the overlap tests, never drop a small caster as its wind fades.
    if (!tightened && 2.0 * max(e.x, e.y) < shadow_caster_texels(m) * texel) return false;
    if (shadow_inside_inner(m, c.xy, e)) return false;
    if (!shadow_received(level, m, c.xy - e, c.xy + e)) return false;
    return !shadow_unseen_by_view(center, half_size, shadow_filter_reach(m));
}

// Whether a map leaves out every instance within a box of a batch whose cull
// distance is `cull` (0: never), as the view does (render.shadow_culled).
bool shadow_culled(float3 low, float3 high, float cull) {
    float3 eye = frame.camera_position.xyz;
    return cull > 0.0 && length(eye - clamp(eye, low, high)) > cull;
}

// Whether a map draws what moves a batch as it moves it: a level of the sun,
// drawn again every frame, where it moves `metres` at most, enough for its
// texels to show (the vertex hook as it sways now, batch_swayed, or the
// function vertex of its programs, batch_programmed_reach). Coarser levels draw it at rest.
bool shadow_map_moves(Shadow_Map m, float metres) {
    return metres > 0.5 * shadow_map_texel(m);
}

// Stop motion at a level boundary, where the filtered levels already blend.
// A timed pose may still move when the wind stops.
bool shadow_map_sways(Shadow_Map m, float radius) {
    return 0.5 * (m.span.z - m.span.x) <= radius;
}

// How far the box of an instance of a batch grows in a map: by what moves it
// there (shadow_map_moves), the vertex hook and the function vertex of its
// programs each.
float shadow_map_grown(Shadow_Map m, Instance row) {
    float swayed = batch_swayed(row), reach = batch_programmed_reach(row);
    return (shadow_map_sways(m, frame.cut.z) && shadow_map_moves(m, swayed) ? swayed : 0.0) + (shadow_map_moves(m, reach) ? reach : 0.0);
}

#endif
