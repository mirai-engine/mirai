#include "native.slang"
// Meter scene luminance before temporal resolve. Alpha holds the opaque
// gray-card correction from metered_color. The grid puts about EXPOSURE_SAMPLES
// into log2 bins in shared memory before updating the view histogram.
// The sky is not lit: its pixels count apart (EXPOSURE_SKY of the histogram),
// and exposure_adapt.comp takes each of them as the card under the open sky
// and sun. A backdrop (Sky.use_background) is not what the camera sees; the
// sky of a parallel projection is one direction in every pixel, and how many
// of them there are follows the framing, not the light; a pixel that shows
// nothing, or no finite value, says nothing of the light: none of them is
// counted. The adaptation pass limits the influence of bright highlights.
#include "scene.slang"
#include "exposure.slang"
#include "depth.slang"
#define MIRAI_GROUP_X 16
#define MIRAI_GROUP_Y 16
#define MIRAI_GROUP_Z 1

struct Params_Block { float light_scale; float step; uint2 grid; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS0, 0)]] Texture2D<float4> image : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS1, 0)]] RWStructuredBuffer<uint> histogram : register(MIRAI_REGISTER(u, SLOT_PASS1), space0);

groupshared uint counts[EXPOSURE_BINS + 1u];

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 dispatch_id : SV_DispatchThreadID, uint index : SV_GroupIndex) {
    if (index <= EXPOSURE_SKY) counts[index] = 0u;
    GroupMemoryBarrierWithGroupSync();
    int2 p = int2((float2(dispatch_id.xy) + 0.5) * params.step);
    float nits = 0.0;
    if (all(dispatch_id.xy < params.grid) && all(p < int2(frame.resolution))) {
        bool sky = depth_empty(g_depth.Load(int3(p, 0)).r);
        if (sky && frame.background.w <= 0.5 && frame.eye.w > 0.5) InterlockedAdd(counts[EXPOSURE_SKY], 1u);
        if (!sky) {
            float4 hdr = image.Load(int3(p, 0));
            nits = luminance(max(hdr.rgb, 0.0)) * hdr.a / params.light_scale;
        }
    }
    if (nits > 0.0 && is_finite(nits)) InterlockedAdd(counts[exposure_bin(nits)], 1u);
    GroupMemoryBarrierWithGroupSync();
    if (index <= EXPOSURE_SKY && counts[index] != 0u) InterlockedAdd(histogram[index], counts[index]);
}
