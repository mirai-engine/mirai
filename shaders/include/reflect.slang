// What a ray sees of the image of the frame before (scene_copy.comp): a copy of
// the lit opaque image in render units, with the linear depth of each pixel in
// alpha (0: nothing there), and that depth at half the resolution, which the
// ray is marched over across the image of its camera: where it goes behind what
// the image shows, between two of its steps, the place is refined, and it sees
// that pixel of the copy if it is behind it there by no more than a thickness
// that grows with the depth. After light.slang, whose quality says in how many steps.
#ifndef MIRAI_REFLECT_SLANG
#define MIRAI_REFLECT_SLANG
#include "scene.slang"

[[vk::binding(SLOT_PASS7, 0)]] Texture2D<float4> scene_copy : register(MIRAI_REGISTER(t, SLOT_PASS7), space0);
[[vk::binding(SLOT_PASS8, 0)]] Texture2D<float> scene_copy_depth : register(MIRAI_REGISTER(t, SLOT_PASS8), space0);

static const uint REFLECT_REFINE = 5u;
static const float REFLECT_REACH = 120.0; // metres a ray goes at most
static const float REFLECT_ROUGH = 0.2;   // the roughness past which a surface reflects what surrounds it alone

// The color the ray from world along d meets in the image of the camera whose
// clip space view_proj takes from its eye, and whose linear depth depth_plane
// gives; a the weight of it (0: it met nothing it can trust). Each sample is at
// the middle of its step.
float4 reflect_image(float3 world, float3 d, float4x4 view_proj, float3 eye, float4 depth_plane) {
    uint2 size, half_size;
    scene_copy.GetDimensions(size.x, size.y);
    scene_copy_depth.GetDimensions(half_size.x, half_size.y);
    uint steps = light.quality.y;
    if (steps == 0u || size.x < 2u || half_size.x < 2u) return float4(0.0);
    float near = 0.25;
    float depth0 = dot(depth_plane.xyz, world) + depth_plane.w;
    if (depth0 <= near) return float4(0.0);
    float reach = REFLECT_REACH;
    float toward = dot(depth_plane.xyz, d);
    if (depth0 + toward * reach < near) reach = (near - depth0) / toward;
    float3 end = world + d * reach;
    float depth1 = dot(depth_plane.xyz, end) + depth_plane.w;
    float4 c0 = mul(view_proj, float4(world - eye, 1.0)), c1 = mul(view_proj, float4(end - eye, 1.0));
    float2 s0 = c0.xy / c0.w * float2(0.5, -0.5) + 0.5, s1 = c1.xy / c1.w * float2(0.5, -0.5) + 0.5;
    float k0 = 1.0 / depth0, k1 = 1.0 / max(depth1, near);
    float before = 0.0;
    bool front = true; // it was before what the image shows at its last step
    for (uint i = 1u; i <= steps; i++) {
        float t = (float(i) - 0.5) / float(steps);
        float2 s = lerp(s0, s1, t);
        if (any(s < 0.0) || any(s >= 1.0)) break;
        float ray = 1.0 / lerp(k0, k1, t);
        float seen = scene_copy_depth.Load(int3(int2(s * float2(half_size)), 0));
        bool behind = seen > 0.0 && ray > seen;
        if (behind && (front || ray < seen + max(0.3, 0.04 * seen))) {
            float lo = before, hi = t;
            for (uint k = 0u; k < REFLECT_REFINE; k++) {
                float mid = 0.5 * (lo + hi);
                float at = scene_copy_depth.Load(int3(int2(lerp(s0, s1, mid) * float2(half_size)), 0));
                if (at > 0.0 && 1.0 / lerp(k0, k1, mid) > at) hi = mid; else lo = mid;
            }
            float2 hit = lerp(s0, s1, hi);
            float there = scene_copy_depth.Load(int3(int2(hit * float2(half_size)), 0));
            if (there <= 0.0 || 1.0 / lerp(k0, k1, hi) > there + max(0.3, 0.04 * there)) {
                front = false;
                before = t;
                continue;
            }
            float2 edge = min(hit, 1.0 - hit);
            float fade = saturate(min(edge.x, edge.y) * 12.0) * saturate((1.0 - hi) * 4.0);
            return float4(scene_copy.Load(int3(int2(hit * float2(size)), 0)).rgb, fade);
        }
        front = !behind;
        before = t;
    }
    return float4(0.0);
}
#endif
