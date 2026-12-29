#include "native.slang"
// The interval of a pass between the water of a view and its glass layer, at
// each pixel (render/water.odin, Layer_Split): out_near, the glass or the water
// the pass is of, 0 where the glass is not on its side of the water; out_far,
// what is next behind it, 0 none, and the nearest of all.
#include "scene.slang"
#include "depth.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1
struct Params_Block { uint split; uint3 pad; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS0, 0)]] Texture2D<float4> layer_depth : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float4> water_depth : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS3, 0)]] [[vk::image_format("r32f")]] RWTexture2D<float> out_near : register(MIRAI_REGISTER(u, SLOT_PASS3), space0);
[[vk::binding(SLOT_PASS4, 0)]] [[vk::image_format("rg32f")]] RWTexture2D<float2> out_far : register(MIRAI_REGISTER(u, SLOT_PASS4), space0);
[[vk::binding(SLOT_PASS5, 0)]] Texture2D<float4> nearest_depth : register(MIRAI_REGISTER(t, SLOT_PASS5), space0);

// render.Layer_Split
static const uint SPLIT_NEAREST = 0u;
static const uint SPLIT_UNDER = 1u;
static const uint SPLIT_OVER = 2u;

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    int2 p = int2(id.xy);
    if (any(p >= int2(frame.resolution))) return;
    int3 at = int3(p, 0);
    float layer = layer_depth.Load(at).r;
    float water = water_depth.Load(at).r;
    if (params.split == SPLIT_NEAREST) {
        out_near[p] = layer > 0.0 && water > 0.0 ? min(layer, water) : max(layer, water);
        return;
    }
    bool under = behind_layer(layer, water);
    float near = water, far = under ? layer : 0.0; // of the water
    if (params.split == SPLIT_OVER) {
        near = under ? 0.0 : layer;
        far = water;
    } else if (params.split == SPLIT_UNDER) {
        near = far;
        far = 0.0;
    }
    out_near[p] = near;
    out_far[p] = float2(far, nearest_depth.Load(at).r);
}
