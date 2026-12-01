#include "native.slang"
// The light of each pixel, over the emission the resolve left in the image:
// the sky where nothing is, and a surface lit alike from everywhere. Under an
// atmosphere, the image takes the air between the eye and each pixel (its
// aerial perspective, aerial.slang).
#define GBUFFER_ALBEDO SLOT_PASS0
#define GBUFFER_NORMAL SLOT_PASS1
#define GBUFFER_SURFACE SLOT_PASS2
#include "gbuffer.slang"
#include "visibility.slang"
#include "grid.slang"
#include "pixel.slang"
#include "aerial.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

[[vk::binding(SLOT_PASS3, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);
[[vk::binding(SLOT_PASS4, 0)]] Texture2D<float4> g_motion : register(MIRAI_REGISTER(t, SLOT_PASS4), space0);
[[vk::binding(SLOT_PASS5, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> image : register(MIRAI_REGISTER(u, SLOT_PASS5), space0);

// What a white surface shows of the sun and the sky, whichever way it faces.
float3 light_around() { return frame.sun_color.rgb * (frame.sun_direction.w > 0.5 ? 0.5 : 0.0) + sky_irradiance(float3(0.0, 1.0, 0.0)); }

// A color of its own for each level.
float3 level_color(int2 p) {
    uint2 id = visibility.Load(int3(p, 0));
    if (id.x == 0u) return float3(0.02);
    uint level = shape_level(copies[id.x - 1u].shape);
    float3 hue = saturate(abs(frac(float(level) * 0.13 + float3(0.0, 0.333, 0.667)) * 6.0 - 3.0) - 1.0);
    uint h = id.y * 2654435761u;
    return hue * (0.6 + 0.4 * float(h >> 24u) / 255.0);
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 dispatch_id : SV_DispatchThreadID) {
    int2 p = int2(dispatch_id.xy);
    if (any(p >= int2(frame.resolution))) return;
    float2 uv = (float2(p) + 0.5) * frame.inv_resolution;
    float depth = g_depth.Load(int3(p, 0)).r;
    if (depth_empty(depth)) {
        float3 sky_dir = view_direction(uv);
        bool nested = false;
#ifdef MIRAI_NESTED_VIEWS
        // Nothing was drawn in a pixel of a nested view: its sky is the one that view looks at.
        uint view = pixel_view(p);
        if (view != 0u) {
            sky_dir = transform_vector(frame.nested[view - 1u].to_world, sky_dir);
            nested = true;
        }
#endif
        float3 sky = sky_shown(sky_dir);
        // The editor's reference grid goes behind transparency.
        image[p] = float4(nested ? sky : ground_grid_background(sky, uv), 0.0);
        return;
    }
    Pixel pixel = pixel_at(p, uv, depth);
    Gbuffer_Pixel g = gbuffer_read(p);
    float4 emitted = image[p];
    float3 lit = (g.bits & MATERIAL_LAYER_UNLIT) != 0u ? float3(0.0) : g.base_color * light_around() * g.occlusion;
    float3 color = finite_or_zero(lit + emitted.rgb);
    Air_Between air = air_between(uv, pixel.distance);
    color = color * air.kept + air.sent;
    switch (frame.debug_view) {
    case DEBUG_ALBEDO: color = g.base_color; break;
    case DEBUG_NORMAL: color = g.normal * 0.5 + 0.5; break;
    case DEBUG_MOTION: color = float3(abs(g_motion.Load(int3(p, 0)).rg) * 50.0, 0.0); break;
    case DEBUG_DEPTH: color = float3(1.0 / (1.0 + depth_distance(depth) * 0.1)); break;
    case DEBUG_ROUGHNESS: color = float3(g.roughness); break;
    case DEBUG_METALLIC: color = float3(g.metallic); break;
    case DEBUG_EMISSION: color = emitted.rgb; break;
    case DEBUG_OCCLUSION: color = float3(g.occlusion); break;
    case DEBUG_UNLIT: color = g.base_color + emitted.rgb; break;
    case DEBUG_LEVELS: color = level_color(p); break;
    default: break;
    }
    // Its alpha: what of the image is emission, as a meter counts it (exposure_histogram.comp).
    image[p] = float4(color, (g.bits & GBUFFER_EMISSION_RELATIVE) != 0u ? -1.0 : luminance(emitted.rgb) * air.kept.g);
}
