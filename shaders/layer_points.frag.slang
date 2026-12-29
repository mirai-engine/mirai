#include "native.slang"
//! per surface program glass
// The surface of a layer at one point of each 2x2 pixels, for the pass that
// lights them (layer_light.comp), drawn at half the size. Its derivatives span
// the pixels a point stands for, so its lobes widen as much. The inside face,
// whose pixels read what it reflects themselves, leaves no point.
#define GLASS_LIGHT
#define GLASS_POINTS
#define MIRAI_NO_SHADOW_RAYS
#include "raster.slang"
#include "layer_pass.slang"

// Base color and metallic, F0 and F90, normal, then roughness and the bits of its layers.
struct Stage_Output {
    [[vk::location(0)]] uint4 surface : SV_Target0;
    [[vk::location(1)]] uint4 layers : SV_Target1;
    [[vk::location(2)]] float depth : SV_Target2;
    [[vk::location(3)]] uint2 ids : SV_Target3; // the row and the instance
};
uint color_pack(float3 color, float weight) { return packUnorm4x8(float4(linear_to_srgb(saturate(color)), saturate(weight))); }

[shader("fragment")]
Stage_Output main(Raster_Input input, float4 pixel_position : SV_Position, bool front_facing : SV_IsFrontFace) {
    Stage_Output output = (Stage_Output)0;
    input = raster_facing(input, front_facing);
    int2 p = min(int2(pixel_position.xy) * 2, int2(frame.resolution) - 1);
    Material m = fragment_material(input);
    bool leaving;
    if (!layer_shows(input, m, p, pixel_position.z, leaving)) discard;
    if (leaving) return output;
    Fragment f = fragment_evaluate(input, m, opaque_depth_at(g_depth, p));
    output.surface = uint4(color_pack(f.values.base_color, f.values.metallic), color_pack(f.values.f0, f.values.f90),
        packSnorm2x16(oct_encode(f.normal)), gbuffer_unorm(f.values.roughness, 10u) | (f.values.layers.bits << 20u));
    output.layers = gbuffer_layers_pack(f.values.layers);
    output.depth = fragment_depth(input);
    output.ids = uint2(input.in_material, input.in_instance);
    return output;
}
