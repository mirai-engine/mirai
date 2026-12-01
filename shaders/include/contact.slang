// What of the sun the image itself stops on its way to a pixel: the lookup of
// the maps of the sun moves off the surface by some of their texels (sun_in),
// which skips what stands nearer than that (a blade beside another, a leaf over
// the next, the foot of a stone). A ray toward the sun as long as what they
// skip is marched over the depth of the view; the maps hold the rest. Nothing
// of the frame before.
#ifndef MIRAI_CONTACT_SLANG
#define MIRAI_CONTACT_SLANG
#include "light.slang"
#include "gbuffer.slang"

static const float CONTACT_STEP = 3.0;                 // pixels of a step, more where the ray is longer than the most of them
static const float2 CONTACT_STEPS = float2(4.0, 16.0); // the least and the most
static const float CONTACT_TEXELS = 7.0; // of the maps, the length of the ray
static const float CONTACT_THICK = 0.4;  // of that length, how deep behind what the image shows the ray is still inside it, less the deeper
static const float2 CONTACT_RISE = float2(0.05, 0.25); // the sines over the triangle of the place between which a place of the image comes to be another surface

// What of the light a surface of the image stops passes through it (Material_Layers.diffuse_transmission).
float3 contact_passes(int2 q) {
    uint4 extra = gbuffer_extra_target.Load(int3(q, 0));
    if ((extra.x & MATERIAL_LAYER_DIFFUSE_TRANSMISSION) == 0u) return float3(0.0);
    Gbuffer_Extra e = gbuffer_extra_unpack(extra, float3(0.0), 0.0);
    return saturate(e.layers.diffuse_transmission) * saturate(e.layers.diffuse_transmission_color);
}

// depths: linear. face: of the triangle, on the side of it the sun is on. width: of a pixel there, metres.
float3 contact_reaches(Texture2D<float4> depths, float3 world, float3 face, float width) {
    if (light.sun_right.w <= 0.0) return float3(1.0);
    float reach = CONTACT_TEXELS * sun_texel_at(world, width);
    float3 from = world + face * width;
    float3 along = light.sun.xyz * reach;
    float4 c0 = view_clip(from), c1 = view_clip(from + along);
    if (min(c0.w, c1.w) <= 1e-3) return float3(1.0);
    float2 across = (c1.xy / c1.w - c0.xy / c0.w) * 0.5 * frame.resolution;
    float pixels = length(across);
    if (pixels < 2.0) return float3(1.0);
    uint steps = uint(clamp(pixels / CONTACT_STEP, CONTACT_STEPS.x, CONTACT_STEPS.y));
    float nearer = clamp(pixels / (CONTACT_STEP * CONTACT_STEPS.y), 1.0, 2.0); // which step more where they start
    float thick = CONTACT_THICK * reach;
    float depth0 = view_depth(from), depth1 = view_depth(from + along);
    float3 open = float3(1.0);
    for (uint i = 0u; i < steps; i++) {
        float t = pow((float(i) + 0.7) / float(steps), nearer);
        float4 c = lerp(c0, c1, t);
        int2 q = int2((c.xy / c.w * float2(0.5, -0.5) + 0.5) * frame.resolution);
        if (any(q < int2(0)) || any(q >= int2(frame.resolution))) break;
        float depth = depths.Load(int3(q, 0)).r;
        if (!(depth > 0.0) || depth >= lerp(depth0, depth1, t)) continue;
        float3 seen = position_from_depth((float2(q) + 0.5) * frame.inv_resolution, depth);
        float3 to = seen - world;
        float inside = saturate(2.0 - 2.0 * length(seen - (from + along * t)) / thick);
        float apart = saturate(((dot(to, face) - width) / max(length(to), 1e-6) - CONTACT_RISE.x) / (CONTACT_RISE.y - CONTACT_RISE.x));
        float stops = inside * apart * (1.0 - t * t * t);
        if (stops > 0.0) open = min(open, lerp(float3(1.0), contact_passes(q), stops));
    }
    return open;
}
#endif
