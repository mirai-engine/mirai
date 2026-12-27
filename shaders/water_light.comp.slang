#include "native.slang"
//! variant hw MIRAI_HW_RT=1
// front: while no surface in sight may transmit diffusely (Translucent.transmits), the back of none is lit.
//! constant front MIRAI_GLASS_LIGHT_FRONT
//! constant compact MIRAI_LIGHTS_COMPACT
// The light of the local lights and those of extensions on each point of the
// water (water_points.frag), over the reflectance of the point, and the light
// of the probe volume that arrives there: what glass_points.comp gives the
// points of a layer of glass. The light holds the depth of its point in alpha.
#define GLASS_LIGHT
#define GLASS_POINTS
#define MIRAI_POINT_LISTS
#define MIRAI_LIGHTS_EACH
#define MIRAI_NO_SUN_LIGHT
#include "glass_pass.slang"
#include "light_lists.slang"
[[vk::binding(SLOT_PASS8, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> out_probes : register(MIRAI_REGISTER(u, SLOT_PASS8), space0); // glass_probes_texel
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    int2 q = int2(id.xy);
    if (any(q >= glass_points_size())) return;
    float depth = layer_depth.Load(int3(q, 0)).r;
    if (!(depth > 0.0)) {
        out_color[q] = float4(0.0);
        return;
    }
    float2 uv = (float2(q) + 0.5) / float2(glass_points_size());
    uint2 ids = water_ids(depth);
    Material m = material_row(ids.x, material_values_of(ids.y));
    Glass g = glass_of(q, uv, depth, layer_surface.Load(int3(q, 0)), uint4(ids, 0u, 0u));
    Shading s = glass_shading(m, g);
    bool lit = (s.layers & MATERIAL_LAYER_UNLIT) == 0u;
    float3 light = lit ? glass_direct(s, params.light_budget, LIGHTS_LOCAL | LIGHTS_EXTENSION, MIRAI_GLASS_LIGHT_FRONT) : 0.0;
    out_color[q] = float4(min(finite_or_zero(light / glass_point_reflectance(s)), 65000.0), depth);
    // A share of the sky below 0: the point read nothing, and its pixels read the volume themselves.
    float3 diffuse = float3(0.0);
    float4 specular = float4(0.0, 0.0, 0.0, -1.0);
    if (lit && indirect_cached()) {
        glass_probes_read(g, s, g.roughness, diffuse, specular);
        specular.a = isnan(specular.a) ? 0.0 : saturate(specular.a);
    }
    out_probes[glass_probes_texel(q, 0u)] = float4(min(finite_or_zero(diffuse), 65000.0), specular.a);
    out_probes[glass_probes_texel(q, 1u)] = float4(min(finite_or_zero(specular.rgb), 65000.0), 0.0);
}
