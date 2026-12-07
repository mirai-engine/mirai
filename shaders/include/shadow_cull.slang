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
// rows: of the words of the lights in the buffer of the maps; draws,
// draw_count: the word of that buffer the maps the frame draws start at, a
// word each, and how many; phase: CULL_PHASE_BATCHES for the pass by batch of
// shadow_maps.comp; scene_groups: the groups of the instances of the scene a
// map takes in its pass by instance; group_capacity, chunk_capacity,
// entry_capacity: of the lists of the groups of the batches, of the chunks
// and of the clusters (render.Cull_List); round, last, vertex_capacity,
// triangle_capacity, margin: those of the round of the lists of the raster
// that draws them (raster_vertices.comp); cull: the eye the tiles of the
// lights leave out the instances of a batch past its cull distance from,
// and how much farther than it (render.shadow_cull_eye): a level of the sun
// leaves them out from the eye of the frame. slot: of the stage of a program
// with a function vertex, the slot of that program (raster_vertices.comp).
struct Params_Block {
    uint rows; uint draws; uint draw_count; uint phase;
    uint scene_groups; uint group_capacity; uint chunk_capacity; uint entry_capacity;
    uint round; uint last; uint vertex_capacity; uint triangle_capacity;
    float margin; uint slot; uint pad1; uint pad2;
    float4 cull;
};
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
// An entry of the list of the clusters the maps draw is a Visible_Cluster
// (visibility.slang) whose program word is its map, with SHADOW_ENTRY_REST
// where it is drawn at rest: an instance of a batch in the tile of a light,
// without its pose or the vertex hook.
#define SHADOW_ENTRY_REST 0x80000000u
#define SHADOW_ENTRY_MAP 0xFFFFu
// A caster narrower than this many texels of a map, where it comes nearest
// its light, is not drawn into it: the filter of the map leaves nothing of
// what it would hide.
#define SHADOW_CASTER_TEXELS 1.0

uint shadow_word(StructuredBuffer<uint4> data, uint word) { return data[word >> 2u][word & 3u]; }

// Where a point of the world lies in the atlas, clip space: where the map
// puts it, moved to the square of the map. inside: how far it lies within
// each side of that square, which the clip distances of a draw keep its
// triangles to.
float4 shadow_atlas_clip(Shadow_Map m, float3 world, out float4 inside) {
    float4 clip = shadow_map_clip(m, shadow_map_local(m, world));
    inside = float4(clip.x + clip.w, clip.w - clip.x, clip.y + clip.w, clip.w - clip.y);
    // From -1 to 1 over the map to its square of the atlas, row 0 on top.
    float2 atlas = float2(SHADOW_ATLAS, SHADOW_ATLAS_HEIGHT);
    float2 side = float(m.rect.z) / atlas;
    float2 corner = float2(m.rect.xy) / atlas;
    return float4((2.0 * corner.x + side.x) * clip.w - clip.w + side.x * clip.x,
        clip.w - (2.0 * corner.y + side.y) * clip.w + side.y * clip.y, clip.z, clip.w);
}

// The square of a map as pixels of the atlas from its lower left corner: the
// first column and row, then one past the last (raster_triangle_shows).
float4 shadow_atlas_window(Shadow_Map m) {
    float bottom = float(SHADOW_ATLAS_HEIGHT) - float(m.rect.y + m.rect.z);
    return float4(float(m.rect.x), bottom, float(m.rect.x + m.rect.z), bottom + float(m.rect.z));
}

// Where a map chooses the detail of what it draws from: its light, a pixel
// being a texel of the map where the cluster lies, so that what it holds
// does not depend on the eye.
Detail shadow_map_detail(Shadow_Map m) {
    Detail d;
    float across = (m.span.z - m.span.x) / float(max(m.rect.z, 1u));
    bool orthographic = shadow_map_orthographic(m);
    d.eye = float4(m.origin, orthographic ? 0.0 : m.near);
    d.footprint = orthographic ? float2(across, 0.0) : float2(0.0, across);
    d.axis = m.forward;
    return d;
}

