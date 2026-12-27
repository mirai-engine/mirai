#include "native.slang"
//! per surface program glass
// One layer of glass and lit blends, which let nothing through but where they
// do not cover, for the pass that lights them once per pixel: the nearest one in front of the opaque scene, or the nearest one
// behind the layer before it. The nearest one can also be a back face of the
// solid the camera may be in (params.medium): with nothing of it nearer, the
// camera is inside it and the view leaves it there (GBUFFER_GLASS_EXIT).
// layers: with the layers of its material in a target of their own
// (gbuffer_layers_pack), while some blended instance of the scene has them;
// the others keep only the unlit bit.
//! variant layers MIRAI_GLASS_LAYERS=1
#ifndef MIRAI_GLASS_LAYERS
#define MIRAI_MATERIAL_NO_LAYERS true
#endif
// It reports the levels it samples of each texture (texture_feedback in scene.slang).
#define MIRAI_TEXTURE_FEEDBACK
#include "raster.slang"
#include "gbuffer.slang"
#include "display.slang"
#include "depth.slang"
#include "solid_cuts.slang"

struct Params_Block { uint peeled; uint medium; uint can_exit; uint pad; Solid_Cuts cuts; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS0, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> nearer_depth : register(MIRAI_REGISTER(t, SLOT_PASS1), space0); // the layer before this one
[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float4> opaque_z : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);

struct Stage_Output {
    [[vk::location(0)]] uint4 out_surface : SV_Target0;
    [[vk::location(1)]] uint4 out_meta : SV_Target1;
    [[vk::location(2)]] float out_depth : SV_Target2;
#ifdef MIRAI_GLASS_LAYERS
    [[vk::location(3)]] uint4 out_layers : SV_Target3;
#endif
};

uint glass_color_pack(float3 color, float weight) {
    return packUnorm4x8(float4(linear_to_srgb(saturate(color)), saturate(weight)));
}

[shader("fragment")]
Stage_Output main(Raster_Input input, float4 pixel_position : SV_Position, bool front_facing : SV_IsFrontFace) {
    Stage_Output output;
    input = raster_facing(input, front_facing);
    int2 p = int2(pixel_position.xy);
    // Strict reverse-Z against the original D32 before material feedback.
    // The private depth attachment selects the nearest survivor of this peel.
    if (!(pixel_position.z > opaque_z.Load(int3(p, 0)).r)) discard;
    float depth = fragment_depth(input);
    float opaque = opaque_depth_at(g_depth, p);
    if (behind_layer(depth, depth_distance(opaque))) discard;
    if (params.peeled != 0u && !behind_layer(depth, nearer_depth.Load(int3(p, 0)).r)) discard;
    uint bits = 0u;
    Material m = fragment_material(input);
    if (!material_layered(m)) discard;
    if (input.in_instance + 1u == params.medium && solid_cut_contains(params.cuts, input.in_world)) discard;
    if (!fragment_blended(input, m)) {
        if (input.in_instance + 1u != params.medium || m.alpha_mode != ALPHA_BLEND || !material_solid(m)) discard;
        if (params.can_exit == 0u) discard;
        if (params.peeled != 0u && params.cuts.count == 0u) discard;
        bits = GBUFFER_GLASS_EXIT;
    }
    Fragment f = fragment_evaluate(input, m, opaque);
    bits |= f.values.layers.bits;
    // A thin smooth pane shows its own pixel, with nothing displaced or blurred.
    uint roughness = gbuffer_unorm(f.values.roughness, 10u);
    if (material_solid(m) || (m.transmission > 0.0 && float(roughness) / 1023.0 > MIRROR_ROUGHNESS))
        bits |= GBUFFER_GLASS_THROUGH;
    if (material_solid(m) &&
        (meshes[instance_mesh(instances[input.in_instance])].flags & MESH_FLAG_CLOSED) == 0u)
        bits |= GBUFFER_GLASS_SHEET;
#ifdef MIRAI_GLASS_LAYERS
    output.out_layers = gbuffer_layers_pack(f.values.layers);
#endif
    // The point pass can test roughness and flags without reading the metadata.
    output.out_surface = uint4(
        glass_color_pack(f.values.base_color, f.values.metallic),
        glass_color_pack(f.values.f0, f.values.f90),
        packSnorm2x16(oct_encode(f.normal)),
        roughness | (gbuffer_unorm(f.values.alpha, 10u) << 10u)
            | (bits << 20u));
    float3 emission = clamp(f.values.emission, 0.0, 65504.0);
    // The target drops the emission while nothing in sight emits. The last
    // word then reads 1, so blue takes its upper half.
    output.out_meta = uint4(input.in_material, input.in_instance,
        half_nearest(emission.r) | (half_nearest(emission.g) << 16u), half_nearest(emission.b) << 16u);
    output.out_depth = depth;
    return output;
}
