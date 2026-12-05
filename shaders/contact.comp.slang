#include "native.slang"
//! variant hw MIRAI_HW_RT=1
// screen: the points search the horizon of the depth of the view alone, with no
// ray (render.Settings.detail_rays off).
//! constant screen MIRAI_CONTACT_SCREEN
// The contact occlusion of the light the probe volume gives each point (the
// first pixel of each scale x scale), which contact_pixels.comp takes to the
// pixels: the probes are a metre apart and do not see the corner of a table or
// the floor under a wardrobe. A point searches the horizon of the depth of the
// view (contact_horizon), at a cost that does not grow with what the scene
// holds or how much of it lets light through, which sees only what the view
// shows but sees it all, what casts no rays too (grass). Unless
// MIRAI_CONTACT_SCREEN it also traces CONTACT_RAYS short rays of its
// hemisphere in the world, so what shadows it counts also off the screen or
// behind something nearer the eye, and keeps the darker of both. A point turns
// by a fixed pattern of 4x4 points, all of which contact_pixels.comp averages.
// Beyond the probe volume the light of a point is the sky's, and its rays go as
// far as rays go: they leave it as much of that light as it sees of the sky.
#include "lighting.slang"
#include <extension_hooks.slang>
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1
// Metres: how far from a pixel what shadows it can stand.
#define CONTACT_RADIUS 0.6
// Metres: how far what hides the sky from a point beyond the probe volume can stand.
#define SKY_REACH 1e4
// The horizon search: lines across the view a point searches, each to both
// sides, and taps of the depth on each side.
#define CONTACT_SLICES 2u
#define CONTACT_STEPS 3u
// Of the height of the view, the farthest a tap of the horizon search lands.
#define CONTACT_SCREEN_SHARE 0.06
// Of its distance, how far what hides the sky from a point beyond the probe
// volume can stand in the horizon search.
#define SKY_SCREEN_SHARE 0.05
// The sine of the rise over its tangent plane a tap needs before it hides
// anything: what a normal map tilts on a flat surface hides nothing.
#define CONTACT_RISE_BIAS 0.15
// What a tap on a surface that lets light through hides of what a solid one
// would: grass and leaves darken what stands among them, not as walls do.
#define CONTACT_THIN_SHARE 0.7

