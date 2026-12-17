#include "native.slang"
//! variant hw MIRAI_HW_RT=1
// unlayered: while no instance with layers or a thin diffuse transmission is in
// sight (gbuffer.slang).
//! constant unlayered MIRAI_GBUFFER_NO_LAYERS
// unlisted: while no light is without shadows, and no tile has a list (light_lists.slang).
//! constant unlisted MIRAI_NO_LIGHT_LISTS
// unscattered: while no instance with a subsurface is in sight (subsurface.comp).
//! constant unscattered MIRAI_NO_SUBSURFACE
// mapped: while the view drew the maps of the sun, which then shadow the sun
// through what lets light through, with no ray.
//! constant mapped MIRAI_SUN_MAPPED
// no_local: no shadowed local light reaches the view. Shadowless lights
// still illuminate both sides, and extensions may supply their own light.
//! constant no_local MIRAI_NO_LOCAL_LIGHTS
// no_contact: while the contact shadows of the sun are off (Settings.contact_shadows).
//! constant no_contact MIRAI_NO_CONTACT_SHADOWS
// The last pass of the direct light of a view (direct_samples.slang): each
// pixel takes what its points hold (direct_points.comp, direct_spread.comp),
// with a point for each 2x2 pixels from the four around it of its surface.
// The local lights give it their light with nothing in the way by its
// reflectance and the part of it that got there. The sun gives it its own
// light, as its normal and its material take it, by the part of the sun that
// got there: its shape is that of the pixels, not of the points. Then the
// lights that cast no shadows as they are, from the list of its tile
// (light_lists.slang), those of extensions each through its ray, and the
// other side of a surface that lets light through: the sun by the maps of the
// sun where the view drew them (MIRAI_SUN_MAPPED), which hold no color of what
// it crosses, else by its ray, and the local lights by their own rays
// (direct_lighting). It also leaves 1 where a sample met what changed, for
// TAA. Of a pixel with a subsurface it leaves the light of the share its base
// does not spread, and apart the light a white Lambert reflector there takes
// (shading_lambert), which subsurface.comp spreads.
#define GBUFFER_ALBEDO SLOT_PASS3
#define GBUFFER_NORMAL SLOT_PASS0
#define SUN_SHADOW_SLOT SLOT_PASS8
#include "light_lists.slang"
#include "shadow_maps.slang"
#include "gbuffer.slang"
#include <extension_hooks.slang>
#include "pixel.slang"
#include "direct_samples.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

