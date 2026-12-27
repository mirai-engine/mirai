// Water_Depth binds the layer an interval starts behind and here the other
// layer: farther, it ends the interval; nearer, the fog starts at it. Between
// the water and the glass layers red is the end and green the nearest layer.
#ifndef MIRAI_BLEND_DEPTH_SLANG
#define MIRAI_BLEND_DEPTH_SLANG
#include "depth.slang"
#include "media_grid.slang"

[[vk::binding(SLOT_GLASS_DEPTH, 0)]] Texture2D<float4> blend_limit : register(MIRAI_REGISTER(t, SLOT_GLASS_DEPTH), space0);

float blend_far(int2 pixel, float layer) {
    float limit = blend_limit.Load(int3(pixel, 0)).r;
    return limit > layer ? limit : 0.0;
}

// render.Glass_Side
static const uint BLEND_BEHIND = 1u;
static const uint BLEND_FRONT = 2u;

// The same edge belongs to exactly one pass even for adjacent samples.
bool blend_side(uint pass, int2 pixel, float depth, out float from) {
    from = 0.0;
    if (pass == 0u) return true;
    float layer = glass_depth.Load(int3(pixel, 0)).r;
    bool behind = behind_layer(depth, layer);
    if (pass != BLEND_BEHIND) return !behind;
    if (!behind) return false;
    from = layer;
    return !behind_layer(depth, blend_far(pixel, layer));
}

// Fog is composited up to the nearest pane once. Water is integrated
// one interval at a time, up to the pane in front of the fragment.
Media_Between blend_media(Texture3D<float4> media, Media_Grid grid, int2 pixel, float3 position, float from) {
    float2 ends = from > 0.0 && grid.valid != 0u ? blend_limit.Load(int3(pixel, 0)).rg : float2(0.0);
    float other = ends.y > 0.0 ? ends.y : ends.x;
    float fog_from = other > 0.0 ? min(other, from) : from;
    return media_over(media, grid, position, fog_from, from);
}
#endif
