// The exposure of the view as FSR 3.1 reads it, a 1x1 texture, and, when the
// history starts, its frame info as ffx_fsr3upscaler.cpp resets it.
#include "native.slang"
#include "scene.slang"
#include "custom_slots.slang"

struct Params {uint reset; uint3 pad;};
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(CUSTOM_SLOT_3, 0)]] [[vk::image_format("rg32f")]] RWTexture2D<float2> fsr_exposure : register(MIRAI_REGISTER(u, CUSTOM_SLOT_3), space0);
[[vk::binding(CUSTOM_SLOT_4, 0)]] [[vk::image_format("rgba32f")]] RWTexture2D<float4> frame_info : register(MIRAI_REGISTER(u, CUSTOM_SLOT_4), space0);

[shader("compute")]
[numthreads(1, 1, 1)]
void main() {
    // The frame already accounts for camera cuts, compensation and changes of light units.
    // FSR uses xyz of its kept frame info and preserves w through the luma pyramid.
    uint2 p = uint2(0, 0);
    float scale = light_scale();
    float4 info = params.reset != 0u ? float4(-1.0, 1e8, 0.0, scale) : frame_info[p];
    fsr_exposure[p] = float2(frame.exposure, info.w > 0.0 ? scale / info.w : 1.0);
    info.w = scale;
    frame_info[p] = info;
}
