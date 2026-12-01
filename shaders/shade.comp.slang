#include "native.slang"
// The light of each pixel, over the emission the resolve left in the image: the
// sun and the sky as much as the scene lets them through to it (light.slang),
// the local lights its tile holds (local_lights.slang), what surrounds it; a
// smooth surface reflects what the image of the frame before shows where its
// reflected ray meets it (reflect.slang), else what surrounds the eye and the
// sky. Under an atmosphere, the image takes the air between the eye and each
// pixel (aerial.slang). A group a tile of one of the lists of
// shade_tiles.comp; plain: of the tiles that need no layer but what a thin
// surface lets through, and no local light, which keeps this small where most
// pixels are; plain_lights: of those with local lights; scatters:
// of those with a subsurface, whose light spreads (subsurface.comp); sky: of
// those with a pixel nothing is drawn in, and the others left as they are;
// inspect: of every tile, what the mode of inspection of the view shows; parts:
// of every tile, the part of its light a mode shows.
//! variant plain MIRAI_SHADE_PLAIN=1 MIRAI_SHADE_UNLIT=1
//! variant plain_lights MIRAI_SHADE_PLAIN=1
//! variant scatters MIRAI_SHADE_SCATTERS=1
//! variant parts MIRAI_SHADE_PARTS=1
//! variant sky MIRAI_SHADE_SKY=1
//! variant inspect MIRAI_SHADE_SKY=1 MIRAI_SHADE_INSPECT=1
#define GBUFFER_ALBEDO SLOT_PASS0
#define GBUFFER_NORMAL SLOT_PASS1
#define GBUFFER_SURFACE SLOT_PASS2
#ifdef MIRAI_SHADE_PLAIN
#define MIRAI_MATERIAL_PLAIN true
#endif
#include "gbuffer.slang"
#include "aerial.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

