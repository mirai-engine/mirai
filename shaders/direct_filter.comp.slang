#include "native.slang"
// shade: write final HDR instead of the separate Direct image (compose.slang).
//! variant shade MIRAI_SHADE=1
// unlayered: while no instance with layers or a thin diffuse transmission is in
// sight (gbuffer.slang).
//! constant unlayered MIRAI_GBUFFER_NO_LAYERS
// unlisted: while no light is without shadows, and no cell has a list (light_lists.slang).
//! constant unlisted MIRAI_NO_LIGHT_LISTS
// unscattered: while no instance with a subsurface is in sight (subsurface.comp).
//! constant unscattered MIRAI_NO_SUBSURFACE
// no_local: no shadowed local light reaches the view. Shadowless lights
// still illuminate both sides, and extensions may supply their own light.
//! constant no_local MIRAI_NO_LOCAL_LIGHTS
// The contact points hold indirect light and all lamps fit compact_lights.
//! constant compact MIRAI_LIGHTS_COMPACT
//! constant coat MIRAI_GBUFFER_COAT
// The last pass of the direct light of a view (direct_samples.slang): each
// pixel takes what its points hold (direct_points.comp, direct_spread.comp),
// with a point for each 2x2 pixels from the four around it of its surface.
// The local lights give it their light with nothing in the way by its
// reflectance and the part of it that got there. The sun gives it its own
// light, as its normal and its material take it, by the part of the sun that
// got there: its shape is that of the pixels, not of the points. Then the
// lights that cast no shadows as they are, from the list of its cell of the
// grid of the lights (light_lists.slang), with those the GPU wrote, those of
// extensions each through its ray, and the other side of a surface that lets
// light through: the sun by what its points or the maps of the sun say of the
// side of it that faces the sun, which hold no color of what it crosses; the
// local lights and those of extensions come with the points (direct_thin), and
// those without shadows from the same list, which holds every normal of the
// cell. It traces no ray. It also leaves 1 where a sample met what changed,
// for TAA. Of a pixel with a subsurface it leaves the light of the share its base
// does not spread, and apart the light a white Lambert reflector there takes
// (shading_lambert), which subsurface.comp spreads.
#define MIRAI_NO_SHADOW_RAYS
#ifdef MIRAI_SHADE
#define GBUFFER_EMISSION SLOT_PASS6
#endif
#define GBUFFER_ALBEDO SLOT_PASS3
#define GBUFFER_NORMAL SLOT_PASS0
#define SUN_SHADOW_SLOT SLOT_PASS8
#define MIRAI_RECT_LOBES
#include "light_lists.slang"
#include "shadow_maps.slang"
#include "gbuffer.slang"
#include <extension_hooks.slang>
#include "pixel.slang"
#define DIRECT_TILES_SLOT SLOT_PASS9
#include "direct_samples.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