// scale: the pixels across a point; hard: the shadow rays of a point that
// traces its own (direct_lighting); the rest, those of direct_samples.comp.
struct Params_Block { uint pad0; uint samples; float sun_radius; uint scale; uint hard; uint pad1; uint pad2; uint pad3; float3 grid_origin; float grid_cell; uint3 grid_size; uint cells; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> out_direct : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);
// The part of the sun that got to each point, below 0 where it gives none.
[[vk::binding(SLOT_PASS4, 0)]] Texture2D<float4> sun_points : register(MIRAI_REGISTER(t, SLOT_PASS4), space0);
[[vk::binding(SLOT_PASS5, 0)]] [[vk::image_format("r8")]] RWTexture2D<float> out_marks : register(MIRAI_REGISTER(u, SLOT_PASS5), space0);
// rgb: of a pixel with a subsurface, the light a white Lambert reflector there takes.
[[vk::binding(SLOT_PASS6, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> out_scatter : register(MIRAI_REGISTER(u, SLOT_PASS6), space0);
// The light of the local lights with nothing in the way over the reflectance
// at each point, and the part of it that got there, plus 2 where a sample met
// what changed.
[[vk::binding(SLOT_PASS7, 0)]] Texture2D<float4> points_in : register(MIRAI_REGISTER(t, SLOT_PASS7), space0);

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

    [unroll]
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
// points tells.
float3 filter_light(int2 p, Pixel pixel, Shading s, float depth, float3 normal, float3 open, float part, float sun, float sun_contact, out float visible) {
    visible = 0.0;
    float3 swayed = pixel_rest(p, depth);
#ifndef MIRAI_HOOK_LIGHTS
    if (MIRAI_NO_LOCAL_LIGHTS) open = float3(0.0);
#endif
    float3 reflectance = max(s.diffuse + specular_albedo(s), float3(0.02));
    float3 light = open * reflectance * part;
    // The light that got there, which the lights without shadows err against.
    float known = luminance(open) * part;
    float cosine = dot(s.normal, frame.sun_direction.xyz);
    float front_seen = sun;
    bool front_sampled = sun >= 0.0;
    if (frame.sun_direction.w > 0.5 && cosine > 0.0) {
        float3 irradiance = sun_light(pixel.position) * cosine;
        if (luminance(irradiance) > 0.0) {
            // Where no point of its surface tells, its map does, as it tells the points.
            if (!front_sampled) {
                front_seen = sun_shadow_seen(pixel.position, normal, false);
                front_sampled = true;
            }
            visible = (front_seen < 0.0 ? 1.0 : front_seen) * sun_contact;
            irradiance *= visible;
            light += irradiance * shading_response(s, frame.sun_direction.xyz);
            known += luminance(irradiance);
        }
    }
    if (!MIRAI_NO_LIGHT_LISTS) light += light_list_lighting(s, known, light_list_of_pixel(p, depth_distance(depth)));
    float bias = view_bias(pixel.distance);
    // Only a layer lets light through: without layers in sight the pass holds no ray of its own.
    if (!MIRAI_GBUFFER_NO_LAYERS && shading_transmits(s)) {
        if (frame.sun_direction.w > 0.5) {
            float3 transmit = sun_light(pixel.position) * shading_transmission(s, frame.sun_direction.xyz);
            if (luminance(transmit) > light_cutoff()) {
                // Offset toward the sun-facing hemisphere so upward-facing foliage does not self-intersect.
                float3 side = cosine > 0.0 ? normal : -normal;
                float3 through;
                if (MIRAI_SUN_MAPPED) {
                    // Reuse the front sun map sample when side == normal (upward-facing foliage).
                    float seen = (cosine > 0.0 && front_sampled) ? front_seen : (sun < 0.0 ? sun_shadow_seen(pixel.position, side, false) : sun);
                    through = float3(seen < 0.0 ? 1.0 : seen);
                } else {
                    float3 origin = offset_origin(pixel.position - swayed, side, bias);
                    uint crossed;
                    through = trace_through(origin, frame.sun_direction.xyz, sun_reach(origin, frame.sun_direction.xyz), s.transmit, crossed);
                }
                light += transmit * through;
            }
        }
        // Without shadowed lights there is no known local radiance to weigh against.
#ifdef MIRAI_HOOK_LIGHTS
        light += direct_lighting(shading_back(s), bias, params.hard, LIGHTS_LOCAL | LIGHTS_EXTENSION | LIGHTS_THROUGH, float2(-1.0, 0.0), swayed);
#else
        if (MIRAI_NO_LOCAL_LIGHTS) {
            if (!MIRAI_NO_LIGHT_LISTS && shadowless_lights_any()) {
                light += point_shadowless_lighting(shading_back(s), 0.0, LIGHT_SHARE_ALL);
            }
        } else {
            light += direct_lighting(shading_back(s), bias, params.hard, LIGHTS_LOCAL | LIGHTS_EXTENSION | LIGHTS_THROUGH, float2(-1.0, 0.0), swayed);
        }
#endif
    }
    return finite_or_zero(light);
}

// Pixel p from the four points around it of its surface; where none is, the
// local lights from the nearest.
[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    int2 p = int2(id.xy);
    int2 size = int2(frame.resolution);
    if (any(p >= size)) return;
    float depth = g_depth.Load(int3(p, 0)).r;
    if (depth_empty(depth)) {
        out_direct[p] = float4(0.0);
        out_marks[p] = 0.0;
        return;
    }
    int scale = int(max(params.scale, 1u));
    int2 points = direct_points(scale);
    Pixel pixel = pixel_at(p, (float2(p) + 0.5) * frame.inv_resolution, depth);
    float4 normal = float4(gbuffer_normal(p), frame.footprint.x + frame.footprint.y * depth_distance(depth));
    // A point holds the pixel it was taken at (p * scale), not the middle of
    // those it stands for: that pixel takes it whole, the ones between two
    // points their mean.
    float2 at = float2(p) / float(scale);
    int2 low = int2(floor(at));
    float2 f = at - float2(low);
    float4 sum = float4(0.0), nearest = float4(0.0);
    float weight = 0.0, best = -1.0;
    float sun = 0.0, nearest_sun = -1.0;
    float sun_weight = 0.0, best_sun = -1.0;
    bool marked = false;
    for (uint i = 0u; i < 4u; i++) {
        int2 o = int2(int(i & 1u), int(i >> 1u));
        int2 q = clamp(low + o, int2(0), points - 1);
        int2 source = q * scale;
        float tap_depth = g_depth.Load(int3(source, 0)).r;
        if (depth_empty(tap_depth)) continue;
        float4 texel = points_in.Load(int3(q, 0));
        // Across the opening of a nested view only where no point on its side is.
        if (!depth_same_side(tap_depth, depth)) {
            if (best < 0.0) nearest = float4(texel.rgb, texel.a >= 1.5 ? texel.a - 2.0 : texel.a);
            continue;
        }
        marked = marked || texel.a >= 1.5;
        if (texel.a >= 1.5) texel.a -= 2.0;
        float w = (o.x != 0 ? f.x : 1.0 - f.x) * (o.y != 0 ? f.y : 1.0 - f.y) + 1e-4;
        if (w > best) {
            best = w;
            nearest = texel;
        }
        float held = sun_points.Load(int3(q, 0)).x;
        if (held >= 0.0 && w > best_sun) {
            best_sun = w;
            nearest_sun = held;
        }
        Pixel tap = pixel_at(source, (float2(source) + 0.5) * frame.inv_resolution, tap_depth);
        if (!direct_surface(pixel.position, normal, tap.position, gbuffer_normal(source), float(scale))) continue;
        sum += w * texel;
        weight += w;
        if (held < 0.0) continue;
        sun += w * held;
        sun_weight += w;
    }
    float4 texel = weight > 0.0 ? sum / weight : nearest;
    sun = sun_weight > 0.0 ? sun / sun_weight : (sun_map_covers(depth_nested(depth)) ? -1.0 : nearest_sun);
    Gbuffer_Pixel g = gbuffer_read(p);
    Shading s = gbuffer_shading(g, pixel);
    bool sun_lit = frame.sun_direction.w > 0.5 && frame.sun_direction.w < SUN_UNSHADOWED && (g.bits & MATERIAL_LAYER_UNLIT) == 0u && dot(s.normal, frame.sun_direction.xyz) > 0.0 && sun != 0.0;
    float sun_contact = sun_lit && !MIRAI_NO_CONTACT_SHADOWS ? sun_contact_shadow(p, pixel, depth, normal.xyz) : 1.0;
    // Keep a single light walk in the driver even for a subsurface pixel.
    bool scatter = !MIRAI_NO_SUBSURFACE && (g.layers.bits & MATERIAL_LAYER_SUBSURFACE) != 0u;
    [loop]
    for (uint pass = scatter ? 0u : 1u; pass < 2u; pass++) {
        float visible;
        float3 direct = filter_light(p, pixel, pass == 0u ? shading_lambert(s) : s, depth,
            normal.xyz, texel.rgb, saturate(texel.a), sun, sun_contact, visible);
        if (pass == 0u) {
            out_scatter[p] = float4(direct, 1.0);
            s.diffuse *= 1.0 - g.layers.subsurface;
        } else {
            out_direct[p] = float4(direct, visible);
        }
    }
    out_marks[p] = marked ? 1.0 : 0.0;
}
