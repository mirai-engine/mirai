#include "native.slang"
//! per surface program glass
//! variant hw MIRAI_HW_RT=1
//! variant mapped MIRAI_NO_SHADOW_RAYS=1
// front: while no surface in sight may transmit diffusely (Translucent.transmits), the back of none is lit.
//! constant front MIRAI_GLASS_LIGHT_FRONT
//! constant dry MIRAI_DRY_VIEW
// above, below: the draw is of the outside faces alone, or of the inside ones of the solid the camera is in.
//! constant above MIRAI_LAYER_ABOVE
//! constant below MIRAI_LAYER_BELOW
// given: every pixel takes the light of the probe volume from the points.
//! constant given MIRAI_LAYER_GIVEN
// even: no water the view can meet changes from place to place.
//! constant even MIRAI_MEDIA_EVEN
// open: the frame has one water, and the draw is of its outside: the sun reaches it through none.
//! constant open MIRAI_SUN_OPEN
// sheet, panes: every surface is an open solid, as water is, or none is.
//! constant sheet MIRAI_LAYER_SHEET
//! constant panes MIRAI_LAYER_PANES
// The nearest surface of a layer at each pixel, the water or the glass of the
// view (render/water.odin), lit and laid over what lies behind it, which it
// shows bent, blurred and through its medium. Only the fragment whose depth is
// that of layer_depth.frag runs, so a pixel is lit once whatever folds over
// it. Only the sun can cast a shadow per pixel here: the local lights and
// those of extensions come from the points (layer_light.comp).
#define GLASS_LIGHT
#define MIRAI_TEXTURE_FEEDBACK
#define MIRAI_LIGHT_MAPS
#define SUN_SHADOW_SLOT SLOT_GLASS_DEPTH
#include "raster.slang"
#include "glass_pass.slang"
#include "glass_surface.slang"
#include "aerial.slang"
// The points of layer_light.comp.
[[vk::binding(SLOT_PASS0, 0)]] Texture2D<float4> point_light : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> point_probes : register(MIRAI_REGISTER(t, SLOT_PASS1), space0); // glass_probes_texel

struct Points_Seen {
    float3 light;
    float3 diffuse;
    float4 specular;
    bool probes;
};
// The light of the four points around a pixel that lie on its surface, by
// its slope there; where none does, that of the one nearest in depth.
Points_Seen layer_points_at(float2 uv, float depth, float slope) {
    Points_Seen seen = (Points_Seen)0;
    int2 size = glass_points_size();
    float2 at = uv * float2(size) - 0.5;
    int2 low = int2(floor(at));
    float2 f = at - float2(low);
    float most = 3.0 * slope + 0.002 * depth + 0.01;
    float weight = 0.0, read = 0.0, nearest = FLT_MAX;
    int2 closest = int2(0);
    [unroll]
    for (int i = 0; i < 4; i++) {
        int2 o = int2(i & 1, i >> 1);
        int2 q = clamp(low + o, int2(0), size - 1);
        float4 texel = point_light.Load(int3(q, 0));
        if (!(texel.a > 0.0)) continue;
        float apart = abs(texel.a - depth);
        if (apart < nearest) {
            nearest = apart;
            closest = q;
        }
        if (apart > most) continue;
        float2 near = select(o == int2(0), 1.0 - f, f);
        float w = near.x * near.y + 1e-4;
        seen.light += w * texel.rgb;
        weight += w;
        float4 diffuse = point_probes.Load(int3(glass_probes_texel(q, 0u), 0));
        if (!(diffuse.a >= 0.0)) continue;
        seen.diffuse += w * diffuse.rgb;
        seen.specular += w * float4(point_probes.Load(int3(glass_probes_texel(q, 1u), 0)).rgb, diffuse.a);
        read += w;
    }
    if (weight > 0.0) {
        seen.light /= weight;
        seen.probes = read > 0.0;
        seen.diffuse /= max(read, 1e-6);
        seen.specular /= max(read, 1e-6);
    } else if (nearest < FLT_MAX) {
        float4 diffuse = point_probes.Load(int3(glass_probes_texel(closest, 0u), 0));
        seen.light = point_light.Load(int3(closest, 0)).rgb;
        seen.diffuse = diffuse.rgb;
        seen.specular = float4(point_probes.Load(int3(glass_probes_texel(closest, 1u), 0)).rgb, diffuse.a);
        seen.probes = diffuse.a >= 0.0;
    }
    return seen;
}

struct Stage_Output {
    [[vk::location(0)]] float4 color : SV_Target0;
    [[vk::location(1)]] float4 composition : SV_Target1; // coverage over what is behind, and the share the surface gives the motion
};
Stage_Output layer_output(float3 color, float covered, bool sheet) {
    Stage_Output output;
    float weight = saturate(covered);
    output.color = float4(min(finite_or_zero(color), 65504.0), 1.0);
    output.composition = float4(weight, sheet ? weight : 0.0, 0.0, weight);
    return output;
}

