//! mirai needs nested_views
//! variant fields FOG_FIELDS=1
#include "native.slang"
// The fog over the lit image (fog.fog_record): what lies behind it dimmed by
// what it lets through, and the light it turns towards the eye added, read
// from the grid and the slices past it at the depth of each pixel. What
// nothing was drawn on takes them all, to the end of the view. With glass in
// view it runs on each side of the nearest layer: behind it, over the opaque
// scene, the fog from the layer on, which the glass lets through; in front,
// over the lit glass, the fog from the eye to it.
#include "fog.slang"
#include "depth.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

[[vk::binding(SLOT_PASS0, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> image : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture3D<float4> seen : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float4> linear_depth : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS4, 0)]] Texture2D<float4> glass_depth : register(MIRAI_REGISTER(t, SLOT_PASS4), space0);
#ifdef FOG_FIELDS
[[vk::binding(SLOT_PASS3, 0)]] Texture3D<float4> medium_now : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);
[[vk::binding(SLOT_PASS5, 0)]] [[vk::image_format("r8")]] RWTexture2D<float> reactive : register(MIRAI_REGISTER(u, SLOT_PASS5), space0);

float field_depth_to(float2 uv, float depth) {
    float s = media_depth_slice(fog_grid(), min(depth, fog.distance));
    float z = max(s - 0.5, 0.5) / float(fog.grid.z);
    return medium_now.SampleLevel(linear_sampler, float3(uv, z), 0.0).z * saturate(s);
}

// The same additive coverage as a volume in Blend, for just this side of
// glass, without the extinction of static fog or the glass itself.
void field_coverage(int2 p, float2 uv, float near, float far) {
    if (near >= min(far, fog.distance)) return;
    float optical = field_depth_to(uv, far);
    if (near > 0.0) optical -= field_depth_to(uv, near);
    if (optical > 0.0) reactive[p] = saturate(reactive[p] + (1.0 - exp(-optical)));
}
#endif

// Of what an rgba16f image holds.
#define FOG_IMAGE_MOST 65000.0

groupshared uint fog_tile_clear;

// Whether every column the pixels of the group read between (media_seen:
// the four of a cubic B-spline around each) lets everything through to the
// end of the view and turns no light towards the eye: integration only adds
// light and takes away what is let through, so its last slice being
// (0, 0, 0, 1) means each slice is, and the fog would leave the image as it
// is. The whole group answers together.
bool fog_tile_empty(uint2 group, uint index) {
    if (index == 0u) fog_tile_clear = 1u;
    GroupMemoryBarrierWithGroupSync();
    float2 size = float2(fog.grid.xy);
    float2 first = (float2(group * uint2(MIRAI_GROUP_X, MIRAI_GROUP_Y)) + 0.5) * frame.inv_resolution;
    float2 last = (float2(group * uint2(MIRAI_GROUP_X, MIRAI_GROUP_Y) + uint2(MIRAI_GROUP_X - 1u, MIRAI_GROUP_Y - 1u)) + 0.5) * frame.inv_resolution;
    int2 low = clamp(int2(floor(first * size - 0.5)) - 1, int2(0), int2(fog.grid.xy) - 1);
    int2 high = clamp(int2(floor(last * size - 0.5)) + 2, int2(0), int2(fog.grid.xy) - 1);
    uint2 span = uint2(high - low) + 1u;
    int end = int(fog.grid.z + fog.far) - 1;
    for (uint i = index; i < span.x * span.y; i += MIRAI_GROUP_X * MIRAI_GROUP_Y) {
        float4 column = seen.Load(int4(low + int2(int(i % span.x), int(i / span.x)), end, 0));
        if (any(column.rgb != 0.0) || column.a != 1.0) fog_tile_clear = 0u;
    }
    GroupMemoryBarrierWithGroupSync();
    return fog_tile_clear != 0u;
}


[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID, uint3 group : SV_GroupID, uint index : SV_GroupIndex) {
    if (fog_tile_empty(group.xy, index)) return;
    int2 p = int2(id.xy);
    if (any(p >= int2(frame.resolution))) return;
    float2 uv = (float2(p) + 0.5) * frame.inv_resolution;
    float layer = fog.side != FOG_SIDE_ALL ? glass_depth.Load(int3(p, 0)).r : 0.0;
    float4 color = image[p];
    if (fog.side == FOG_SIDE_FRONT) {
        if (!(layer > 0.0)) return;
#ifdef FOG_FIELDS
        field_coverage(p, uv, 0.0, layer);
#endif
        float4 front = media_seen(seen, fog_grid(), uv, layer, false);
        image[p] = float4(color.rgb * front.a + front.rgb, color.a);
        return;
    }
    // What lies from the eye to the glass goes over it later.
    float depth = linear_depth.Load(int3(p, 0)).r;
#ifdef FOG_FIELDS
    field_coverage(p, uv, layer, depth_empty(depth) ? fog.distance : depth_distance(depth));
#endif
    float4 fog_seen = media_seen_from(seen, fog_grid(), uv, layer, depth_distance(depth), depth_empty(depth));
    image[p] = float4(min(color.rgb * fog_seen.a + fog_seen.rgb, FOG_IMAGE_MOST), color.a);
}
