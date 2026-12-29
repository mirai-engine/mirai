#include "native.slang"
//! per surface program blend glass
// The blends that let no light through, on each side of the glass layer and
// the water, and the glass past that layer (overflow). By itself this stage
// draws the additive and the unlit ones, which send their emission alone; lit
// (Translucent_Lit): it lights the others, with the sun from the view's levels
// and the local lights without shadows. It traces no ray.
// [earlydepthstencil] lets hardware reject fragments hidden behind the opaque
// depth buffer before running lighting or storage-buffer atomics.
// The target blends premultiplied: an additive surface gives its light with an
// alpha of 0, which leaves all that is behind it, and its coverage to the
// reactive target, where TAA keeps less of its history. The media of the view
// (media_grid.slang, fog) and then the air (aerial.slang) between the eye and
// the surface keep a share of its light and, where it covers, send their own:
// the scene behind holds those in front of it, as the opaque scene does. Behind
// the glass the media go from the nearest of it, as fog_apply lays those from
// the eye to it over it all later, and water from what the interval starts at.
// cost: counts the fragments by mesh and material (cost.slang), in the frame
// of a request alone.
//! constant cost MIRAI_COST
//! constant lit MIRAI_TRANSLUCENT_LIT
#define MIRAI_NO_SHADOW_RAYS
#define MIRAI_LIGHT_MAPS
#define SUN_SHADOW_SLOT SLOT_PASS5
#define MIRAI_TEXTURE_FEEDBACK
#define MIRAI_FORWARD_GRID
#define MIRAI_POINT_LISTS
#define MIRAI_LIGHTS_EACH
#include "raster.slang"
#include "glass.slang"
#include "light_lists.slang"
#include "aerial.slang"
#include "media_grid.slang"
#include <extension_hooks.slang>
#define COST_SLOT SLOT_PASS7
#include "cost.slang"

// sheet: the interval starts at the surface of the water.
struct Params_Block { uint light_budget; uint near_layer; uint far_layer; uint overflow; uint sheet; uint3 pad; Media_Grid media; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS0, 0)]] Texture2D<float4> near_layer_depth : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float4> far_layer_depth : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS3, 0)]] StructuredBuffer<uint4> light_grid : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);
[[vk::binding(SLOT_MEDIA, 0)]] Texture3D<float4> view_media : register(MIRAI_REGISTER(t, SLOT_MEDIA), space0);
[[vk::binding(SLOT_GLASS_DEPTH, 0)]] Texture2D<float4> glass_depth : register(MIRAI_REGISTER(t, SLOT_GLASS_DEPTH), space0);
#include "forward_grid.slang"

struct Stage_Output {
    [[vk::location(0)]] float4 out_color : SV_Target0;
    [[vk::location(1)]] float out_reactive : SV_Target1;
    [[vk::location(2)]] float4 out_composition : SV_Target2;
};

// The light the water between the start of the interval and a surface that covers scatters towards the
// eye. What lies behind holds that of its own whole way, but behind the sheet of the water, which adds
// it later over all: there the surface takes back what it hides.
float3 water_in_front(int2 p, float3 position, float depth, float near) {
    if (frame.media.counts.x == 0u) return float3(0.0);
    float3 eye = -to_eye(position);
    float path = eye_distance(position), stretch = path / max(depth, 1e-6);
    float3 origin = position - eye * path;
    float start = max(near * stretch, media_clear());
    float3 sent = medium_scattered(origin, eye, start, path);
    if (params.sheet == 0u) return sent;
    float raw = opaque_depth_at(g_depth, p);
    float end = depth_empty(raw) ? frame.camera_forward.w : depth_distance(raw);
    return sent - medium_scattered(origin, eye, start, end * stretch);
}

