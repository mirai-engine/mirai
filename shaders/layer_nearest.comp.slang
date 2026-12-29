#include "native.slang"
// The nearest of the two layers of a view with water and glass: the glass
// layer holds only what is in front of the water (layer_pass.slang).
#include "scene.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1
[[vk::binding(SLOT_PASS0, 0)]] Texture2D<float4> glass_layer : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> water_layer : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] [[vk::image_format("r32f")]] RWTexture2D<float> out_nearest : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    if (any(id.xy >= uint2(frame.resolution))) return;
    float glass = glass_layer.Load(int3(int2(id.xy), 0)).r;
    out_nearest[id.xy] = glass > 0.0 ? glass : water_layer.Load(int3(int2(id.xy), 0)).r;
}
