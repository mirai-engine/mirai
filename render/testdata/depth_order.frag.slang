#include "native.slang"
#include "scene.slang"
// A color over the whole view at a depth given, for the order of what a pass
// of Blend draws.
struct Params_Block { float4 color; float depth; float3 pad; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);

struct Stage_Output {
    [[vk::location(0)]] float4 color : SV_Target0;
    [[vk::location(1)]] float4 coverage : SV_Target1;
    float depth : SV_Depth;
};

[shader("fragment")]
Stage_Output main() {
    Stage_Output output;
    output.color = params.color;
    output.coverage = float4(params.color.a, 0.0, 0.0, 0.0);
    output.depth = params.depth;
    return output;
}
