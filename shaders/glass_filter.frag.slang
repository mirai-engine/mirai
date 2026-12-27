#include "native.slang"
//! per surface program glass
// What a blended surface behind the per-pixel glass layers leaves of the
// scene behind it, multiplied into the color target; translucent.frag then
// adds the light of the surface. It adds nothing to the reactive target of
// the pass.
#include "raster.slang"
#include "glass.slang"

[[vk::binding(SLOT_PASS0, 0)]] Texture2D<float4> last_layer_depth : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
// The water those in front of it end at (translucent.frag).
struct Params_Block { uint light_budget; uint near_layer; uint far_layer; uint overflow; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float4> far_layer_depth : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);

struct Stage_Output {
    [[vk::location(0)]] float4 out_filter : SV_Target0;
    [[vk::location(1)]] float out_reactive : SV_Target1;
    [[vk::location(2)]] float4 out_composition : SV_Target2;
};
[shader("fragment")]
Stage_Output main(Raster_Input input, float4 pixel_position : SV_Position, bool front_facing : SV_IsFrontFace) {
    Stage_Output output;
    input = raster_facing(input, front_facing);
    int2 p = int2(pixel_position.xy);
    float opaque = opaque_depth_at(g_depth, p);
    if (!behind_layer(fragment_depth(input), last_layer_depth.Load(int3(p, 0)).r)
        || params.far_layer != 0u && behind_layer(fragment_depth(input), far_layer_depth.Load(int3(p, 0)).r)
        || !fragment_forward(input, fragment_material(input), opaque, true)) discard;
    Fragment f = fragment_evaluate(input, opaque);
    output.out_filter = float4(glass_filter(f.material, fragment_glass(f, input.in_world)), 1.0);
    output.out_reactive = 0.0;
    float covered = 1.0 - luminance(saturate(output.out_filter.rgb));
    output.out_composition = float4(covered, 0.0, 0.0, covered);
    return output;
}