// The light a surface sends over what is behind it where it covers, through
// the media and the air in front of it: an additive surface hides nothing, so
// those in front of it send nothing more.
Stage_Output translucent_output(Material material, float3 color, float covered, Media_Between medium, Air_Between air) {
    Stage_Output output;
    bool additive = material.alpha_mode == ALPHA_ADDITIVE;
    color = color * medium.kept + (additive ? float3(0.0) : covered * medium.sent);
    color = color * air.kept + (additive ? float3(0.0) : covered * air.sent);
    output.out_color = float4(finite_or_zero(color), additive ? 0.0 : covered);
    output.out_reactive = additive ? covered : 0.0;
    output.out_composition = float4(output.out_color.a, 0.0, 0.0, output.out_color.a);
    return output;
}
[shader("fragment")]
[earlydepthstencil]
Stage_Output main(Raster_Input input, float4 pixel_position : SV_Position, bool front_facing : SV_IsFrontFace) {
    input = raster_facing(input, front_facing);
    int2 p = int2(pixel_position.xy);
    float depth = fragment_depth(input);
    float near = params.near_layer != 0u ? near_layer_depth.Load(int3(p, 0)).r : 0.0;
    if (params.near_layer != 0u && !behind_layer(depth, near)) discard;
    bool overflow = params.overflow != 0u;
    if (params.far_layer != 0u && !before_layer(depth, far_layer_depth.Load(int3(p, 0)).r, overflow)) discard;
    Instance inst = scene_instance(input.in_instance);
    Material material = material_row(input.in_material, inst.material_values);
    if (!fragment_forward(input, material, overflow)) discard;
    Air_Between air = air_between(pixel_position.xy * frame.inv_resolution, length(input.in_world - frame.camera_position.xyz));
    Media_Between medium = media_over(view_media, params.media, input.in_world,
        params.near_layer != 0u ? glass_depth.Load(int3(p, 0)).r : 0.0, near);
    if (!overflow && material.alpha_mode != ALPHA_ADDITIVE) medium.sent += water_in_front(p, input.in_world, depth, near);
    if (MIRAI_COST && !IsHelperLane()) {
        uint mesh = cost_instance_mesh(input.in_instance);
        cost_add(mesh, input.in_material, COST_TRANSLUCENT_FRAGMENTS, 1u);
    }
    // What sends its emission alone needs no PBR, lights, shadows or probes, nor a normal map without a program.
    bool emissive = !MIRAI_TRANSLUCENT_LIT || material.alpha_mode == ALPHA_ADDITIVE && !overflow || (material.layers & MATERIAL_LAYER_UNLIT) != 0u;
    if (!overflow && material.program_id == 0u && emissive) {
        float2 bias = float2(frame.texturing.x);
        float covered = saturate(material_base_color(material, input.in_uv, input.in_uv1, bias, input.in_color, false).a);
        if (!(covered > 0.0)) discard;
        float3 emissive = material.emission;
        if (material_has(material.textures[MATERIAL_MAP_EMISSION])) {
            emissive *= material_map_texel(material, MATERIAL_MAP_EMISSION, material.textures[MATERIAL_MAP_EMISSION], input.in_uv, input.in_uv1, bias, false).rgb;
        }
        return translucent_output(material, emission_render_units(emissive + input.in_emission, material.emission_mode == EMISSION_RELATIVE) * covered, covered, medium, air);
    }
    Fragment f = fragment_evaluate(input, material, inst, opaque_depth_at(g_depth, p));
    Glass g = fragment_glass(f, input.in_world);
    // A program may say it of this point alone.
    emissive = emissive || (f.values.layers.bits & MATERIAL_LAYER_UNLIT) != 0u;
    // As blend_lost of render/glass.odin leaves it out: what may give light of its own shows however small.
    if (!overflow && !emissive && material.program_id == 0u && !any(material.emission > 0.0) && !any(input.in_emission > 0.0))
        g.alpha *= 1.0 - box_small_faded(inst.bounds_min.xyz, inst.bounds_max.xyz, BLEND_SMALL);
    if (!overflow && !(g.alpha > 0.0)) discard;
    float3 color = emissive ? g.emission * saturate(g.alpha) : glass_light(g, glass_shading(f.material, g), overflow ? 0.08 : 0.0, params.light_budget);
    return translucent_output(material, color, overflow ? 0.0 : saturate(g.alpha), medium, air);
}
