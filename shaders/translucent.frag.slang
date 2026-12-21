#include "native.slang"
//! per surface program blend glass
// The blends the glass layers do not draw, in front of and between them, and
// what of those they draw lies past them (overflow). The layers draw the lit
// blends, so this stage draws the additive ones, which send their emission
// alone; lit (Glass_Overflow): it lights what lies past the layers, with the
// sun from the view's levels and the local lights without shadows. It traces
// no ray.
// [earlydepthstencil] lets hardware reject fragments hidden behind the opaque
// depth buffer before running lighting or storage-buffer atomics.
// The target blends premultiplied: an additive surface gives its light with an
// alpha of 0, which leaves all that is behind it, and its coverage to the
// reactive target, where TAA keeps less of its history. The media of the view
// (media_grid.slang, fog) and then the air (aerial.slang) between the eye and
// the surface keep a share of its light and, where it covers, send their own:
// the scene behind holds those in front of it, as the opaque scene does. Behind
// the glass the media go from its nearest layer, as fog_apply lays those from
// the eye to it over it all later.
// cost: counts the fragments by mesh and material (cost.slang), in the frame
// of a request alone.
//! constant cost MIRAI_COST
//! constant lit MIRAI_TRANSLUCENT_LIT
#define MIRAI_NO_SHADOW_RAYS
#define MIRAI_LIGHT_MAPS
#define SUN_SHADOW_SLOT SLOT_PASS5
#define MIRAI_TEXTURE_FEEDBACK
#define MIRAI_FORWARD_BLEND
#define MIRAI_POINT_LISTS
#include "raster.slang"
#include "glass.slang"
#include "light_lists.slang"
#include "aerial.slang"
#include "media_grid.slang"
#include <extension_hooks.slang>
#define COST_SLOT SLOT_PASS7
#include "cost.slang"

struct Params_Block { uint light_budget; uint near_layer; uint far_layer; uint overflow; Media_Grid media; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS0, 0)]] Texture2D<float4> near_layer_depth : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float4> far_layer_depth : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS3, 0)]] StructuredBuffer<uint4> light_grid : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);
[[vk::binding(SLOT_MEDIA, 0)]] Texture3D<float4> view_media : register(MIRAI_REGISTER(t, SLOT_MEDIA), space0);
[[vk::binding(SLOT_GLASS_DEPTH, 0)]] Texture2D<float4> glass_depth : register(MIRAI_REGISTER(t, SLOT_GLASS_DEPTH), space0);
#include "direct_grid.slang"

// Shadowed lights of a forward blend point: brightest up to min(budget, TRANSLUCENT_LIGHTS)
// from the world light_grid cell, capped at DIRECT_FEW cell entries so coarse cells never
// trigger an unbounded per-fragment scan.
#define TRANSLUCENT_LIGHTS 8u
static uint given_lights[TRANSLUCENT_LIGHTS];

uint point_light_cut(float3 position, float3 normal, uint budget, uint share) {
    budget = min(budget, TRANSLUCENT_LIGHTS);
    if (budget == 0u || frame.light_cells.w == 0u) return 0u;
    uint4 row = direct_cell(position);
    uint total = row.y + row.z;
    if (total == 0u) return 0u;
    uint limit = min(total, DIRECT_FEW);
    // When a coarse cell exceeds DIRECT_FEW entries, scan the edged `apart`
    // lights (at row.x + row.y .. row.x + row.y + row.z) before the table so
    // directional spots/rects crossing the cell are never dropped.
    uint apart = total > DIRECT_FEW ? min(row.z, limit) : 0u;
    float weights[TRANSLUCENT_LIGHTS];
    uint count = 0u;
    float worst = FLT_MAX;
    uint worst_at = 0u;
    [loop]
    for (uint i = 0u; i < limit; i++) {
        uint slot = i < apart ? (row.y + i) : (i - apart);
        uint light = light_grid[row.x + slot].x;
        float w = light_weight(light_grid[frame.light_cells.w + LIGHT_WEIGHT_ROWS * light],
            light_grid[frame.light_cells.w + LIGHT_WEIGHT_ROWS * light + 1u], position, normal);
        if (!(w > 0.0)) continue;
        if (count < budget) {
            given_lights[count] = light;
            weights[count] = w;
            if (w < worst) { worst = w; worst_at = count; }
            count++;
        } else if (w > worst) {
            given_lights[worst_at] = light;
            weights[worst_at] = w;
            worst = weights[0];
            worst_at = 0u;
            [loop]
            for (uint j = 1u; j < count; j++) {
                if (weights[j] < worst) { worst = weights[j]; worst_at = j; }
            }
        }
    }
    return count;
}

uint point_light_item(uint i) {
    return given_lights[i];
}

struct Stage_Output {
    [[vk::location(0)]] float4 out_color : SV_Target0;
    [[vk::location(1)]] float out_reactive : SV_Target1;
    [[vk::location(2)]] float4 out_composition : SV_Target2;
};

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
    if (params.near_layer != 0u && !behind_layer(depth, near_layer_depth.Load(int3(p, 0)).r)) discard;
    if (params.far_layer != 0u && behind_layer(depth, far_layer_depth.Load(int3(p, 0)).r)) discard;
    bool overflow = params.overflow != 0u;
    Instance inst = scene_instance(input.in_instance);
    Material material = material_row(input.in_material, inst.material_values);
    if (!fragment_forward(input, material, overflow)) discard;
    Air_Between air = air_between(pixel_position.xy * frame.inv_resolution, length(input.in_world - frame.camera_position.xyz));
    Media_Between medium = media_over(view_media, params.media, input.in_world,
        params.near_layer != 0u ? glass_depth.Load(int3(p, 0)).r : 0.0);
    if (MIRAI_COST && !IsHelperLane()) {
        uint mesh = cost_instance_mesh(input.in_instance);
        cost_add(mesh, input.in_material, COST_TRANSLUCENT_FRAGMENTS, 1u);
    }
    // Unlit non-program forward blends need no normal map, PBR, lights, shadows or probes.
    bool emissive = !MIRAI_TRANSLUCENT_LIT;
    if (!overflow && material.program_id == 0u && (emissive || (material.layers & MATERIAL_LAYER_UNLIT) != 0u)) {
        float2 bias = float2(frame.texturing.x);
        float covered = saturate(material_base_color(material, input.in_uv, input.in_uv1, bias, input.in_color, false).a);
        if (!(covered > 0.0)) discard;
        float3 emissive = material.emission;
        if (material_has(material.textures[MATERIAL_MAP_EMISSION])) {
            emissive *= material_map_texel(material, MATERIAL_MAP_EMISSION, material.textures[MATERIAL_MAP_EMISSION], input.in_uv, input.in_uv1, bias, false).rgb;
        }
        return translucent_output(material, emission_render_units(emissive + input.in_emission, material.emission_mode == EMISSION_RELATIVE) * covered, covered, medium, air);
    }
    Fragment f = fragment_evaluate(input, material, inst, g_depth.Load(int3(p, 0)).r);
    Glass g = fragment_glass(f, input.in_world);
    if (!overflow && !(g.alpha > 0.0)) discard;
    float3 color = emissive ? g.emission * saturate(g.alpha) : glass_light(g, glass_shading(f.material, g), overflow ? 0.08 : 0.0, params.light_budget);
    return translucent_output(material, color, overflow ? 0.0 : saturate(g.alpha), medium, air);
}
