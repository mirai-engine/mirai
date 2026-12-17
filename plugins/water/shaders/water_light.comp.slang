#include "native.slang"
// The light of what is under the water (water.under_record), at each pixel
// in a fluid, under its surface: its direct light by what the water lets
// through of a beam on its way down from the surface (along the sun under the
// water; without it, straight up), changed by the caustic pattern where the
// light of the sun that reaches it crossed the surface; the rest of its light
// by what the water lets through of diffuse light; and the light of the sun
// the water scattered on the way, which comes down around the beam and
// lights what is in its shadow too. Before the fog.
#define WATER_STAGE
#include "scene.slang"
#include "water.slang"
#include "depth.slang"
#include "water_ripple_light.slang"
#include "fog_pattern.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

[[vk::binding(SLOT_PASS0, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> image : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2DArray<float> pattern : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float4> linear_depth : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS3, 0)]] Texture2D<float4> direct : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);
[[vk::binding(SLOT_PASS5, 0)]] Texture2D<float4> albedo : register(MIRAI_REGISTER(t, SLOT_PASS5), space0);
[[vk::binding(SLOT_PASS7, 0)]] Texture2D<float4> emission : register(MIRAI_REGISTER(t, SLOT_PASS7), space0);
// The pattern of a plane at a point in texels, repeating, between its four nearest.
float pattern_at(float2 texel, uint plane) {
    float2 at = texel - 0.5;
    int2 base = int2(floor(at));
    float2 f = at - floor(at);
    int n = int(water.texels);
    float a = pattern.Load(int4(((base % n) + n) % n, int(plane), 0));
    float b = pattern.Load(int4((((base + int2(1, 0)) % n) + n) % n, int(plane), 0));
    float c = pattern.Load(int4((((base + int2(0, 1)) % n) + n) % n, int(plane), 0));
    float d = pattern.Load(int4((((base + int2(1, 1)) % n) + n) % n, int(plane), 0));
    return lerp(lerp(a, b, f.x), lerp(c, d, f.x), f.y);
}

// A second reading of the pattern turned against the first, chosen in patches (WATER_CAUSTIC_TURNS, in
// water_ripple_light.slang; fog_pattern.slang, which the shafts read it by too).
float pattern_varied(float2 crossed, uint plane) {
    // Of a spectral ocean: one repeat of its cascade, where that cascade is (its origin in repeats), as drawn.
    if (water.caustic_body >= 0) {
        float4 cascade = bodies[water.caustic_body].waves[water.caustic_cascade];
        return pattern_at((cascade.yz + crossed / water.caustic_side) * float(water.texels), plane);
    }
    float2 place = crossed + origin_wrap(frame.origin.xyz, float3(WATER_DETAIL_SIZE * WATER_CAUSTIC_TURNS)).xz;
    float2 texel = place / WATER_DETAIL_SIZE * float(water.texels);
    float a = pattern_at(texel, plane);
    float b = pattern_at(sun_pattern_turn(texel), plane);
    float2 turns = (crossed + origin_wrap(frame.origin.xyz, float3(WATER_CAUSTIC_PATCHES)).xz) / WATER_CAUSTIC_PATCHES;
    return lerp(a, b, sun_pattern_choice(turns));
}

// The pattern at a depth under the surface: between the planes around it, by the logarithm of the depth (the
// planes are twice as deep each); over the first, from 1 at the surface, which gathers nothing yet; under
// the last, the last.
float pattern_deep(float2 crossed, float under) {
    float first = WATER_CAUSTIC_DEPTHS[0];
    if (under <= first) return lerp(1.0, pattern_varied(crossed, 0u), saturate(under / first));
    float at = min(log2(under / first), float(WATER_CAUSTIC_PLANES - 1u));
    uint low = min(uint(at), WATER_CAUSTIC_PLANES - 2u);
    return lerp(pattern_varied(crossed, low), pattern_varied(crossed, low + 1u), saturate(at - float(low)));
}

// Of the light of the sun that meets the surface where its normal is `normal`, the share it lets in: 1 - R,
// R the Fresnel reflectance of the sun's angle to it from air into the water (Tessendorf eq. 61-62). Here, not
// in water.slang, which surface programs include before brdf.slang.
float water_sun_entering(float ior, float3 normal) {
    return 1.0 - fresnel_dielectric(dot(frame.sun_direction.xyz, normal), ior);
}

// Of the light that comes evenly from the sky over the surface, the share it lets in
// (fresnel_diffuse_transmittance, Tessendorf eq. 61-62). The probes do not see the surface (their rays skip
// glass): what they give under the water came through it whole.
float water_sky_entering(float ior) {
    return fresnel_diffuse_transmittance(ior);
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    int2 p = int2(id.xy);
    if (any(p >= int2(frame.resolution))) return;
    float depth = linear_depth.Load(int3(p, 0)).r;
    if (depth_empty(depth) || depth_nested(depth)) return;
    float2 uv = (float2(p) + 0.5) * frame.inv_resolution;
    float3 position = position_from_depth(uv, depth_distance(depth));
    int at = water_at(position);
    if (at < 0) return;
    Water_Body b = bodies[at];
    bool sun = frame.sun_direction.w > 0.5 && frame.sun_direction.y > 0.0;
    float3 toward = sun ? -water_sun_under(b.look.z) : float3(0.0, 1.0, 0.0);
    float under;
    float3 normal;
    float2 crossed = water_crossed(b, position, toward, under, normal);
    if (!(under > 0.0)) return;
    float rippled = 1.0;
    if (sun) {
        normal = ripple_normal(b, crossed, normal);
        rippled = ripple_focus(b, crossed, under, b.look.z);
    }
    float3 through = water_through(b, position, toward, under, b.absorption.xyz);
    // What the surface lets in of the sun: of the direct light and of what the water scatters of it.
    float entering = sun ? water_sun_entering(b.look.z, normal) : 1.0;
    float3 around = water_diffuse_through(b, position, under);
    float4 color = image[p];
    float3 lit = direct.Load(int3(p, 0)).rgb;
    // Emission originates at the submerged surface. Only the outgoing path
    // through glass attenuates it, never the incoming path from the sky.
    float3 emitted = min(emission.Load(int3(p, 0)).rgb, max(color.rgb - lit, 0.0));
    float3 rest = color.rgb - lit - emitted;
    if (sun && b.look.x > 0.0) {
        // The planes of its depth: the light focuses and spreads again as it goes down (§7.2.1).
        float gathered = pattern_deep(crossed, under);
        lit *= 1.0 + (gathered * rippled - 1.0) * b.look.x;
    }
    // What the water scattered ahead of the sun that came down to the depth,
    // on a horizontal surface: all that diffuse light lets through, but the beam.
    float3 scattered = float3(0.0);
    if (sun) {
        float4 a = albedo.Load(int3(p, 0));
        float3 down = sun_light(position) * max(frame.sun_direction.y, 0.0) * max(around - through, 0.0);
        scattered = a.rgb * (1.0 - a.a) * down;
    }
    // The rest of its light came from the probes, the sky through the surface: what the surface lets in of it.
    float sky = water_sky_entering(b.look.z);
    image[p] = float4(max(emitted + lit * through * entering + rest * around * sky + scattered * entering, 0.0), color.a);
}
