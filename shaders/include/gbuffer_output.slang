// The targets of the G-buffer a surface writes, from its evaluated material:
// vis_resolve.frag once per pixel of the visibility target, gbuffer.frag for
// each fragment an extension draws.
#ifndef MIRAI_GBUFFER_OUTPUT_SLANG
#define MIRAI_GBUFFER_OUTPUT_SLANG
#include "raster.slang"
#include "gbuffer.slang"

struct Stage_Output {
    [[vk::location(0)]] float4 g_albedo : SV_Target0;
    [[vk::location(1)]] float4 g_normal : SV_Target1;
    [[vk::location(2)]] float4 g_emission : SV_Target2;
    [[vk::location(3)]] float2 g_motion : SV_Target3;
    [[vk::location(4)]] float g_depth : SV_Target4;
#ifndef MIRAI_GBUFFER_PLAIN
    [[vk::location(5)]] float4 g_specular : SV_Target5;
#endif
#if defined(MIRAI_GBUFFER_LAYERS) && !defined(MIRAI_SPARSE_LAYERS)
    [[vk::location(6)]] uint4 g_layers : SV_Target6;
#endif
#ifdef MIRAI_INSTANCE_IDS
    // The instance index that drew the pixel, + 1: 0 for a surface of the Gbuffer stage of an
    // extension. An instance of a batch writes its index past those of the scene
    // (scene.slang). It goes after the last target of the variant.
#if defined(MIRAI_GBUFFER_LAYERS) && !defined(MIRAI_SPARSE_LAYERS)
    [[vk::location(7)]] uint g_instance : SV_Target7;
#elif defined(MIRAI_GBUFFER_PLAIN)
    [[vk::location(5)]] uint g_instance : SV_Target5;
#else
    [[vk::location(6)]] uint g_instance : SV_Target6;
#endif
#endif
};

Stage_Output gbuffer_output(Raster_Input input, Fragment f) {
    Stage_Output output;
    float2 current = input.in_clip.xy / input.in_clip.w;
    float2 previous = input.in_prev_clip.xy / input.in_prev_clip.w;
    Material_Layers layers = f.values.layers;
    // material_specular gives f90 = metallic where the dielectric reflects nothing.
    uint bits = (layers.bits & MATERIAL_LAYER_UNLIT) | (f.values.emission_relative ? GBUFFER_EMISSION_RELATIVE : 0u) |
        (f.values.f90 <= f.values.metallic ? GBUFFER_SPECULAR_NONE : 0u);
#ifdef MIRAI_GBUFFER_LAYERS
    bits |= layers.bits;
#ifndef MIRAI_SPARSE_LAYERS
    output.g_layers = gbuffer_layers_pack(layers);
#endif
#endif
#ifndef MIRAI_GBUFFER_PLAIN
    output.g_specular = specular_pack(f.values.f0, f.values.f90);
#ifndef MIRAI_GBUFFER_LAYERS
    // Without the layers target a diffuse transmission is the one layer in
    // sight, and its surface reflects what its albedo and metallic give or
    // nothing (GBUFFER_SPECULAR_NONE, render.instance_alpha): it takes the
    // place of the reflectance.
    if ((layers.bits & MATERIAL_LAYER_DIFFUSE_TRANSMISSION) != 0u) {
        bits |= MATERIAL_LAYER_DIFFUSE_TRANSMISSION | GBUFFER_TRANSMISSION_THIN;
        output.g_specular = gbuffer_thin_pack(layers);
    }
#endif
#endif
    output.g_albedo = float4(clamp(f.values.base_color, 0.0, 1.0), f.values.metallic);
    output.g_normal = gbuffer_normal_pack(f.normal, f.values.roughness, bits);
    output.g_emission = float4(f.values.emission, f.values.occlusion);
    // Screen-space offset to the previous frame in UV units (y down).
    output.g_motion = (previous - current) * float2(0.5, -0.5);
    output.g_depth = dot(input.in_world - frame.camera_position.xyz, frame.camera_forward.xyz);
#ifdef MIRAI_INSTANCE_IDS
    output.g_instance = input.in_instance == INVALID ? 0u : input.in_instance + 1u;
#endif
    return output;
}

// The pixels of a nested view keep their linear depth negative; its mask
// named them in the views target (pixel_view).
Stage_Output gbuffer_output_nested(Stage_Output output) {
    output.g_depth = -output.g_depth;
    return output;
}
#endif
