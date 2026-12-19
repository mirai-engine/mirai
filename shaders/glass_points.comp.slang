#include "native.slang"
//! variant hw MIRAI_HW_RT=1
// front: while no glass in sight may transmit diffusely (Translucent.transmits), the back of none is lit.
//! constant front MIRAI_GLASS_LIGHT_FRONT
// The light of the local lights and those of extensions on a layer of glass
// at one point of each 2x2 pixels, over the reflectance of the point
// (glass_point_reflectance), which glass_light.comp takes to each pixel by
// its own; and the light of the probe volume that arrives there
// (glass_probes_read), which each pixel reflects by its own lobes. The
// point is the first pixel of its 2x2 that the layer lights,
// in the order of glass_point_pixel. Its lobes widen by the spread of the
// normal over the pixels it stands for, as those of the points of the direct
// light of the opaque scene do (direct_point_gbuffer), or a highlight
// narrower than a point would come and go as the jitter moves what it sees.
#define GLASS_LIGHT
#define MIRAI_LIGHT_MAPS
#define SUN_SHADOW_SLOT SLOT_PASS5
#include "glass_pass.slang"
// render.Gpu_Glass_Dispatch from GLASS_DISPATCH_THROUGH, a dispatch of 4
// words for each layer: a point on glass that refracts turns on the copy of
// the scene and the way through of its layer (glass_shade).
[[vk::binding(SLOT_PASS6, 0)]] RWStructuredBuffer<uint> layer_through : register(MIRAI_REGISTER(u, SLOT_PASS6), space0);
[[vk::binding(SLOT_PASS8, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> out_probes : register(MIRAI_REGISTER(u, SLOT_PASS8), space0); // glass_probes_texel
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

// The square of the change of the normal of the layer from pixel p to `beside` on its surface.
float normal_step(float3 normal, int2 beside) {
    beside = min(beside, int2(frame.resolution) - 1);
    if (!(layer_depth.Load(int3(beside, 0)).r > 0.0)) return 0.0;
    float3 there = gbuffer_normal_unpack(layer_normal.Load(int3(beside, 0)));
    float3 step = dot(there, normal) >= 0.9 ? there - normal : float3(0.0);
    return dot(step, step);
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 dispatch_id : SV_DispatchThreadID) {
    int2 q = int2(dispatch_id.xy);
    if (any(q >= glass_points_size())) return;
    uint place = 0u;
    int2 p = int2(0);
    for (uint i = 0u; i < 4u && place == 0u; i++) {
        p = min(q * 2 + glass_point_pixel(i), int2(frame.resolution) - 1);
        if (glass_lit_at(p)) place = i + 1u;
    }
    if (place == 0u) {
        out_color[q] = float4(0.0);
        return;
    }
    float depth = layer_depth.Load(int3(p, 0)).r;
    float4 normal = layer_normal.Load(int3(p, 0));
    float2 uv = (float2(p) + 0.5) * frame.inv_resolution;
    uint2 ids = layer_ids.Load(int3(p, 0));
    Material m = material_row(ids.x, material_values_of(ids.y));
    uint through = 4u * params.layer;
    if (WaveActiveAnyTrue(m.transmission > 0.0) && WaveIsFirstLane() && layer_through[through + 2u] == 0u) {
        uint2 groups = (uint2(frame.resolution) + 7u) / 8u;
        InterlockedMax(layer_through[through], groups.x);
        InterlockedMax(layer_through[through + 1u], groups.y);
        InterlockedMax(layer_through[through + 2u], 1u);
    }
    Glass g = glass_of(p, uv, depth, layer_albedo.Load(int3(p, 0)), normal, layer_emission.Load(int3(p, 0)));
    // What it sends where it covers: each pixel weighs it by its own cover.
    g.alpha = 1.0;
    float roughness = g.roughness;
    float variance = 0.75 * (normal_step(g.normal, p + int2(1, 0)) + normal_step(g.normal, p + int2(0, 1)));
    g.roughness = roughness_widened(g.roughness, variance);
    if (g.layers.coat > 0.0) g.layers.coat_roughness = roughness_widened(g.layers.coat_roughness, variance);
    Shading s = glass_shading(m, g);
    bool exterior = (gbuffer_bits_unpack(normal) & GBUFFER_GLASS_SHEET) != 0u;
    float3 light = glass_light(g, s, 0.0, params.light_budget, MIRAI_GLASS_LIGHT_FRONT, exterior, GLASS_LIGHT_POINT);
    out_color[q] = float4(finite_or_zero(light / glass_point_reflectance(s)), float(place));
    // A share of the sky below 0: the point read nothing, and its pixels read the volume themselves.
    float3 diffuse = float3(0.0);
    float4 specular = float4(0.0, 0.0, 0.0, -1.0);
    if (indirect_cached() && (s.layers & MATERIAL_LAYER_UNLIT) == 0u) {
        glass_probes_read(g, s, roughness, diffuse, specular);
        specular.a = isnan(specular.a) ? 0.0 : saturate(specular.a);
    }
    out_probes[glass_probes_texel(q, 0u)] = float4(min(finite_or_zero(diffuse), 65000.0), specular.a);
    out_probes[glass_probes_texel(q, 1u)] = float4(min(finite_or_zero(specular.rgb), 65000.0), 0.0);
}