// scale: the pixels across a point, 1 or 2.
struct Params_Block { uint scale; uint pad0; uint pad1; uint pad2; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
#define GBUFFER_NORMAL SLOT_PASS0
#include "gbuffer.slang"
#include "pixel.slang"
#include "direct_samples.slang"
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
// The contact occlusion of each point, its linear depth (0: no surface) and
// its normal.
[[vk::binding(SLOT_PASS3, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> out_contact : register(MIRAI_REGISTER(u, SLOT_PASS3), space0);

// The contact occlusion of a point by its rays, turned by `turn` (of a turn).
// bias: by how much they leave the surface (view_bias of the distance from the
// eye, which says how well its place is known); where that takes their whole
// reach a point is wider than what could stand that near it, and nothing
// shadows it. beyond: how far past the probe volume it is (probe_volume_beyond).
float contact_occlusion(float turn, float3 position, float3 n, float bias, float beyond) {
    float3 t = normalize(abs(n.y) < 0.99 ? cross(n, float3(0.0, 1.0, 0.0)) : cross(n, float3(1.0, 0.0, 0.0)));
    float3 b = cross(n, t);
    float3 origin = offset_origin(position, n, bias);
    bool near = beyond < 1.0 && bias < CONTACT_RADIUS;
    float hidden = 0.0, covered = 0.0;
    [loop]
    for (uint i = 0u; i < CONTACT_RAYS; i++) {
        float u = (float(i) + 0.5) / float(CONTACT_RAYS);
        float phi = float(i) * 2.3999632 + turn * 6.2831853;
        float r = sqrt(u);
        float3 dir = t * (r * cos(phi)) + b * (r * sin(phi)) + n * sqrt(1.0 - u);
        if (near) {
            // Solid surfaces occlude fully by proximity; thin transmitting foliage
            // passes partial light through each layer so dense canopies still
            // produce short-range sky occlusion instead of leaking full light.
            Ray_Path path;
            ray_through = float3(1.0);
            ray_through_each = float3(0.6);
            ray_through_crossed = 0u;
            ray_through_instance = INVALID;
            Hit hit = trace_ray(origin, dir, 0.0, CONTACT_RADIUS, true, path, BLEND_PASSES | BLEND_THIN);
            // What stands nearer shadows more, so that the edge of the occlusion fades.
            float solid = hit.instance != INVALID ? 1.0 - hit.t / CONTACT_RADIUS : 0.0;
            float canopy = ray_through_crossed > 0u ? (1.0 - ray_through.r) * 0.55 : 0.0;
            hidden += max(solid, canopy);
        }
        // The sky is hidden by what casts shadows, as the sun is.
        if (beyond > 0.0 && !trace_visible(origin, dir, SKY_REACH)) covered += 1.0;
    }
    return lerp(saturate(1.0 - hidden / float(CONTACT_RAYS) * 1.5), 1.0 - covered / float(CONTACT_RAYS), beyond);
}

// The contact occlusion of a point at `position` of pixel p, of linear depth
// `depth`, from the depth of the view about it: along CONTACT_SLICES lines
// across the view, turned by `turn` (of a turn), each side keeps the highest
// rise over the tangent plane of what its taps show within the reach, which
// hides the cosine-weighted share sin^2 of that side. Near the eye what stands
// nearer hides more, as the rays weigh it; beyond the probe volume a tap hides
// the sky whole within a reach of a share of the distance. A tap off the view,
// on the sky or across the opening of a nested view hides nothing, nor does
// one past the reach: what stands far before the point (thick foreground) is
// not taken for its horizon.
float contact_horizon(int2 p, float turn, float3 position, float3 n, float depth, float bias, float beyond) {
    float linear = depth_distance(depth);
    float width = frame.footprint.x + frame.footprint.y * linear;
    float reach = lerp(CONTACT_RADIUS, max(CONTACT_RADIUS, linear * SKY_SCREEN_SHARE), beyond);
    float pixels = min(reach / width, frame.resolution.y * CONTACT_SCREEN_SHARE);
    if (pixels < 1.0) return 1.0;
    int2 size = int2(frame.resolution);
    // Where along each side the taps fall, by the point as its turn: the 4x4
    // points about a pixel take every turn and every offset once.
    float offset = frac(turn * 5.0 + 0.5 / float(CONTACT_STEPS));
    float hidden = 0.0;
    [loop]
    for (uint i = 0u; i < CONTACT_SLICES * 2u; i++) {
        float angle = (turn + float(i >> 1u) / float(CONTACT_SLICES)) * 3.14159265;
        float2 along = float2(cos(angle), sin(angle)) * ((i & 1u) != 0u ? -1.0 : 1.0);
        float side = 0.0;
        [loop]
        for (uint k = 0u; k < CONTACT_STEPS; k++) {
            // Denser near the point, where contact shows.
            float f = (float(k) + offset) / float(CONTACT_STEPS);
            int2 at = int2(floor(float2(p) + 0.5 + along * max(pixels * f * f, float(k) + 1.0)));
            if (any(at < 0) || any(at >= size)) break;
            float d = g_depth.Load(int3(at, 0)).r;
            if (depth_empty(d) || !depth_same_side(d, depth)) continue;
            float3 to = pixel_at(at, (float2(at) + 0.5) * frame.inv_resolution, d).position - position;
            float apart = length(to);
            if (apart <= bias || apart >= reach) continue;
            float rise = saturate((dot(n, to) / apart - CONTACT_RISE_BIAS) / (1.0 - CONTACT_RISE_BIAS));
            float hides = rise * rise * lerp(1.0 - apart / reach, 1.0, beyond);
            if ((gbuffer_bits_unpack(gbuffer_normal_texel(at)) & MATERIAL_LAYER_DIFFUSE_TRANSMISSION) != 0u) hides *= CONTACT_THIN_SHARE;
            side = max(side, hides);
        }
        hidden += side;
    }
    hidden /= float(CONTACT_SLICES * 2u);
    return lerp(saturate(1.0 - hidden * 1.5), 1.0 - hidden, beyond);
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    int scale = int(params.scale);
    int2 q = int2(id.xy);
    int2 size = direct_points(scale);
    if (any(q >= size)) return;
    int2 p = q * scale;
    float depth = g_depth.Load(int3(p, 0)).r;
    if (depth_empty(depth)) {
        out_contact[q] = float4(1.0, 0.0, 0.0, 0.0);
        return;
    }
    Pixel pixel = pixel_at(p, (float2(p) + 0.5) * frame.inv_resolution, depth);
    float3 normal = gbuffer_normal(p);
    // The 4x4 pattern a point turns by, in sixteenths of a turn: by the point, not by
    // where it is, which the jitter of the view moves a little in every frame.
    const uint turns[16] = {0u, 8u, 2u, 10u, 12u, 4u, 14u, 6u, 3u, 11u, 1u, 9u, 15u, 7u, 13u, 5u};
    float turn = float(turns[(uint(q.x) & 3u) + 4u * (uint(q.y) & 3u)]) / 16.0;
    float bias = view_bias(pixel.distance);
    float beyond = probe_volume_beyond(pixel.position);
    float contact = 1.0;
    if (beyond > 0.0 || bias < CONTACT_RADIUS) {
        contact = contact_horizon(p, turn, pixel.position, normal, depth, bias, beyond);
        // Its rays leave from where the point rests: what they meet rests there.
        if (!MIRAI_CONTACT_SCREEN) contact = min(contact, contact_occlusion(turn, pixel.position - pixel_rest(p, depth), normal, bias, beyond));
    }
    out_contact[q] = float4(contact, depth_distance(depth), oct_encode(normal));
}
