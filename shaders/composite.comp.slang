#include "native.slang"
// unlayered: while no instance with layers or a thin diffuse transmission is in
// sight (gbuffer.slang).
//! constant unlayered MIRAI_GBUFFER_NO_LAYERS
// unscattered: while no instance with a subsurface is in sight (subsurface.comp).
//! constant unscattered MIRAI_NO_SUBSURFACE
// Opaque composition with a separate Direct target for passes and views
// that need it. A subsurface keeps the share it does not spread and gives
// subsurface.comp the light a white Lambert reflector there would take.
#define GBUFFER_ALBEDO SLOT_PASS0
#define GBUFFER_NORMAL SLOT_PASS1
#define GBUFFER_EMISSION SLOT_PASS2
#include "gbuffer.slang"
#include "pixel.slang"
#include "direct_samples.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

[[vk::binding(SLOT_PASS3, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);
[[vk::binding(SLOT_PASS4, 0)]] Texture2D<float4> direct_light : register(MIRAI_REGISTER(t, SLOT_PASS4), space0);
// gathered: 1 when the light of the probe volume of each point is in indirect_input;
// scattered: 1 when direct_filter.comp left in scatter the direct light of the subsurfaces;
// scale: the pixels across a point of indirect_input.
struct Params_Block { uint gathered; uint scattered; uint scale; uint pad; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
#define CONTACT_SLOT SLOT_PASS5
#define CONTACT_BACK_SLOT SLOT_PASS9
#include "compose.slang"
// rgb: of a pixel with a subsurface, the light a white Lambert reflector there
// takes, of the lights in, then with the light around, as the air keeps it; a:
// its distance, below 0 for every other pixel.
[[vk::binding(SLOT_PASS6, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> scatter : register(MIRAI_REGISTER(u, SLOT_PASS6), space0);
[[vk::binding(SLOT_PASS7, 0)]] Texture2D<float4> g_motion : register(MIRAI_REGISTER(t, SLOT_PASS7), space0);
[[vk::binding(SLOT_PASS8, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> out_display : register(MIRAI_REGISTER(u, SLOT_PASS8), space0);

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 dispatch_id : SV_DispatchThreadID) {
    int2 p = int2(dispatch_id.xy);
    if (any(((p) >= (int2(frame.resolution))))) return;
    float2 uv = (float2(p) + 0.5) * frame.inv_resolution;
    float depth = g_depth.Load(int3(p, 0)).r;
    if (depth_empty(depth)) {
        out_display[p] = float4(compose_background(p, uv), 1.0);
        if (!MIRAI_NO_SUBSURFACE) scatter[p] = float4(0.0, 0.0, 0.0, -1.0);
        return;
    }
    Pixel pixel = pixel_at(p, uv, depth);
    Gbuffer_Pixel g = gbuffer_read(p);
    Shading s = gbuffer_shading(g, pixel);
    bool scatters = !MIRAI_NO_SUBSURFACE && (g.layers.bits & MATERIAL_LAYER_SUBSURFACE) != 0u;
    float3 diffuse = s.diffuse;
    if (scatters) s.diffuse *= mhalf(1.0 - g.layers.subsurface);
    float3 direct = direct_light.Load(int3(p, 0)).rgb;
    // The view of the probes reads them here, in the one read of the pass.
    bool probes = frame.debug_view == DEBUG_PROBES;
    bool gathered = !probes && params.gathered != 0u;
    Light_Points points = light_points(p, pixel.position, g, depth, int(max(params.scale, 1u)), gathered);
    Indirect light = compose_indirect(p, depth, g, s, gathered, points.around, probes);
    Air_Between air;
    float3 color = compose_surface(uv, pixel, g, s, direct, light, air);
    if (!MIRAI_NO_SUBSURFACE) {
        float3 lit = scatters && params.scattered != 0u ? scatter[p].rgb : float3(0.0);
        float3 around = light.irradiance * occlusion_bounced(diffuse, light.occlusion);
        scatter[p] = scatters ? float4(finite_or_zero(lit + around) * air.kept, pixel.distance) : float4(0.0, 0.0, 0.0, -1.0);
    }
    switch (frame.debug_view) {
    case DEBUG_ALBEDO: color = g.base_color; break;
    case DEBUG_NORMAL: color = s.normal * 0.5 + 0.5; break;
    case DEBUG_DIRECT: color = direct; break;
    case DEBUG_INDIRECT:
    case DEBUG_PROBES: color = light.irradiance; break;
    case DEBUG_MOTION: color = float3(abs(g_motion.Load(int3(p, 0)).rg) * 50.0, 0.0); break;
    case DEBUG_DEPTH: color = float3(1.0 / (1.0 + depth_distance(depth) * 0.1)); break;
    case DEBUG_ROUGHNESS: color = float3(g.roughness); break;
    case DEBUG_METALLIC: color = float3(g.metallic); break;
    case DEBUG_EMISSION: color = g.emission; break;
    case DEBUG_UNLIT: color = g.base_color + g.emission; break;
    case DEBUG_LIGHTING: color = finite_or_zero(direct + indirect_compose(s, light)); break;
    default: break;
    }
    out_display[p] = float4(color, 1.0);
}
