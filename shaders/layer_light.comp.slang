#include "native.slang"
//! variant hw MIRAI_HW_RT=1
// front: while no surface in sight may transmit diffusely (Translucent.transmits), the back of none is lit.
//! constant front MIRAI_GLASS_LIGHT_FRONT
//! constant compact MIRAI_LIGHTS_COMPACT
// The light of the local lights and those of extensions on each point of a
// layer (layer_points.frag), over the reflectance of the point
// (glass_point_reflectance), which layer.frag takes to each pixel by its own;
// and the light of the probe volume that arrives there (glass_probes_read),
// which each pixel reflects by its own lobes. The light holds the depth of its
// point in alpha, 0 where there is none.
#define GLASS_LIGHT
#define GLASS_POINTS
#define MIRAI_POINT_LISTS
#define MIRAI_LIGHTS_EACH
#define MIRAI_NO_SUN_LIGHT
#include "glass_pass.slang"
#include "light_lists.slang"
[[vk::binding(SLOT_PASS0, 0)]] [[vk::image_format("rgba32ui")]] Texture2D<uint4> point_surface : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] [[vk::image_format("rg32ui")]] Texture2D<uint2> point_ids : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_LAYERS, 0)]] [[vk::image_format("rgba32ui")]] Texture2D<uint4> point_layers : register(MIRAI_REGISTER(t, SLOT_LAYERS), space0);
[[vk::binding(SLOT_PASS7, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> out_light : register(MIRAI_REGISTER(u, SLOT_PASS7), space0);
[[vk::binding(SLOT_PASS8, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> out_probes : register(MIRAI_REGISTER(u, SLOT_PASS8), space0); // glass_probes_texel
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

// The surface of a point: what it sends where it covers, which each pixel weighs by its own cover.
Glass point_glass(int2 q, float depth) {
    uint4 surface = point_surface.Load(int3(q, 0));
    float4 albedo = unpack_rgba8(surface.x);
    float4 specular = unpack_rgba8(surface.y);
    float2 uv = (float2(q) + 0.5) / float2(glass_points_size());
    Glass g = (Glass)0;
    g.position = position_from_depth(uv, depth);
    g.normal = unpack_normal(surface.z);
    g.view = -view_direction(uv);
    g.base_color = srgb_to_linear(albedo.rgb);
    g.metallic = albedo.a;
    g.roughness = float(surface.w & 1023u) / 1023.0;
    g.alpha = g.occlusion = 1.0;
    g.f0 = srgb_to_linear(specular.rgb);
    g.f90 = specular.a;
    g.layers = gbuffer_layers_unpack(point_layers.Load(int3(q, 0)), surface.w >> 20u);
    return g;
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    int2 q = int2(id.xy);
    if (any(q >= glass_points_size())) return;
    float depth = layer_depth.Load(int3(q, 0)).r;
    if (!(depth > 0.0)) {
        out_light[q] = float4(0.0);
        return;
    }
    uint2 ids = point_ids.Load(int3(q, 0)).xy;
    Glass g = point_glass(q, depth);
    Shading s = glass_shading(material_row(ids.x, material_values_of(ids.y)), g);
    bool lit = (s.layers & MATERIAL_LAYER_UNLIT) == 0u;
    float3 light = lit ? glass_direct(s, params.light_budget, LIGHTS_LOCAL | LIGHTS_EXTENSION, MIRAI_GLASS_LIGHT_FRONT) : 0.0;
    out_light[q] = float4(min(finite_or_zero(light / glass_point_reflectance(s)), 65000.0), depth);
    // A share of the sky below 0: the point read nothing, and its pixels read the volume themselves.
    float3 diffuse = float3(0.0);
    float4 specular = float4(0.0, 0.0, 0.0, -1.0);
    if (lit && indirect_cached()) {
        glass_probes_read(g, s, g.roughness, diffuse, specular);
        specular.a = is_finite(specular.a) ? saturate(specular.a) : 0.0;
    }
    out_probes[glass_probes_texel(q, 0u)] = float4(min(finite_or_zero(diffuse), 65000.0), specular.a);
    out_probes[glass_probes_texel(q, 1u)] = float4(min(finite_or_zero(specular.rgb), 65000.0), 0.0);
}