// columns: groups across a dispatch of the lists; room: tiles each list holds; list: the one of the dispatch.
struct Params_Block { uint columns; uint room; uint list; uint pad; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS3, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);
[[vk::binding(SLOT_PASS5, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> image : register(MIRAI_REGISTER(u, SLOT_PASS5), space0);
[[vk::binding(SLOT_PASS6, 0)]] StructuredBuffer<uint> tiles : register(MIRAI_REGISTER(t, SLOT_PASS6), space0); // shade_tiles.comp

#ifdef MIRAI_SHADE_SKY
#include "grid.slang"
#ifdef MIRAI_SHADE_INSPECT
#include "visibility.slang"
[[vk::binding(SLOT_PASS4, 0)]] Texture2D<float4> g_motion : register(MIRAI_REGISTER(t, SLOT_PASS4), space0);

// A color of its own for each level.
float3 level_color(int2 p) {
    uint2 id = visibility.Load(int3(p, 0));
    if (id.x == 0u) return float3(0.02);
    uint level = shape_level(copies[id.x - 1u].shape);
    float3 hue = saturate(abs(frac(float(level) * 0.13 + float3(0.0, 0.333, 0.667)) * 6.0 - 3.0) - 1.0);
    uint h = id.y * 2654435761u;
    return hue * (0.6 + 0.4 * float(h >> 24u) / 255.0);
}

// What the mode of inspection shows of a surface.
float4 inspected(int2 p, float depth, float4 emitted) {
    Gbuffer_Pixel g = gbuffer_read(p);
    float3 color = emitted.rgb;
    switch (frame.debug_view) {
    case DEBUG_ALBEDO: color = g.base_color; break;
    case DEBUG_NORMAL: color = g.normal * 0.5 + 0.5; break;
    case DEBUG_MOTION: color = float3(abs(g_motion.Load(int3(p, 0)).rg) * 50.0, 0.0); break;
    case DEBUG_DEPTH: color = float3(1.0 / (1.0 + depth_distance(depth) * 0.1)); break;
    case DEBUG_ROUGHNESS: color = float3(g.roughness); break;
    case DEBUG_METALLIC: color = float3(g.metallic); break;
    case DEBUG_OCCLUSION: color = float3(g.occlusion); break;
    case DEBUG_UNLIT: color = g.base_color + emitted.rgb; break;
    case DEBUG_LEVELS: color = level_color(p); break;
    default: break;
    }
    return float4(color, (g.bits & GBUFFER_EMISSION_RELATIVE) != 0u ? -1.0 : luminance(emitted.rgb));
}
#endif

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 local : SV_GroupThreadID) {
#ifdef MIRAI_SHADE_INSPECT
    uint2 id = group.xy * 8u + local.xy;
#else
    uint at = group.y * params.columns + group.x;
    if (at >= tiles[4u * params.list + 3u]) return;
    uint tile = tiles[SHADE_TILES_HEAD + params.list * params.room + at];
    uint2 id = uint2(tile & 0xffffu, tile >> 16u) * 8u + local.xy;
#endif
    if (any(id >= uint2(frame.resolution))) return;
    int2 p = int2(id);
    float2 uv = (float2(id) + 0.5) * frame.inv_resolution;
    float depth = g_depth.Load(int3(p, 0)).r;
    if (!depth_empty(depth)) {
#ifdef MIRAI_SHADE_INSPECT
        image[id] = inspected(p, depth, image[id]);
#endif
        return;
    }
    float3 sky_dir = view_direction(uv);
    bool nested = false;
#ifdef MIRAI_NESTED_VIEWS
    // Nothing was drawn in a pixel of a nested view: its sky is the one that view looks at.
    uint view = pixel_view(p);
    if (view != 0u) {
        sky_dir = transform_vector(frame.nested[view - 1u].to_world, sky_dir);
        nested = true;
    }
#endif
    float3 sky = sky_shown(sky_dir);
    // The editor's reference grid goes behind transparency.
    image[id] = float4(nested ? sky : ground_grid_background(sky, uv), 0.0);
}
#else
#include "light.slang"
#include "local_lights.slang"
#include "extension_lights.slang"
#include "around.slang"
#include "reflect.slang"
#include "contact.slang"

[[vk::binding(SLOT_AMBIENT, 0)]] Texture2D<float4> ambient : register(MIRAI_REGISTER(t, SLOT_AMBIENT), space0);             // ambient.comp, at half the resolution
[[vk::binding(SLOT_PASS4, 0)]] Texture2D<float> ambient_depth : register(MIRAI_REGISTER(t, SLOT_PASS4), space0);           // the depth of each of its pixels

#ifdef MIRAI_SHADE_SCATTERS
// Of a pixel of a subsurface, the light a white Lambert reflector there takes, and in alpha how far along the view it is.
[[vk::binding(SLOT_PASS9, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> scattered : register(MIRAI_REGISTER(u, SLOT_PASS9), space0);
#endif

// What of the light around it reaches a pixel: of the four pixels about it of the half resolution, where it is at that, those nearest in depth.
float4 ambient_at(uint2 pixel, float depth) {
    uint2 size;
    ambient.GetDimensions(size.x, size.y);
    if (size.x == uint(frame.resolution.x)) return ambient.Load(int3(int2(pixel), 0));
    float2 at = (float2(pixel) - 1.0) * 0.5;
    int2 corner = int2(floor(at));
    float4 off = abs(ambient_depth.Gather(point_sampler, (float2(corner) + 1.0) / float2(size)) - depth);
    float least = min(min(off.x, off.y), min(off.z, off.w)), most = max(max(off.x, off.y), max(off.z, off.w));
    if (most < 0.05 * abs(depth)) return ambient.SampleLevel(linear_sampler, (at + 0.5) / float2(size), 0.0);
    int2 nearest = off.w == least ? int2(0, 0) : off.z == least ? int2(1, 0) : off.x == least ? int2(0, 1) : int2(1, 1);
    return ambient.Load(int3(clamp(corner + nearest, int2(0), int2(size) - 1), 0));
}

// A surface of the G-buffer lit, in render units.
float3 lit(Gbuffer_Pixel g, Pixel pixel, uint2 id, float depth) {
    float3 world = pixel.position, to_camera = -pixel.view;
    Shading s = shading_surface(world, g.normal, to_camera, g.base_color, g.metallic, g.roughness, g.f0, g.f90);
    float width = view_width(depth_distance(depth));
    s.footprint = width;
    shading_layers(s, g.layers, g.metallic);
    bool thin = shading_transmits(s);
    // What a thin surface reflects at a grazing angle is of its triangle: its shading normal may be that of the plant it is of.
    float front = abs(dot(g.face, to_camera));
    if (thin && s.glossy && front > s.nov) {
        s.nov = front;
        s.dfg = dfg_lookup(front, s.roughness);
        s.energy = 1.0 + s.f0 * (1.0 / max(s.dfg.x + s.dfg.y, 1e-3) - 1.0);
    }
    float4 around = ambient_at(id, depth);
    float open = g.occlusion * around.a;
    float3 direct = float3(0.0), sunlight = float3(0.0);
#ifdef MIRAI_SHADE_SCATTERS
    // Of a subsurface, the share of its diffuse light that spreads is what it takes here, reflected after the spread.
    bool scatters = (g.layers.bits & MATERIAL_LAYER_SUBSURFACE) != 0u;
    Shading white = shading_lambert(s);
    float3 taken = float3(0.0);
    if (scatters) s.diffuse *= 1.0 - g.layers.subsurface;
#endif
    if (frame.sun_direction.w > 0.5) {
        float facing = saturate(dot(g.normal, light.sun.xyz));
        // What of the sun reaches the place, from the side of its triangle the sun is on: what lights
        // the side toward it, and what a thin surface lets through to its other side.
        float behind = saturate(-dot(g.normal, light.sun.xyz));
        // Of one that lets none through, the side its shading normal is on: it turns where no light is left to see it.
        float3 sunward = g.face;
        float above = dot(g.face, light.sun.xyz);
        if ((thin ? above : dot(g.normal, g.face)) < 0.0) sunward = -sunward;
        float reaches = facing > 0.0 || (behind > 0.0 && thin) ? sun_reaches(world, sunward, width, true) : 0.0;
        float3 sent = float3(reaches);
        if (reaches > 0.0 && light_draws(QUALITY_CONTACT) && !depth_nested(depth)) sent *= contact_reaches(g_depth, world, sunward, width);
        sent *= sun_at_eye();
        if (reaches > 0.0) sent *= sun_tinted(world);
        sunlight = sent * facing;
        direct = shading_response(s, light.sun.xyz) * sunlight;
#ifdef MIRAI_SHADE_SCATTERS
        taken = sunlight;
#endif
        // Of a thin surface, how much the side the view sees is the one the sun is on: what reaches the other comes through
        // it, whatever way its shading normal points.
        float through_it = thin ? 1.0 - smoothstep(-0.08, 0.08, above * dot(g.face, to_camera)) : 0.0;
        if (thin) direct = lerp(direct + s.diffuse * sent * behind, s.transmit * sent * (facing + behind), through_it);
    }
#ifdef MIRAI_SHADE_PARTS
    if (frame.debug_view == DEBUG_SUN) return sunlight;
    if (frame.debug_view == DEBUG_LOCAL_LIGHTS) return local_lights_send(shading_diffuse(world, g.normal, float3(1.0)), g.face, id, width);
    if (frame.debug_view == DEBUG_AMBIENT) return sky_gives(g.normal) * open + around.rgb * g.occlusion;
    float3 mirrored = reflect(-to_camera, g.normal);
    float4 surroundings = around_met(world, mirrored, 0.0);
    return lerp(sky_reflected(mirrored, 0.0), surroundings.rgb, surroundings.a);
#else
    float3 bounced = occlusion_bounced(g.base_color, open);
    // A thin surface lets through, from its other side, what it does not reflect (leaves, grass).
    float3 through = thin ? s.transmit * sky_gives(-g.normal) * bounced : float3(0.0);
    float3 r = reflect(-to_camera, g.normal);
    float3 env = sky_reflected(r, g.roughness) * open;
    float4 hit = float4(0.0);
    if (g.roughness < REFLECT_ROUGH && any(s.f0 > 0.0) && !depth_nested(depth)) {
        hit = reflect_image(world, r, frame.prev_view_proj, frame.prev_eye.xyz, frame.prev_depth_plane);
        hit.a *= saturate(1.0 - g.roughness / REFLECT_ROUGH);
    }
    if (s.glossy && hit.a < 1.0 && light_draws(QUALITY_AROUND)) {
        float4 met = around_met(world, r, g.roughness);
        env = env * (1.0 - met.a) + met.rgb * lerp(1.0, open, 0.5 * g.roughness);
    }
    env = lerp(env, hit.rgb, hit.a);
    float3 sky = (sky_gives(g.normal) * bounced + around.rgb * g.occlusion) * s.diffuse + env * specular_albedo(s);
#ifndef MIRAI_SHADE_UNLIT
    direct += local_lights_send(s, g.face, id, width);
#ifdef MIRAI_HOOK_LIGHTS
    direct += extension_lights_send(s);
#endif
#endif
#ifdef MIRAI_SHADE_SCATTERS
    if (scatters) {
        taken += sky_gives(g.normal) * bounced + around.rgb * g.occlusion + local_lights_send(white, g.face, id, width);
#ifdef MIRAI_HOOK_LIGHTS
        taken += extension_lights_send(white);
#endif
        scattered[id] = float4(finite_or_zero(taken), depth_distance(depth));
    }
#endif
    return direct + through + sky;
#endif
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 local : SV_GroupThreadID) {
#ifdef MIRAI_SHADE_PARTS
    uint2 id = group.xy * 8u + local.xy;
#else
    uint at = group.y * params.columns + group.x;
    if (at >= tiles[4u * params.list + 3u]) return;
    uint tile = tiles[SHADE_TILES_HEAD + params.list * params.room + at];
    uint2 id = uint2(tile & 0xffffu, tile >> 16u) * 8u + local.xy;
#endif
    if (any(id >= uint2(frame.resolution))) return;
    int2 p = int2(id);
    float depth = g_depth.Load(int3(p, 0)).r;
    if (depth_empty(depth)) return;
    float2 uv = (float2(id) + 0.5) * frame.inv_resolution;
    Pixel pixel = pixel_at(p, uv, depth);
    Gbuffer_Pixel g = gbuffer_read(p);
    float4 emitted = image[id];
    // What is unlit shows what it emits alone.
    float3 color = (g.bits & MATERIAL_LAYER_UNLIT) != 0u ? float3(0.0) : finite_or_zero(lit(g, pixel, id, depth));
#ifdef MIRAI_SHADE_PARTS
    image[id] = float4(color, 0.0);
#else
    Air_Between air = air_between(uv, pixel.distance);
    // Its alpha: what of the image is emission, as a meter counts it (exposure_histogram.comp).
    image[id] = float4((color + emitted.rgb) * air.kept + air.sent, (g.bits & GBUFFER_EMISSION_RELATIVE) != 0u ? -1.0 : luminance(emitted.rgb) * air.kept);
#endif
}
#endif