struct Params_Block { uint scale; uint hard; uint contact; uint gathered; uint batch; uint pad0; uint pad1; uint pad2; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> out_light : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);
// The part of the sun that got to each point, below 0 where it gives none.
[[vk::binding(SLOT_PASS4, 0)]] Texture2D<float4> sun_points : register(MIRAI_REGISTER(t, SLOT_PASS4), space0);
[[vk::binding(SLOT_PASS5, 0)]] [[vk::image_format("r8")]] RWTexture2D<float> out_marks : register(MIRAI_REGISTER(u, SLOT_PASS5), space0);
#ifndef MIRAI_SHADE
// rgb: of a pixel with a subsurface, the light a white Lambert reflector there takes.
[[vk::binding(SLOT_PASS6, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> out_scatter : register(MIRAI_REGISTER(u, SLOT_PASS6), space0);
#endif
// The light of the local lights with nothing in the way over the reflectance
// at each point, and the part of it that got there, plus 2 where a sample met
// what changed.
[[vk::binding(SLOT_PASS7, 0)]] Texture2D<float4> points_in : register(MIRAI_REGISTER(t, SLOT_PASS7), space0);

#define MIRAI_FILTER_DIRECT
#ifdef MIRAI_SHADE
#define CONTACT_SLOT SLOT_DIRECT_BLOCKERS
#define CONTACT_BACK_SLOT SLOT_GLASS_DEPTH
#include "compose.slang"
#else
#include "light_points.slang"
#endif

// Short-range screen-space raymarch toward the sun in linear depth so fine
// geometry absent from the shadow maps and TLAS (such as GPU-scattered grass)
// grounds itself onto terrain and self-shadows. It reads the full depth, not
// the depth pyramid, whose texels keep the farthest of what they cover and so
// lose the blades that ground it.
static const uint CONTACT_SHADOW_STEPS = 5u;
static const float CONTACT_SHADOW_PIXELS = 24.0;
static const float CONTACT_SHADOW_MAX_LEN = 0.25; // metres
static const float CONTACT_SHADOW_STRENGTH = 0.75;
static const float CONTACT_SHADOW_FADE_START = 22.0; // metres
static const float CONTACT_SHADOW_FADE_END = 35.0; // metres

float sun_contact_shadow(int2 p, Pixel pixel, float depth, float3 normal) {
    if (depth_nested(depth)) return 1.0;
    float d = depth_distance(depth);
    float dist_fade = 1.0 - smoothstep(CONTACT_SHADOW_FADE_START, CONTACT_SHADOW_FADE_END, d);
    if (dist_fade <= 0.0) return 1.0;
    float pixel_size = frame.footprint.x + frame.footprint.y * d;
    float ray_length = min(pixel_size * CONTACT_SHADOW_PIXELS, CONTACT_SHADOW_MAX_LEN);
    // Below two pixels of screen span, discrete stepping cannot resolve blockers cleanly.
    if (ray_length < 2.0 * pixel_size) return 1.0;

    float3 sun_dir = frame.sun_direction.xyz;
    float3 origin = pixel.position + normal * (pixel_size * 1.5);
    float4 start_clip = view_clip(origin);
    float4 dir_clip = mul(frame.view_proj, float4(sun_dir * ray_length, 0.0));
    float start_depth = view_depth(origin);
    float delta_depth = dot(frame.depth_plane.xyz, sun_dir * ray_length);

    float step_t = 1.0 / float(CONTACT_SHADOW_STEPS);
    float sample_t = (0.5 + fade_threshold(uint2(p))) * step_t;
    float min_bias = max(pixel_size * 0.75, 1e-4 * d);
    float thickness = max(ray_length * 0.35, pixel_size * 3.0);
    int2 res = int2(frame.resolution);
    float occlusion = 0.0;

    [loop]
    for (uint i = 0u; i < CONTACT_SHADOW_STEPS; i++) {
        float4 clip = start_clip + dir_clip * sample_t;
        if (clip.w <= 0.0) break;
        float2 ndc = clip.xy / clip.w;
        if (any(abs(ndc) >= 1.0)) break;
        float2 uv = float2(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5);
        int2 sp = clamp(int2(uv * frame.resolution), int2(0), res - 1);
        if (any(sp != p)) {
            float sample_raw = g_depth.Load(int3(sp, 0)).r;
            if (!depth_empty(sample_raw) && !depth_nested(sample_raw)) {
                float diff = (start_depth + delta_depth * sample_t) - depth_distance(sample_raw);
                if (diff > min_bias && diff < thickness) {
                    float edge = saturate(min(1.0 - abs(ndc.x), 1.0 - abs(ndc.y)) * 20.0);
                    float tail = 1.0 - smoothstep(0.65, 1.0, sample_t);
                    float depth_fade = 1.0 - smoothstep(thickness * 0.6, thickness, diff);
                    occlusion = max(occlusion, edge * tail * depth_fade);
                }
            }
        }
        // What hides it whole leaves the steps after it nothing to add.
        if (occlusion >= 1.0) break;
        sample_t += step_t;
    }
    return 1.0 - occlusion * dist_fade * CONTACT_SHADOW_STRENGTH;
}

// The light pixel p of shading s sends: that of the local lights with nothing
// in the way over its reflectance by the part of it that got there, and its
// own of the sun by the part of it that did (sun), below 0 where none of its
// points tells. scatter: also the light a white Lambert reflector there takes
// (shading_lambert), from the same lights in the same walk, in `lambert`.
float3 filter_light(Pixel pixel, Shading s, float3 normal, float3 open, float part, float sun, float sun_contact, bool scatter, out float3 lambert, out float visible) {
    visible = 0.0;
#ifndef MIRAI_HOOK_LIGHTS
    if (MIRAI_NO_LOCAL_LIGHTS) open = float3(0.0);
#endif
    float3 reflectance = max(s.diffuse + specular_albedo(s), float3(0.02));
    float3 light = open * reflectance * part;
    // Its reflectance and its response to every light are 1, and it lets none through.
    lambert = open * part;
    // The light that got there, which the lights without shadows err against.
    float known = luminance(open) * part;
    float cosine = dot(s.normal, frame.sun_direction.xyz);
    bool sun_on = frame.sun_direction.w > 0.5;
    float3 sunlight = sun_on ? sun_light(pixel.position) : float3(0.0);
    bool through = !MIRAI_GBUFFER_NO_LAYERS && shading_transmits(s);
    float front_seen = sun;
    bool front_sampled = sun >= 0.0;
    // How much of the sun its front sees, before what the media let through
    // of it: where it sees none and lets none through, the beam goes unread.
    bool facing = sun_on && cosine > 0.0 && luminance(sunlight) > 0.0;
    if (facing) {
        // Where no point of its surface tells, its map does, as it tells the points.
        if (!front_sampled) {
            front_seen = sun_shadow_seen(pixel.position, normal, false);
            front_sampled = true;
        }
        visible = (front_seen < 0.0 ? 1.0 : front_seen) * sun_contact;
    }
    // What reaches the pixel of the sun through the bodies of media: of its beam, and what water scatters
    // ahead of it that comes down around the pixel, which no shadow takes (on a surface facing up).
    Sun_Through through_media = (Sun_Through)0;
    if (sun_on) through_media = sun_through(pixel.position, true, true, visible > 0.0 || through);
    float3 down = sunlight * (max(frame.sun_direction.y, 0.0) * through_media.down);
    light += s.diffuse * down;
    lambert += down;
    if (facing) {
        float3 irradiance = sunlight * through_media.beam * cosine;
        if (luminance(irradiance) > 0.0) {
            irradiance *= visible;
            if (visible > 0.0) light += irradiance * shading_response(s, frame.sun_direction.xyz);
            lambert += irradiance;
            known += luminance(irradiance);
        } else {
            visible = 0.0;
        }
    }
    if (!MIRAI_NO_LIGHT_LISTS && shadowless_lights_any()) {
        uint list = grid_lights(pixel.position);
        // One walk in the source, run again for the reflector and for the
        // other side, keeps the driver to one copy of it.
        uint walks = through ? 3u : scatter ? 2u : 1u;
        [loop]
        for (uint walk = 0u; walk < walks; walk++) {
            if (walk == 1u && !scatter) continue;
            Shading lit = walk == 2u ? shading_back(s) : s;
#ifndef MIRAI_SHADE
            if (walk == 1u) lit = shading_lambert(s);
#endif
            float3 listed = grid_lights_lighting(lit, known, list);
            if (walk == 1u) lambert += listed;
            else light += listed;
        }
    }
    lambert = finite_or_zero(lambert);
    // Only a layer lets light through; its local lights came with its points.
    if (through && frame.sun_direction.w > 0.5) {
        float3 transmit = sunlight * through_media.beam * shading_transmission(s, frame.sun_direction.xyz);
        if (luminance(transmit) > light_cutoff()) {
            // The sun-facing side: upward-facing foliage reuses the sample of its front.
            float3 side = cosine > 0.0 ? normal : -normal;
            float seen = (cosine > 0.0 && front_sampled) ? front_seen : (sun < 0.0 ? sun_shadow_seen(pixel.position, side, false) : sun);
            light += transmit * (seen < 0.0 ? 1.0 : seen);
        }
    }
    return finite_or_zero(light);
}

// Pixel p from the four points around it of its surface; where none is, the
// local lights from the nearest.
[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    int2 p = int2(id.xy);
    if (params.batch != 0u) {
        uint entry = id.x / DIRECT_TILE;
        if (params.batch != DIRECT_TILES_SIMPLE) {
            int2 tiles = direct_tiles_across(1);
            uint count = uint(tiles.x * tiles.y);
            entry = params.batch == DIRECT_TILES_COAT ? count + entry : count - 1u - entry;
        }
        uint2 tile = direct_tile_unpack(direct_tiles[DIRECT_TILES_HEADER + entry]);
        p = int2(tile * DIRECT_TILE + id.xy % DIRECT_TILE);
    }
    int2 size = int2(frame.resolution);
    if (any(p >= size)) return;
    float depth = g_depth.Load(int3(p, 0)).r;
    float2 uv = (float2(p) + 0.5) * frame.inv_resolution;
    if (depth_empty(depth)) {
#ifdef MIRAI_SHADE
        out_light[p] = float4(compose_background(p, uv), 1.0);
#else
        out_light[p] = float4(0.0);
#endif
        out_marks[p] = 0.0;
        return;
    }
    Pixel pixel = pixel_at(p, uv, depth);
    Gbuffer_Pixel g = gbuffer_read(p);
    bool gathered = MIRAI_LIGHTS_COMPACT || params.gathered != 0u;
    Light_Points points = light_points(p, pixel.position, g, depth, int(max(params.scale, 1u)), gathered);
    Shading s = gbuffer_shading(g, pixel);
    float sun = points.sun;
    bool sun_lit = frame.sun_direction.w > 0.5 && frame.sun_direction.w < SUN_UNSHADOWED && (g.bits & MATERIAL_LAYER_UNLIT) == 0u && dot(s.normal, frame.sun_direction.xyz) > 0.0 && sun != 0.0;
    float sun_contact = sun_lit && params.contact != 0u ? sun_contact_shadow(p, pixel, depth, g.normal) : 1.0;
#ifdef MIRAI_SHADE
    bool scatter = false;
#else
    // The base keeps the share of its diffuse light its subsurface does not spread.
    bool scatter = !MIRAI_NO_SUBSURFACE && (g.layers.bits & MATERIAL_LAYER_SUBSURFACE) != 0u;
    if (scatter) s.diffuse *= mhalf(1.0 - g.layers.subsurface);
#endif
    float visible;
    float3 lambert;
    float3 direct = filter_light(pixel, s, g.normal, points.local.rgb, saturate(points.local.a), sun, sun_contact, scatter, lambert, visible);
    out_marks[p] = points.changed ? 1.0 : 0.0;
#ifdef MIRAI_SHADE
    Indirect light = compose_indirect(p, depth, g, s, gathered, points.around, false);
    Air_Between air;
    out_light[p] = float4(compose_surface(uv, pixel, g, s, direct, light, air), 1.0);
#else
    if (scatter) out_scatter[p] = float4(lambert, 1.0);
    out_light[p] = float4(direct, visible);
#endif
}
