#include "native.slang"
// A sun pattern for a test of the plugin (gpu_test.odin): each layer one value across it, for the shafts
// to read as they read the caustics of the water.
#include "scene.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

struct Fill_Params {
    float4 low;  // the values of layers 0 to 3
    float4 more; // x that of layer 4
    uint texels; // across a layer
    uint3 pad;
};
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Fill_Params> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS0, 0)]] [[vk::image_format("r16f")]] RWTexture2DArray<float> pattern : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    if (any(id.xy >= params.texels) || id.z >= 5u) return;
    pattern[id] = id.z < 4u ? params.low[id.z] : params.more.x;
}
