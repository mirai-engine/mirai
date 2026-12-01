#include "native.slang"
// How far along the view the nearest surface that blends over it is, of those
// nothing opaque hides (render/blend.odin).
#include "raster.slang"

[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);

struct Stage_Output { [[vk::location(0)]] float out_depth : SV_Target0; };

[shader("fragment")]
Stage_Output main(Raster_Input input, float4 pixel : SV_Position, bool front_facing : SV_IsFrontFace) {
    input = raster_facing(input, front_facing);
    if (raster_back(input) && (fragment_material(input).two_sided & 1u) == 0u) discard;
    float behind = g_depth.Load(int3(int2(pixel.xy), 0)).r;
    if (!depth_empty(behind) && fragment_depth(input) > depth_distance(behind)) discard;
    Stage_Output output;
    output.out_depth = fragment_depth(input);
    return output;
}
