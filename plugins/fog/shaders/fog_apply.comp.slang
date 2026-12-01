//! mirai needs nested_views
#include "native.slang"
// The fog over the lit image (fog.fog_record): each pixel takes what the fog
// from the eye to its depth turns toward it and lets through, and the sky all of
// it. With something that blends in view it runs on each side of its nearest
// surface: behind it, over the opaque scene, the fog from the surface on, which
// it lets through; in front, where it is, the fog from the eye to it, and
// elsewhere all of it.
#include "fog.slang"
#include "medium.slang"
#include "depth.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

[[vk::binding(SLOT_PASS0, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> image : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> linear_depth : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float4> glass_depth : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);

// Of what an rgba16f image holds.
#define FOG_IMAGE_MOST 65000.0

float4 fog_to(float2 uv, float depth) { return medium_before(float4(fog.reach.xy, float(fog.cells.z), 0.0), uv, depth); }

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    int2 p = int2(id.xy);
    if (any(p >= int2(frame.resolution))) return;
    float2 uv = (float2(p) + 0.5) * frame.inv_resolution;
    float layer = fog.side != FOG_SIDE_ALL ? glass_depth.Load(int3(p, 0)).r : 0.0;
    if (fog.side == FOG_SIDE_BEHIND && !(layer > 0.0)) return;
    float held = linear_depth.Load(int3(p, 0)).r;
    float depth = depth_empty(held) ? fog.reach.y : depth_distance(held);
    float4 color = image[p];
    float4 seen = fog_to(uv, fog.side == FOG_SIDE_FRONT && layer > 0.0 ? layer : depth);
    if (fog.side == FOG_SIDE_BEHIND) {
        float4 before = fog_to(uv, layer);
        seen = float4(max(seen.rgb - before.rgb, float3(0.0)), seen.a) / max(before.a, 1e-4);
    }
    image[p] = float4(min(color.rgb * seen.a + seen.rgb, FOG_IMAGE_MOST), color.a);
}