// Whether a box is too small for the texels of a map where it comes nearest
// its light (SHADOW_CASTER_TEXELS).
bool shadow_map_unseen(Shadow_Map m, float3 low, float3 high) {
    float2 span = detail_span(shadow_map_detail(m), low, high);
    return length(high - low) < SHADOW_CASTER_TEXELS * shadow_map_texel(m, max(span.x, m.near));
}

// Whether the shadow the sun gives a box falls where the camera cannot see
// it: the box lies all outside a side of the frustum of the view, and the
// way its shadow goes, away from the sun, does not bring it back in. reach:
// how far past the box the filter of the level reads it, metres. What the
// camera cannot see itself, behind the eye or behind a hill, still casts
// into what it can.
bool shadow_unseen_by_view(float3 low, float3 high, float reach) {
    low -= reach;
    high += reach;
    for (int i = 0; i < 6; i++) {
        float4 plane = frame.frustum[i];
        if (dot(plane.xyz, frame.sun_direction.xyz) < 0.0) continue;
        float3 positive = lerp(low, high, step(float3(0.0), plane.xyz));
        if (dot(plane.xyz, positive) + plane.w < 0.0) return true;
    }
    return false;
}

// Whether a box lies wholly within the square around the eye whose points
// take the levels of the sun finer than m (sun_level_inner): what it hides
// lies along the light from it, within that square too, and reads none of m.
bool shadow_level_inside(Shadow_Map m, float3 low, float3 high) {
    float inner = sun_level_inner(m);
    float3 center = 0.5 * (low + high) - frame.camera_position.xyz, half = 0.5 * (high - low);
    float2 at = abs(float2(dot(center, m.right), dot(center, m.up)));
    float2 reach = float2(dot(half, abs(m.right)), dot(half, abs(m.up)));
    return all(at + reach < inner);
}

// Whether map m draws a box of the world: it reaches into its volume, is
// wide enough for its texels and, of a level of the sun, casts into the view
// and onto points that take that level.
bool shadow_map_draws(Shadow_Map m, float3 low, float3 high) {
    if (!shadow_map_reaches(m, low, high) || shadow_map_unseen(m, low, high)) return false;
    return !shadow_map_sun(m) || !shadow_level_inside(m, low, high) && !shadow_unseen_by_view(low, high, SHADOW_WIDE_MAX * shadow_map_texel(m, 0.0));
}

// Whether a map leaves out every instance within a box of a batch whose cull
// distance is `cull` (0: never), as the view does (render.shadow_culled).
bool shadow_culled(Shadow_Map m, float3 low, float3 high, float cull) {
    float4 eye = shadow_map_sun(m) ? float4(frame.camera_position.xyz, 0.0) : params.cull;
    return cull > 0.0 && length(eye.xyz - clamp(eye.xyz, low, high)) > cull + eye.w;
}

// Whether a map draws what moves a batch as it moves it: a level of the sun,
// drawn again every frame, where it moves `metres` at most, enough for its
// texels to show (the vertex hook as it sways now, batch_swayed, or the
// function vertex of its programs, batch_programmed_reach); the tile of a
// light, which is kept, and a level whose texel hides that motion draw it at
// rest.
bool shadow_map_moves(Shadow_Map m, float metres) {
    return shadow_map_sun(m) && metres > 0.5 * shadow_map_texel(m, 0.0);
}

// How far the box of an instance of a batch grows in a map: by what moves it
// there (shadow_map_moves), the vertex hook and the function vertex of its
// programs each.
float shadow_map_grown(Shadow_Map m, Instance row) {
    float swayed = batch_swayed(row), reach = batch_programmed_reach(row);
    return (shadow_map_moves(m, swayed) ? swayed : 0.0) + (shadow_map_moves(m, reach) ? reach : 0.0);
}

// The row of the counts of a map (Stats_Block.shadow_rows): its level of the
// sun, or after them the block of the light of its tile.
uint shadow_stat_row(uint map) {
    return map < SHADOW_SUN_MAPS ? map : SHADOW_SUN_MAPS + (map - SHADOW_SUN_MAPS) / SHADOW_LIGHT_MAPS;
}
#endif
