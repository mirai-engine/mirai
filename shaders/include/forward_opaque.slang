// Forward draws precede glass and the integration of the view's media.
#define MIRAI_NO_SHADOW_RAYS
#define MIRAI_LIGHT_MAPS
#define MIRAI_FORWARD_GRID
#define MIRAI_POINT_LISTS
#define MIRAI_LIGHTS_EACH
#define SUN_SHADOW_SLOT SLOT_PASS8
#include "light_lists.slang"
#include <extension_hooks.slang>
#include "gbuffer.slang"
#include "pixel.slang"
#include "compose.slang"

struct Forward_Params { uint light_budget, meter, pad0, pad1; };
[[vk::binding(SLOT_PASS5, 0)]] ConstantBuffer<Forward_Params> forward_params
    : register(MIRAI_REGISTER(b, SLOT_PASS5), space0);
[[vk::binding(SLOT_PASS7, 0)]] StructuredBuffer<uint4> light_grid
    : register(MIRAI_REGISTER(t, SLOT_PASS7), space0);
#include "forward_grid.slang"

struct Forward_Output {
    [[vk::location(0)]] float4 color : SV_Target0;
#ifdef FORWARD_MOTION
    [[vk::location(1)]] float2 motion : SV_Target1;
#ifdef FORWARD_NORMAL
    [[vk::location(2)]] uint normal : SV_Target2;
#endif
#elif defined(FORWARD_NORMAL)
    [[vk::location(1)]] uint normal : SV_Target1;
#endif
#ifdef FORWARD_DEPTH
    float depth : SV_Depth;
#endif
};

Forward_Output forward_opaque(Gbuffer_Pixel g, float2 at, float3 place, float3 rest, float2 motion) {
    Forward_Output output;
#ifdef FORWARD_MOTION
    output.motion = motion;
#endif
#ifdef FORWARD_NORMAL
    output.normal = gbuffer_normal_pack(g.normal, g.bits);
#endif
#ifdef FORWARD_DEPTH
    float4 clip = view_clip(place);
    output.depth = clip.z / clip.w;
#endif
    Pixel pixel;
    pixel.position = place;
    pixel.view = -to_eye(place);
    pixel.distance = eye_distance(place);
    Shading s = gbuffer_shading(g, pixel);
    float3 direct = float3(0.0);
    Indirect light = (Indirect)0;
    float reflectance = 0.0;
    if ((g.bits & MATERIAL_LAYER_UNLIT) == 0u) {
        uint sides = shading_transmits(s) ? 2u : 1u;
        [loop]
        for (uint i = 0u; i < sides; ++i) {
            Shading side = i == 0u ? s : shading_back(s);
            direct += direct_lighting(side, view_bias(pixel.distance), forward_params.light_budget,
                                     LIGHTS_ALL, float2(-1.0, 0.0), place - rest);
        }
        uint wants = INDIRECT_DIFFUSE | INDIRECT_SPECULAR | (s.coat > 0.0 ? INDIRECT_COAT : 0u);
        light = indirect_lobes(rest, s.normal, s.view, s, wants, g.occlusion);
        reflectance = luminance(lerp(g.base_color, g.f0, g.metallic));
    }
    Air_Between air;
    float3 color = compose_surface(at * frame.inv_resolution, pixel, g, s, direct, light, air);
    float visible = 1.0;
    if (frame.debug_view == DEBUG_SHADOWS && sun_mapped())
        visible = sun_shadow_seen(place, s.normal, true);
    output.color = surface_display(color, g, s, direct, light, visible, view_depth(place),
                                   motion, reflectance, forward_params.meter != 0u);
    return output;
}
