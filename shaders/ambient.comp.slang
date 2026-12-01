#include "native.slang"
// What of the light around it reaches each pixel of the view, at half its
// resolution or all of it (full): in alpha the share of the sky, what its maps let through
// (sky_open) and what the depth of the view about the pixel leaves open (ground
// truth ambient occlusion, Jimenez 2016), and in rgb the light that comes back,
// of the ground and of what hides the sky, as what surrounds the eye
// (around_gives). blur: the mean of the four by four pixels the pattern of its
// samples repeats over, of those near it in depth.
//! variant blur MIRAI_AMBIENT_BLUR=1
#include "light.slang"
#include "gbuffer.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

struct Params_Block { uint2 size; uint full; uint pad; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS0, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> target : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);
#ifdef MIRAI_AMBIENT_BLUR
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> source : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float> depths : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    if (any(id.xy >= params.size)) return;
    float here = depths.Load(int3(int2(id.xy), 0));
    float4 sum = float4(0.0);
    float all_of = 0.0;
    for (int y = -2; y < 2; y++) {
        for (int x = -2; x < 2; x++) {
            int2 at = clamp(int2(id.xy) + int2(x, y), int2(0), int2(params.size) - 1);
            float weight = saturate(1.0 - abs(depths.Load(int3(at, 0)) - here) / (0.05 * abs(here) + 1e-3)) + 1e-4;
            sum += source.Load(int3(at, 0)) * weight;
            all_of += weight;
        }
    }
    target[id.xy] = sum / all_of;
}
#else
[[vk::binding(SLOT_PASS1, 0)]] [[vk::image_format("r32f")]] RWTexture2D<float> target_depth : register(MIRAI_REGISTER(u, SLOT_PASS1), space0); // linear, as its target has it; AMBIENT_EMPTY where nothing is
[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS3, 0)]] Texture2D<float4> g_normal : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);
static const float GROUND_LEAST = 0.95;  // of the normal up, what takes nearly nothing of the ground
static const float AMBIENT_EMPTY = 1e6;
static const float AO_RADIUS = 4.0;                 // metres about a place what hides the sky from it is looked for
static const float2 AO_PIXELS = float2(4.0, 110.0); // and the least and the most pixels
static const float2 AO_SHARE = float2(0.5, 0.85);   // of what the depth of the view hides, what it takes: thin things hide less than they seem to; where the maps of the sky hold the place, and where they do not
static const uint AO_STEPS = 4u;

// The place of the view at a pixel, from its eye.
float3 seen_at(int2 p, float depth) { return position_from_depth((float2(p) + 0.5) * frame.inv_resolution, depth) - frame.camera_position.xyz; }

// What of the hemisphere about a normal the depth about a pixel leaves open.
float open_of(uint2 id, int2 p, float3 at, float3 n, float width) {
    float3 v = -normalize(at);
    float pixels = clamp(AO_RADIUS / max(width, 1e-5), AO_PIXELS.x, AO_PIXELS.y);
    float reach = pixels * width;
    float3 across = normalize(frame.ray_du.xyz), down = normalize(frame.ray_dv.xyz);
    uint cell = (id.x & 3u) + 4u * (id.y & 3u);
    float turn = frac(float(cell) * 0.5625 + 0.03125); // the sixteen turns of the pattern, far from those beside them
    float start = frac(float(cell) * 0.6875 + 0.03125);
    float open = 0.0;
    uint slices = light.quality.z;
    for (uint s = 0u; s < slices; s++) {
        float angle = (float(s) + turn) * (PI / float(slices));
        float2 way = float2(cos(angle), sin(angle));
        float3 along = across * way.x + down * way.y;
        along = normalize(along - v * dot(along, v));
        float3 axis = cross(along, v);
        float3 projected = n - axis * dot(n, axis);
        float long = length(projected);
        if (long < 1e-4) continue;
        float tilt = acos(clamp(dot(projected, v) / long, -1.0, 1.0)) * (dot(projected, along) < 0.0 ? -1.0 : 1.0);
        float2 horizon = float2(-1.0);
        for (uint side = 0u; side < 2u; side++) {
            for (uint i = 0u; i < AO_STEPS; i++) {
                float far = (float(i) + start) / float(AO_STEPS);
                int2 q = p + int2(round(way * ((side == 0u ? 1.0 : -1.0) * (far * far * pixels + 1.5))));
                if (any(q < int2(0)) || any(q >= int2(frame.resolution))) continue;
                float depth = g_depth.Load(int3(q, 0)).r;
                if (depth_empty(depth)) continue;
                float3 to = seen_at(q, depth_distance(depth)) - at;
                float apart = length(to);
                float held = saturate(1.0 - apart * apart / (reach * reach));
                horizon[side] = max(horizon[side], lerp(-1.0, dot(to, v) / max(apart, 1e-5), held));
            }
        }
        float2 h = float2(acos(clamp(horizon.x, -1.0, 1.0)), -acos(clamp(horizon.y, -1.0, 1.0)));
        h = float2(tilt + min(h.x - tilt, 1.5707963), tilt + max(h.y - tilt, -1.5707963));
        float2 arc = 0.25 * (-cos(2.0 * h - tilt) + cos(tilt) + 2.0 * h * sin(tilt));
        open += long * (arc.x + arc.y);
    }
    return saturate(open / float(slices));
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    if (any(id.xy >= params.size)) return;
    int2 p = params.full != 0u ? int2(id.xy) : min(int2(id.xy) * 2 + 1, int2(frame.resolution) - 1);
    float depth = g_depth.Load(int3(p, 0)).r;
    if (depth_empty(depth)) {
        target[id.xy] = float4(0.0, 0.0, 0.0, 1.0);
        target_depth[id.xy] = AMBIENT_EMPTY;
        return;
    }
    Pixel px = pixel_at(p, (float2(p) + 0.5) * frame.inv_resolution, depth);
    float3 n = gbuffer_normal_unpack(g_normal.Load(int3(p, 0)).xy);
    float width = view_width(depth_distance(depth));
    float away = length(px.position - frame.camera_position.xyz);
    float open = sky_open(px.position, n, away);
    // The depths about a pixel of a nested view are of another eye.
    float near = light.quality.z == 0u ? 1.0 : 1.0 - lerp(AO_SHARE.y, AO_SHARE.x, sky_near(away)) * (1.0 - open_of(id.xy, p, seen_at(p, depth_distance(depth)), depth_nested(depth) ? -normalize(view_ray((float2(p) + 0.5) * frame.inv_resolution)) : n, width));
    float reaches = n.y < GROUND_LEAST ? sun_reaches(px.position, dot(n, light.sun.xyz) < 0.0 ? -n : n, width, false) : 1.0;
    float3 back = around_gives(n) * ((1.0 - open) * near * frame.indirect) + ground_gives(n, open, reaches);
    target[id.xy] = float4(finite_or_zero(back), open * near);
    target_depth[id.xy] = depth;
}
#endif
