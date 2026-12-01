// What lies between the eye and what it sees of the medium of a view, as the
// plugin that draws it keeps it (render.pass_medium): a volume of cells in
// columns and rows over the view and slices along it, each deeper than the one
// before by the same ratio, that holds up to the far end of each slice the light
// it turns toward the eye (rgb, render units) and the share of what is behind it
// lets through (a). What draws over the lit image puts itself in it.
#ifndef MIRAI_MEDIUM_SLANG
#define MIRAI_MEDIUM_SLANG
#include "scene.slang"

[[vk::binding(SLOT_MEDIUM, 0)]] Texture3D<float4> medium_sum : register(MIRAI_REGISTER(t, SLOT_MEDIUM), space0);

// reach: x how far along the view the first slice begins and y the last one ends, z how many; none where z is 0.
float4 medium_before(float4 reach, float2 uv, float depth) {
    if (!(reach.z > 0.0)) return float4(0.0, 0.0, 0.0, 1.0);
    float slice = log(max(depth, 1e-4) / reach.x) / log(reach.y / reach.x) * reach.z;
    return slice <= 0.0 ? float4(0.0, 0.0, 0.0, 1.0) : medium_sum.SampleLevel(linear_sampler, float3(uv, saturate((slice - 0.5) / reach.z)), 0.0);
}

// Between two depths along the view, as it is laid over what lies before the first.
float4 medium_between(float4 reach, float2 uv, float from, float to) {
    float4 seen = medium_before(reach, uv, to);
    if (!(from > 0.0)) return seen;
    float4 before = medium_before(reach, uv, from);
    return float4(max(seen.rgb - before.rgb, float3(0.0)), seen.a) / max(before.a, 1e-4);
}
#endif