[shader("fragment")]
[earlydepthstencil]
Stage_Output main(Raster_Input input, float4 pixel_position : SV_Position, bool front_facing : SV_IsFrontFace) {
    input = raster_facing(input, front_facing);
    int2 p = int2(pixel_position.xy);
    Material m = fragment_material(input);
    // The glass on the other side of the water, or a blend that lies on the glass.
    if (!(m.transmission > 0.0) || !(layer_depth.Load(int3(p, 0)).r > 0.0)) discard;
    float2 uv = (float2(p) + 0.5) * frame.inv_resolution;
    float depth = fragment_depth(input);
    float slope = abs(ddx(depth)) + abs(ddy(depth));
    uint instance = input.in_instance;
    bool leaving = MIRAI_LAYER_BELOW || !MIRAI_LAYER_ABOVE && raster_back(input) && material_solid(m);
    bool sheet = MIRAI_LAYER_SHEET && !leaving || !MIRAI_LAYER_PANES && !leaving && material_solid(m) && solid_open(instance);
    Fragment f = fragment_evaluate(input, m, opaque_depth_at(g_depth, p));
    Glass g = fragment_glass(f, position_from_depth(uv, depth));
    g.view = -view_direction(uv);
    g.occlusion = 1.0;
    float covered = saturate(g.alpha);
    Shading s = glass_shading(m, g);
    bool matched = m.transmission == 1.0 && g.f90 == 0.0 && all(g.f0 == 0.0) && g.layers.bits == 0u;
    bool lit = !leaving && covered > 0.0 && !matched && (s.layers & MATERIAL_LAYER_UNLIT) == 0u;
    Points_Seen seen = (Points_Seen)0;
    if (lit && params.points != 0u) seen = layer_points_at(uv, depth, slope);
    // A sliver between the points reflects the sky.
    if (MIRAI_LAYER_GIVEN && !seen.probes) seen.specular = float4(0.0, 0.0, 0.0, 1.0);
    bool shared = MIRAI_LAYER_GIVEN || seen.probes && glass_probes_shared(s);
    Solid_Way way = (Solid_Way)0;
    if (leaving && covered > 0.0) {
        // What is left of the clear way from the eye goes on past the reflection, as part of its way.
        float3 inside = reflect(-g.view, g.normal);
        float clear = max(media_clear() - eye_distance(g.position), 0.0);
        way = solid_way(m, instance, g.position + clear * inside, inside, max(params.max_distance - clear, 0.0), params.medium_top);
    }
    // What the probes give a face the view enters and one it leaves, through
    // one call: a second would be a second copy of the read of the volume.
    uint wants = 0u;
    if (leaving) wants = any(way.through != 0.0) ? INDIRECT_SPECULAR : 0u;
    else if (lit && !shared) wants = glass_wants(s, true);
    Indirect light = indirect_make(float3(0.0), float3(0.0), g.occlusion);
    light.coat_radiance = float3(0.0);
    [branch]
    if (wants != 0u) light = indirect_lobes(g.position, g.normal, g.view, s, wants, g.occlusion, sheet);
    if (leaving) return layer_output(glass_leave(p, uv, depth, g, m, way, light.radiance), covered, false);
    if (lit && shared) light = glass_indirect_given(g, s, seen.diffuse, seen.specular, sheet);
    float3 own = g.emission;
    if (lit) own += glass_sun(s) + seen.light * glass_point_reflectance(s) + indirect_compose(s, light);
    own *= covered;
    Air_Between air = air_between(uv, length(g.position - frame.camera_position.xyz));
    float3 sharp = scene.Load(int3(p, 0)).rgb;
    float4 effect = sheet && params.wet_blend != 0u ? wet_effect[p] : float4(0.0);
    float3 behind = max(0.0, sharp * (1.0 - effect.a) + effect.rgb) * (1.0 - covered);
    float3 through = covered * glass_through(m, g, s);
    float3 radiance, absorbed = float3(1.0), scattered = float3(0.0);
    if (sheet) {
        Sheet_Seen under = sheet_through(m, g, uv, instance, sharp, effect);
        radiance = under.radiance;
        absorbed = under.absorbed;
        scattered = under.scattered;
    } else if (material_solid(m)) {
        float3 exit;
        float3 direction = refract(-g.view, g.normal, 1.0 / m.ior);
        float3 outside = direction;
        float path = solid_exit(m, g, instance, outside, exit);
        absorbed = material_absorption(m, path);
        // Through a top that faces up the view entered at the height of the top.
        scattered = solid_scatter(m, instance, solid_scatters(m) ? solid_around() : float3(0.0), g.position, direction, path, g.normal.y > 0.7 ? g.position.y : SOLID_TOP_UNKNOWN);
        radiance = scene_refracted(exit, outside, depth, g.roughness, uv) * absorbed;
    } else {
        radiance = scene_through(uv, depth, g.roughness, sharp, opaque_depth(uv));
    }
    float3 passed = (1.0 - covered) + absorbed * through;
    float3 color = (own + scattered * through) * air.kept + behind + radiance * through + saturate(1.0 - passed) * air.sent;
    return layer_output(color, 1.0 - luminance(saturate(passed)), sheet && covered >= 0.5);
}
