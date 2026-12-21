#include "native.slang"
//! variant hw MIRAI_HW_RT=1
//! variant mapped MIRAI_GLASS_MAPPED=1 MIRAI_NO_SHADOW_RAYS=1
// front: while no glass in sight may transmit diffusely (Translucent.transmits), the back of none is lit.
//! constant front MIRAI_GLASS_LIGHT_FRONT
// The light of each pixel of a layer of glass itself, before glass.comp adds
// over it what the layer lets through: the sun and the emission at each
// pixel; the local lights from the points around it (glass_points.comp) by
// its own reflectance; and the light of the probe volume that arrives at
// those points by its own lobes, with the sky of its specular lobe along its
// own direction, else, where no point of its surface is around or it has
// lobes the points do not read, from the volume at the pixel. The sun takes
// its shadows from the maps of the view where these hold the point
// (MIRAI_LIGHT_MAPS of lighting.slang), and traces them where they do not.
// A blend that lets nothing through (transmission 0) is composed here over
// what is behind it, through the air in front of it, as the forward blends
// are: but in a medium (params.medium), whose way behind it glass.comp takes
// from the copy of the scene.
#define GLASS_LIGHT
#define MIRAI_LIGHT_MAPS
#define SUN_SHADOW_SLOT SLOT_PASS5
#include "glass_pass.slang"
#include "direct_samples.slang"
#include "aerial.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1
[[vk::binding(SLOT_PASS6, 0)]] Texture2D<float4> points : register(MIRAI_REGISTER(t, SLOT_PASS6), space0);
[[vk::binding(SLOT_PASS8, 0)]] Texture2D<float4> point_probes : register(MIRAI_REGISTER(t, SLOT_PASS8), space0); // glass_probes_texel

// What the points around pixel p of the layer give it: the light of the
// points over their reflectance, from those of the four around it that lie
// on its surface, as the pixels of the opaque scene take theirs
// (direct_filter.comp); where none does, from the nearest of its instance,
// else from that of its own 2x2. The light of the probes comes from those on
// its surface that read it alone (`probes`).
struct Points_Seen {
    float3 light;
    float3 diffuse;
    float4 specular;
    bool probes;
};
Points_Seen glass_points_at(int2 p, Glass g, uint instance) {
    int2 size = glass_points_size();
    float2 at = float2(p) * 0.5;
    int2 low = int2(floor(at));
    float2 f = at - float2(low);
    float4 normal = float4(g.normal, frame.footprint.x + frame.footprint.y * view_depth(g.position));
    float3 sum = float3(0.0), nearest = points.Load(int3(p / 2, 0)).rgb, diffuse = float3(0.0);
    float4 specular = float4(0.0);
    float weight = 0.0, read = 0.0, best = -1.0;
    [unroll]
    for (uint i = 0u; i < 4u; i++) {
        int2 o = int2(int(i & 1u), int(i >> 1u));
        int2 q = low + o;
        if (any(q >= size)) continue;
        float4 texel = points.Load(int3(q, 0));
        if (!(texel.a > 0.5)) continue;
        int2 source = min(q * 2 + glass_point_pixel(uint(texel.a) - 1u), int2(frame.resolution) - 1);
        if (layer_ids.Load(int3(source, 0)).y != instance) continue;
        float w = (o.x != 0 ? f.x : 1.0 - f.x) * (o.y != 0 ? f.y : 1.0 - f.y) + 1e-4;
        if (w > best) {
            best = w;
            nearest = texel.rgb;
        }
        float3 position = position_from_depth((float2(source) + 0.5) * frame.inv_resolution, layer_depth.Load(int3(source, 0)).r);
        if (!direct_surface(g.position, normal, position, gbuffer_normal_unpack(layer_normal.Load(int3(source, 0))), 2.0)) continue;
        sum += w * texel.rgb;
        weight += w;
        float4 d = point_probes.Load(int3(glass_probes_texel(q, 0u), 0));
        if (!(d.a >= 0.0)) continue;
        diffuse += w * d.rgb;
        specular += w * float4(point_probes.Load(int3(glass_probes_texel(q, 1u), 0)).rgb, d.a);
        read += w;
    }
    Points_Seen seen;
    seen.light = weight > 0.0 ? sum / weight : nearest;
    seen.probes = read > 0.0;
    seen.diffuse = seen.probes ? diffuse / read : float3(0.0);
    seen.specular = seen.probes ? specular / read : float4(0.0);
    return seen;
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 dispatch_id : SV_DispatchThreadID) {
    int2 p = int2(dispatch_id.xy);
    if (any(p >= int2(frame.resolution))) return;
    float depth;
    if (!glass_lit_at(p, depth)) return;
    float4 normal = layer_normal.Load(int3(p, 0));
    float2 uv = (float2(p) + 0.5) * frame.inv_resolution;
    uint2 ids = layer_ids.Load(int3(p, 0));
    Material m = material_row(ids.x, material_values_of(ids.y));
    Glass g = glass_of(p, uv, depth, layer_albedo.Load(int3(p, 0)), normal, layer_emission.Load(int3(p, 0)));
    // An index-matched boundary only transmits the light composed in glass.comp.
    if (m.transmission == 1.0 && g.f90 == 0.0 && all(g.f0 == 0.0) && g.layers.bits == 0u) {
        out_color[p] = float4(finite_or_zero(g.emission * saturate(g.alpha)), 1.0);
        return;
    }
    bool exterior = (gbuffer_bits_unpack(normal) & GBUFFER_GLASS_SHEET) != 0u;
    Shading s = glass_shading(m, g);
    float covered = saturate(g.alpha);
    float3 light = glass_light(g, s, 0.0, params.light_budget, MIRAI_GLASS_LIGHT_FRONT, exterior, GLASS_LIGHT_SUN);
    if ((s.layers & MATERIAL_LAYER_UNLIT) == 0u && covered > 0.0) {
        Points_Seen seen = glass_points_at(p, g, ids.y);
        float3 around;
        [branch]
        if (seen.probes && glass_probes_shared(s)) around = glass_indirect_given(g, s, seen.diffuse, seen.specular, exterior);
        else around = glass_indirect(g, s, 0.0, covered, exterior);
        light += (seen.light * glass_point_reflectance(s) + around) * covered;
    }
    if (glass_composed_here(m)) {
        Air_Between air = air_between(uv, length(g.position - frame.camera_position.xyz));
        glass_coverage(p, covered);
        light = light * air.kept + (1.0 - covered) * out_color[p].rgb + covered * air.sent;
    }
    out_color[p] = float4(finite_or_zero(light), 1.0);
}
