#include "native.slang"
// A copy of the lit opaque image of a view, with the linear depth of each pixel
// in alpha (0: nothing there), for the reflections of the next frame
// (reflect.slang).
#include "scene.slang"
#include "depth.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

[[vk::binding(SLOT_PASS0, 0)]] Texture2D<float4> image : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> copy_color : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);
// The linear depth at half the resolution: that of the first pixel of each 2x2.
[[vk::binding(SLOT_PASS3, 0)]] [[vk::image_format("r16f")]] RWTexture2D<float> copy_depth : register(MIRAI_REGISTER(u, SLOT_PASS3), space0);

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    if (any(id.xy >= uint2(frame.resolution))) return;
    float depth = g_depth.Load(int3(int2(id.xy), 0)).r;
    float seen = depth_empty(depth) || depth_nested(depth) ? 0.0 : min(depth_distance(depth), 6e4);
    copy_color[id.xy] = float4(image.Load(int3(int2(id.xy), 0)).rgb, seen);
    if (all((id.xy & 1u) == 0u)) copy_depth[id.xy / 2u] = seen;
}
