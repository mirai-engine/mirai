#include "native.slang"
#include "common.slang"

// An upscaler with a single mask also receives composition in the reactive
// channel. The blend preserves coverage from additive light and distortion.
struct Params_Block { uint shadows; uint combine; uint2 pad; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS0, 0)]] Texture2D<float4> changed : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> composition : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);

[shader("fragment")]
float4 main(float4 at : SV_Position) : SV_Target0 {
    int3 p = int3(int2(at.xy), 0);
    float shadow = params.shadows != 0u ? changed.Load(p).r : 0.0;
    float coverage = params.combine != 0u ? composition.Load(p).r : 0.0;
    return float4(max(shadow, coverage));
}
