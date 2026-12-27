#include "native.slang"
//! per surface program glass
// The surface of the water at one point of each 2x2 pixels, for the pass that
// lights them (water_light.comp): the material as glass_layer.frag packs a
// layer, drawn at half the size. Its derivatives span the pixels a point
// stands for, so its lobes widen as much. The inside face, whose pixels read
// what it reflects themselves, leaves no point.
#define GLASS_LIGHT
#define GLASS_POINTS
#define MIRAI_WATER
#define MIRAI_NO_SHADOW_RAYS
#include "raster.slang"
#include "water_pass.slang"

struct Stage_Output {
    [[vk::location(0)]] uint4 surface : SV_Target0;
    [[vk::location(1)]] uint4 layers : SV_Target1;
    [[vk::location(2)]] float depth : SV_Target2;
};

[shader("fragment")]
Stage_Output main(Raster_Input input, float4 pixel_position : SV_Position, bool front_facing : SV_IsFrontFace) {
    Stage_Output output;
    input = raster_facing(input, front_facing);
    int2 p = min(int2(pixel_position.xy) * 2, int2(frame.resolution) - 1);
    bool leaving;
    if (!water_shows(input, p, pixel_position.z, leaving)) discard;
    output.surface = output.layers = uint4(0u);
    output.depth = 0.0;
    if (leaving) return output;
    Fragment f = fragment_evaluate(input, fragment_material(input), opaque_depth_at(g_depth, p));
    output.surface = glass_surface_pack(f.values, f.normal, f.values.layers.bits);
    output.layers = gbuffer_layers_pack(f.values.layers);
    output.depth = water_tagged(fragment_depth(input), water_surface_of(input.in_instance), false);
    return output;
}
