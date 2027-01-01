#include "native.slang"
#include "scene.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1
[[vk::binding(SLOT_PASS0, 0)]] Texture2D<float4> planes : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> deepest : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> low : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS3, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> low_deep : register(MIRAI_REGISTER(u, SLOT_PASS3), space0);

// The centre of each destination texel is the mean of four source texels.
[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    uint width, height;
    low.GetDimensions(width, height);
    if (any(id.xy >= uint2(width, height))) return;
    float2 uv = (float2(id.xy) + 0.5) / float2(width, height);
    low[id.xy] = planes.SampleLevel(linear_sampler, uv, 0.0);
    low_deep[id.xy] = deepest.SampleLevel(linear_sampler, uv, 0.0);
}
