// The targets of the G-buffer a surface writes, from its evaluated material:
// resolve.frag once for each pixel of the visibility target, gbuffer.frag for
// each fragment an extension draws.
#ifndef MIRAI_GBUFFER_OUTPUT_SLANG
#define MIRAI_GBUFFER_OUTPUT_SLANG
#include "raster.slang"
#include "gbuffer.slang"

struct Stage_Output {
    [[vk::location(0)]] float4 g_image : SV_Target0;
    [[vk::location(1)]] float4 g_albedo : SV_Target1;
    [[vk::location(2)]] float2 g_normal : SV_Target2;
    [[vk::location(3)]] float4 g_surface : SV_Target3;
    [[vk::location(4)]] uint4 g_extra : SV_Target4;
    [[vk::location(5)]] float2 g_motion : SV_Target5;
    [[vk::location(6)]] float g_depth : SV_Target6;
};

// face: the normal of the triangle, towards the viewer.
Stage_Output gbuffer_output(Raster_Input input, Fragment f, float3 face) {
    Stage_Output output;
    float2 current = input.in_clip.xy / input.in_clip.w;
    float2 previous = input.in_prev_clip.xy / input.in_prev_clip.w;
    Material_Sample v = f.values;
    float3 base_color = saturate(v.base_color);
    output.g_image = float4(v.emission, 1.0);
    output.g_albedo = float4(base_color, v.metallic);
    output.g_normal = gbuffer_normal_pack(f.normal);
    output.g_surface = float4(v.roughness, v.occlusion, oct_encode(face) * 0.5 + 0.5);
    output.g_extra = gbuffer_extra_pack(base_color, v.metallic, v.f0, v.f90, v.emission_relative, v.layers);
    // Screen-space offset to the previous frame in UV units (y down).
    output.g_motion = (previous - current) * float2(0.5, -0.5);
    output.g_depth = dot(input.in_world - frame.camera_position.xyz, frame.camera_forward.xyz);
    return output;
}

// The pixels of a nested view keep their linear depth negative; its mask
// named them in the views target (pixel_view).
Stage_Output gbuffer_output_nested(Stage_Output output) {
    output.g_depth = -output.g_depth;
    return output;
}
#endif
