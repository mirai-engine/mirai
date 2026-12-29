// Shared layer, point lighting and scene inputs for glass.
#ifndef MIRAI_GLASS_PASS_SLANG
#define MIRAI_GLASS_PASS_SLANG
#include "glass.slang"
#include "gbuffer.slang"
#include "display.slang"
#include <extension_hooks.slang>
#include "depth.slang"
#include "media_grid.slang"
#include "solid_cuts.slang"

// The passes of the water (MIRAI_WATER) draw their surface: they read no layer but its depth.
#ifndef MIRAI_WATER
[[vk::binding(SLOT_LAYERS, 0)]] [[vk::image_format("unknown")]]
Texture2D<uint4> glass_layer_values : register(MIRAI_REGISTER(t, SLOT_LAYERS), space0);
// Only the unlit bit survives when the pass skips material layers.
Material_Layers glass_layers_at(int2 p, uint bits) {
    bits = material_layers_allowed(bits);
    Material_Layers l = material_layers_none();
    l.bits = bits & MATERIAL_LAYER_UNLIT;
    if ((bits & MATERIAL_LAYERS_HELD) != 0u) {
        l = gbuffer_layers_unpack(glass_layer_values.Load(int3(p, 0)), bits);
    }
    return l;
}
#endif

// light_budget: lights of a point of the layer (glass_points.comp);
// snapshot: 0 integrates the path from the eye, 1 copies the scene,
// 2 integrates the background in place, 3 preserves it before wet effects.
// tile_word: the dispatch of the 8x8 tiles the layer covers and their count,
// tile_list: the tiles, x and y in 16 bits each.
// slot: of the layer among those dispatches; side: where the pass shades the
// glass layer (render.Water_Side); layered: the view has one; waters: surfaces of water in view;
// can_exit: the camera may see the inside face of the solid it is in;
// water_pass: the layer is the water.
// water: the row and the instance of each surface, two an element.
// medium: the instance plus one of the solid the camera
// may be in, 0 none, and medium_row the row of its material.
struct Params_Block {
    uint light_budget; uint points; float max_distance; uint snapshot;
    uint medium; uint layered; uint medium_row; float medium_top;
    uint copy_word; uint copy_levels; uint wet_blend;
    uint tile_word; uint tile_list; uint slot; uint side;
    uint waters; uint can_exit; uint water_pass; uint2 pad;
    Solid_Cuts cuts;
    Media_Grid media;
    uint4 water[WATER_SURFACES_MAX / 2u];
};
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
#ifndef MIRAI_WATER
[[vk::binding(SLOT_PASS0, 0)]] [[vk::image_format("rgba32ui")]]
Texture2D<uint4> layer_surface : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
// RG32 or, with emission, RGBA32 (render.transient_format): missing words read (0, 1).
[[vk::binding(SLOT_PASS1, 0)]] [[vk::image_format("unknown")]]
Texture2D<uint4> layer_meta : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
#endif
[[vk::binding(SLOT_PASS4, 0)]] Texture2D<float4> layer_depth : register(MIRAI_REGISTER(t, SLOT_PASS4), space0);
#ifndef MIRAI_WATER
[[vk::binding(SLOT_PASS7, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> out_color : register(MIRAI_REGISTER(u, SLOT_PASS7), space0);
[[vk::binding(SLOT_DIRECT_BLOCKERS, 0)]] [[vk::image_format("rg8")]] RWTexture2D<float2> composition : register(MIRAI_REGISTER(u, SLOT_DIRECT_BLOCKERS), space0);

// Red follows all coverage back to front. Only the nearest sheet can
// supply motion, and only in proportion to its own visible contribution.
void glass_coverage(int2 p, float covered, bool sheet = false) {
    float weight = saturate(covered);
    float total = lerp(composition[p].r, 1.0, weight);
    composition[p] = float2(total, sheet ? weight : 0.0);
}
#endif

// The depth of the water (water_depth.frag) says in its last bits, under
// what any test of it tells apart, whose surface it is and whether the view
// leaves the water there.
static const uint WATER_TAG_EXIT = 1u;
static const uint WATER_SIDE_UNDER = 1u; // render.Water_Side
static const uint WATER_TAG = 2u * WATER_SURFACES_MAX - 1u;
// Whether a medium may lie behind the layer: the solid the camera may be in,
// or the water the glass behind its surface is in. The layer then shows a copy
// with what that medium takes.
bool layer_in_medium() { return params.medium != 0u || params.side == WATER_SIDE_UNDER; }
uint water_tag(float depth) { return asuint(depth) & WATER_TAG; }
bool water_exits(float depth) { return (asuint(depth) & WATER_TAG_EXIT) != 0u; }
float water_tagged(float depth, uint surface, bool leaving) {
    return asfloat((asuint(depth) & ~WATER_TAG) | (surface << 1u) | (leaving ? WATER_TAG_EXIT : 0u));
}
uint2 water_row(uint surface) {
    uint4 two = params.water[surface >> 1u];
    return (surface & 1u) != 0u ? two.zw : two.xy;
}
// The row and the instance of the water at a pixel, as layer_meta holds them.
uint2 water_ids(float depth) { return water_row(water_tag(depth) >> 1u); }

uint glass_bits(uint4 surface) { return surface.w >> 20u; }
float glass_roughness(uint4 surface) { return float(surface.w & 1023u) / 1023.0; }
#ifndef MIRAI_WATER
float3 glass_normal(int2 p) { return unpack_normal(layer_surface.Load(int3(p, 0)).z); }

Glass glass_of(int2 p, float2 uv, float depth, uint4 surface, uint4 meta) {
    float4 albedo = unpack_rgba8(surface.x);
    float4 specular = unpack_rgba8(surface.y);
    Glass g;
    g.position = position_from_depth(uv, depth);
    g.normal = unpack_normal(surface.z);
    g.view = -view_direction(uv);
    g.base_color = srgb_to_linear(albedo.rgb);
    g.alpha = float((surface.w >> 10u) & 1023u) / 1023.0;
    g.metallic = albedo.a;
    g.roughness = glass_roughness(surface);
    g.emission = float3(half_value(meta.z & 0xffffu), half_value(meta.z >> 16u),
                        half_value(meta.w >> 16u));
    g.occlusion = 1.0;
    g.f0 = srgb_to_linear(specular.rgb);
    g.f90 = specular.a;
    g.layers = glass_layers_at(p, glass_bits(surface));
    return g;
}
#endif

// The points of the light of a layer around it (glass_points.comp): one for
// each 2x2 pixels, at the first of them in this order the layer lights.
int2 glass_points_size() { return (int2(frame.resolution) + 1) / 2; }
int2 glass_point_pixel(uint i) { return int2(int(i & 1u), int(i >> 1u)); }
// What a point holds its light over, as the opaque points do theirs
// (vis_direct in vis_light.slang), and what it lets through diffusely.
float3 glass_point_reflectance(Shading s) { return max(s.diffuse + specular_albedo(s) + s.transmit, float3(0.02)); }

// The light of the probe volume at a point (glass_points.comp) for the pixels
// around it (glass_light.comp), as it arrives: the irradiance around its
// normal whatever the point diffuses, so foam beside a point without any
// still takes it; and the light around the dominant direction of its
// specular lobe of `roughness`, not widened, with w the share of it from the
// sky, which each pixel takes along its own direction (probe_specular), so
// the glints of the sky follow the normal of each pixel.
void glass_probes_read(Glass g, Shading s, float roughness, out float3 diffuse, out float4 specular) {
    Probe_Directions directions = probe_directions(g.normal);
    directions.at[PROBE_SPECULAR] = normalize(lerp(float3(s.mirror), float3(s.normal), roughness * roughness));
    directions.rough[PROBE_SPECULAR] = roughness;
    directions.wants = INDIRECT_DIFFUSE | INDIRECT_SPECULAR;
    float4 around[PROBE_READS];
    sample_probes_around(g.position, g.normal, g.view, directions, around);
    diffuse = around[PROBE_DIFFUSE].rgb;
    specular = around[PROBE_SPECULAR];
}
// Where glass_probes_read keeps it for point q, side by side: the diffuse
// light with the share of the sky in w, then the specular light.
int2 glass_probes_texel(int2 q, uint which) { return int2(2 * q.x + int(which), q.y); }
// Whether a pixel takes the light of the probe volume from the points around
// it: where the volume holds it (the sky alone costs little at each pixel),
// but on a coat or a back that lets light through diffusely, lobes the points
// do not read.
bool glass_probes_shared(Shading s) { return indirect_cached() && !(s.coat > 0.0) && !shading_transmits(s); }
// What indirect_lobes gives a pixel, from the light of the probes of points
// around it (glass_probes_read).
Indirect glass_indirect_given(Glass g, Shading s, float3 diffuse, float4 specular, bool exterior) {
    Indirect light = indirect_make(diffuse * frame.indirect, probe_specular(specular, dominant_direction(s), s.roughness, exterior) * frame.indirect, g.occlusion);
    light.coat_radiance = float3(0.0);
    return light;
}

#ifndef GLASS_POINTS
#ifdef MIRAI_WATER
// The glass behind the water, which it shows in place of what lies past them.
[[vk::binding(SLOT_PASS3, 0)]] Texture2D<float4> panes_behind : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);
#endif
[[vk::binding(SLOT_PASS5, 0)]] Texture2D<float4> scene : register(MIRAI_REGISTER(t, SLOT_PASS5), space0);          // everything behind the layer, lit
#if defined(GLASS_LIGHT) || defined(MIRAI_WATER)
[[vk::binding(SLOT_PASS6, 0)]] Texture2D<float4> wet_effect : register(MIRAI_REGISTER(t, SLOT_PASS6), space0);
#else
[[vk::binding(SLOT_PASS6, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> wet_effect : register(MIRAI_REGISTER(u, SLOT_PASS6), space0);
#endif
[[vk::binding(SLOT_PASS8, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS8), space0);        // the opaque scene

[[vk::binding(SLOT_MEDIA, 0)]] Texture3D<float4> view_media : register(MIRAI_REGISTER(t, SLOT_MEDIA), space0);

// One segment of an enclosing medium. The foreground is applied after
// shading glass. A window samples the segment behind it before refraction.
// sunk: the segment starts in the medium of ids (its row and its instance)
// under its surface at `top`, wherever the eye is.
float3 solid_segment(int2 p, float2 uv, float3 color, float from, float to, bool leaving, uint2 ids, float top, bool sunk) {
    float3 origin = view_origin(uv);
    float3 ray = view_ray(uv);
    float stretch = length(ray);
    float3 eye = ray / stretch;
    float start = max(stretch * from, media_clear());
    bool opaque = !(to > 0.0);
    float raw = opaque ? opaque_depth_at(g_depth, p) : 0.0;
    bool empty = opaque && depth_empty(raw);
    if (opaque) to = empty ? frame.camera_forward.w : depth_distance(raw);
    float far = to * stretch;
    if (!leaving && !sunk && origin.y > top) {
        if (eye.y >= 0.0) return color;
        float enter = (top - origin.y) / eye.y;
        if (!solid_cut_contains(params.cuts, origin + enter * eye)) return color;
        start = max(start, enter);
    }
    if (!leaving && !sunk && eye.y > 0.0) far = min(far, (top - origin.y) / eye.y);
    if (far <= start) return color;
    Ray_Gap gap = solid_gap(params.cuts, origin, eye, start, far);
    if (gap.span.x <= start && gap.span.y >= far) return color;
    uint instance = ids.y;
    Material m = material_row(ids.x, material_values_of(instance));
    // The volumetric light is already integrated all the way to the eye.
    float4 fog = float4(0.0, 0.0, 0.0, 1.0);
    if (params.media.valid != 0u) fog = media_seen_from(view_media, params.media, uv, from, to, empty);
    float3 sent = 0.0, through = 1.0;
    for (uint i = 0u; i <= params.cuts.count && start < far; i++) {
        bool cut = gap.span.y > gap.span.x;
        float path = (cut ? gap.span.x : far) - start;
        if (path > 0.0) {
            float lens = max(start, stretch * frame.camera_position.w);
            if (!leaving && !sunk && eye.y >= 0.0 && origin.y + lens * eye.y >= top) break;
            Solid_Way way = solid_way(m, instance, origin + start * eye, eye, path, top);
            float sky = 1.0;
            if (fog.a < 0.999) sky = media_seen_from(view_media, params.media, uv, from, (start + way.along) / stretch, false).a;
            sent += through * sky * way.sent;
            through *= way.through;
        }
        if (!cut) break;
        start = gap.span.y;
        gap = gap.more ? solid_gap(params.cuts, origin, eye, start, far) : (Ray_Gap)0;
    }
    return lerp(fog.rgb, color, through) + sent;
}
// That of the solid the camera may be in.
float3 solid_segment(int2 p, float2 uv, float3 color, float from, float to, bool leaving) {
    return solid_segment(p, uv, color, from, to, leaving, uint2(params.medium_row, params.medium - 1u), params.medium_top, false);
}

// Metres of a way through the solid the camera may be in that no dry room
// holds: all of it in any other solid.
float wet_path(uint instance, float3 origin, float3 direction, float path) {
    if (params.cuts.count == 0u || instance + 1u != params.medium) return path;
    float dry = 0.0, at = 0.0;
    [loop]
    for (uint i = 0u; i <= params.cuts.count && at < path; i++) {
        Ray_Gap gap = solid_gap(params.cuts, origin, direction, at, path);
        if (!(gap.span.y > gap.span.x)) break;
        float end = min(gap.span.y, path);
        dry += max(end - max(gap.span.x, at), 0.0);
        at = end;
        if (!gap.more) break;
    }
    return path - dry;
}

// Width of the lobe a rough surface scatters transmitted light into, per unit
// of its GGX alpha.
static const float SCATTER_SPREAD = 0.6;

// How far what a layer shows at a pixel lies: the opaque scene or, behind the
// water, glass in front of it.
float scene_depth_at(int2 p) {
    float raw = opaque_depth_at(g_depth, p);
    float depth = depth_empty(raw) ? frame.camera_forward.w : depth_distance(raw);
#ifdef MIRAI_WATER
    if (params.layered != 0u) {
        float pane = panes_behind.Load(int3(p, 0)).r;
        if (pane > 0.0) depth = min(depth, pane);
    }
#endif
    return depth;
}
float opaque_depth(float2 uv) {
    return scene_depth_at(clamp(int2(uv * frame.resolution), int2(0), int2(frame.resolution) - 1));
}
// Whether the layer at a pixel is of a sheet, by its instance plus one or, of the water, its tag plus one.
bool sheet_holds(int3 tap, float layer, uint sheet) {
#ifdef MIRAI_WATER
    return water_tag(layer) + 1u == sheet;
#else
    return layer_meta.Load(tap).y + 1u == sheet;
#endif
}

// What lies behind the layer around uv spread over a disc `radius` pixels
// wide, the same every frame: four taps half the disc out, each from the
// level of the scene (glass_levels.comp) about half the disc wide, which
// holds the pixels the layer stands in front of alone; the scene at uv where
// none of those is near.
float3 scene_blurred(float2 uv, float radius, float3 sharp) {
    if (!(radius >= 0.75)) return sharp;
    uint width, height, levels;
    scene.GetDimensions(0u, width, height, levels);
    if (levels < 2u) return sharp;
    radius = min(radius, 0.08 * frame.resolution.y);
    float level = clamp(log2(radius) - 0.5, 1.0, float(levels - 1u));
    float2 reach = 0.5 * radius * frame.inv_resolution;
    // The levels hold what the view draws of the copy: a tap stays half a texel of the coarser level inside it.
    float2 texels = float2(width, height) * exp2(-ceil(level));
    float4 sum = scene.SampleLevel(linear_sampler, screen_uv_inside(uv + float2(0.8, 0.6) * reach, texels), level) + scene.SampleLevel(linear_sampler, screen_uv_inside(uv + float2(-0.6, 0.8) * reach, texels), level)
        + scene.SampleLevel(linear_sampler, screen_uv_inside(uv + float2(-0.8, -0.6) * reach, texels), level) + scene.SampleLevel(linear_sampler, screen_uv_inside(uv + float2(0.6, -0.8) * reach, texels), level);
    if (!(sum.a > 1e-4)) return sharp;
    return lerp(sharp, sum.rgb / sum.a, saturate((radius - 0.75) / 1.25));
}

// The scene around uv as a rough layer at layer_distance shows it: spread over
// a disc that grows with what is between the layer and the scene behind it.
float3 scene_through(float2 uv, float layer_distance, float roughness, float3 sharp, float behind) {
    if (roughness <= MIRROR_ROUGHNESS) return sharp;
    float alpha = roughness * roughness;
    // Pixels a world radius covers at the depth of the scene.
    return scene_blurred(uv, max(behind - layer_distance, 0.0) * alpha * SCATTER_SPREAD / max(frame.footprint.x + frame.footprint.y * max(behind, 1e-3), 1e-9), sharp);
}

// Reconstruct a displaced sample from the four texels it covers. Reject a
// foreground texel before filtering, so its color cannot enter an otherwise
// valid refraction. Return the matching linear depth in w, zero on a miss.
float4 refracted_sample(float2 uv, float depth, uint sheet, float3 exit, float3 direction, bool wet, out float4 effect) {
    effect = 0.0;
    float2 at = uv * frame.resolution - 0.5;
    int2 base = int2(floor(at));
    float2 part = frac(at);
    float4 sum = 0.0;
    float valid = 0.0;
    [unroll]
    for (int i = 0; i < 4; i++) {
        int2 side = int2(i & 1, i >> 1);
        int2 p = clamp(base + side, int2(0), int2(frame.resolution) - 1);
        int3 tap = int3(p, 0);
        float behind = scene_depth_at(p);
        if (sheet != 0u) {
            // Each tap has its own surface depth, including on steep slopes.
            float layer = layer_depth.Load(tap).r;
            if (!(layer > 0.0) || !sheet_holds(tap, layer, sheet) || behind < layer) continue;
        } else {
            float3 hit = position_from_depth((float2(p) + 0.5) * frame.inv_resolution, behind) - exit;
            if (behind < depth || dot(hit, direction) <= 0.0 || hit.y * direction.y < 0.0) continue;
        }
        float2 w = select(side == int2(0), 1.0 - part, part);
        sum += (w.x * w.y) * float4(scene.Load(tap).rgb, behind);
        if (wet) effect += (w.x * w.y) * wet_effect[p];
        valid += w.x * w.y;
    }
    if (wet && valid > 1e-5) effect /= valid;
    return valid > 1e-5 ? sum / valid : float4(0.0);
}

// A sheet the view does not leave (the surface of water): it shows what the
// pixel holds behind it, moved aside by the part of its refraction the relief
// of the surface gives, against that of its plane alone, by the way through
// the medium. A rippling surface bends what lies under it smoothly, the more
// the deeper it lies; the bend of the plane, alike at every pixel, is left
// out, since it would look for what lies under the sheet where the screen
// holds what stands over it. Where the pixel it lands on holds nothing behind
// the sheet, the pixel shows its own. What it shows is softened over a disc
// that grows with that way, as the scattering of the medium blurs what lies
// deep. travelled: the way through the medium to what the pixel shows, the one
// it lands on, so that what the medium takes and scatters on the way follows
// the bent view as its color does.
#define SHEET_SHIFT_MOST 0.04 // of the height of the view
#define SHEET_BLUR 0.03       // metres of blur on what lies behind for each metre of the way to it
struct Sheet_Seen {
    float3 radiance;
    float travelled;
    float3 absorbed;
    float3 scattered; // what the medium sends on that way (solid_way)
    float3 direction; // the way through the medium
};

// Where the view through the sheet at uv lands on screen when what it meets
// lies `way` beyond the sheet: that far along the view, moved aside by `bend`
// for each metre of it, at most SHEET_SHIFT_MOST from uv.
float2 sheet_landing(Glass g, float2 uv, float3 bend, float way) {
    float2 shift = project_uv(g.position + (bend - g.view) * way) - uv;
    float most = SHEET_SHIFT_MOST * frame.resolution.y;
    float pixels = length(shift * frame.resolution);
    if (pixels > most) shift *= most / pixels;
    return clamp(uv + shift, 0.5 * frame.inv_resolution, 1.0 - 0.5 * frame.inv_resolution);
}

// The medium integrated scattered light at each source depth. Only the
// background travels the whole way from the opaque hit to this sheet.
float3 sheet_background(float2 uv, float behind, float3 background, float3 absorbed) {
    float3 fog = 0.0;
    if (params.media.valid != 0u && any(absorbed < 1.0)) {
        float layer = layer_depth.SampleLevel(point_sampler, screen_uv(uv), 0.0).r;
        fog = media_seen_from(view_media, params.media, uv, layer, behind, behind >= frame.camera_forward.w).rgb;
    }
    return lerp(fog, background, absorbed);
}

float3 sheet_filtered(Material m, float roughness, float2 at, float behind, float3 sharp,
                      float travelled, float3 absorbed) {
    float scattered = luminance(materials[m.row].volume.scatter * (1.0 - absorbed));
    float spread = SCATTER_SPREAD * roughness * roughness + SHEET_BLUR * saturate(scattered);
    float radius = spread * travelled / max(frame.footprint.x + frame.footprint.y * max(behind, 1e-3), 1e-9);
    float3 background = scene_blurred(at, any(absorbed > SOLID_CLEAR) ? radius : 0.0, sharp);
    return sheet_background(at, behind, background, absorbed);
}

// The view is moved aside as far as the scene under uv lies; where the pixel
// it lands on holds something nearer, the view met that first, and lands
// again as far aside as that lies: a drop-off moves as much on both sides of
// its edge, by its own depth, and a pixel over nothing (the far plane) moves
// onto the ground beside it no farther than that ground lies.
Sheet_Seen sheet_through(Material m, Glass g, float2 uv, uint instance, float3 sharp, float4 effect) {
    Sheet_Seen seen;
    float behind = opaque_depth(uv);
    seen.travelled = length(position_from_depth(uv, behind) - g.position);
#ifdef MIRAI_WATER
    uint sheet = water_tag(layer_depth.Load(int3(int2(uv * frame.resolution), 0)).r) + 1u;
#else
    uint sheet = instance + 1u;
#endif
    bool integrated = params.wet_blend != 0u;
    float ior = m.ior;
    float3 flat = abs(g.normal.y) > 0.3 ? float3(0.0, g.normal.y >= 0.0 ? 1.0 : -1.0, 0.0) : g.normal;
    float3 bent = refract(-g.view, g.normal, 1.0 / ior);
    float3 even = refract(-g.view, flat, 1.0 / ior);
    bool turned = dot(bent, bent) > 0.0 && dot(even, even) > 0.0;
    seen.direction = turned ? bent : -g.view;
    float2 at = uv;
    float3 bend = bent - even;
    if (turned && dot(bend, bend) > 1e-12) {
        float2 moved = sheet_landing(g, uv, bend, seen.travelled);
        float4 moved_effect;
        float4 tap = refracted_sample(moved, 0.0, sheet, 0.0, 0.0, integrated, moved_effect);
        if (tap.w > 0.0) {
            float way = length(position_from_depth(moved, tap.w) - g.position);
            if (way < seen.travelled) {
                moved = sheet_landing(g, uv, bend, way);
                tap = refracted_sample(moved, 0.0, sheet, 0.0, 0.0, integrated, moved_effect);
            }
            if (tap.w > 0.0) {
                at = moved;
                behind = tap.w;
                sharp = tap.rgb;
                effect = moved_effect;
                seen.travelled = length(position_from_depth(at, behind) - g.position);
            }
        }
    }
    // Through a top that faces up the view entered at the height of the top.
    seen.travelled = wet_path(instance, g.position, seen.direction, seen.travelled);
    Solid_Way way = solid_way(m, instance, g.position, seen.direction, seen.travelled, g.normal.y > 0.7 ? g.position.y : SOLID_TOP_UNKNOWN);
    seen.absorbed = way.through;
    seen.scattered = way.sent;
    // Clear water close to the surface preserves detail. Only light scattered
    // along this path widens the lobe beyond the roughness of the interface.
    seen.radiance = sheet_filtered(m, g.roughness, at, behind, sharp, seen.travelled, seen.absorbed);
    // A blend takes back the scattering it hides (translucent.frag), which this sheet adds whole.
    if (integrated) seen.radiance = max(-seen.scattered, seen.radiance * (1.0 - effect.a) + effect.rgb);
    return seen;
}

// What the scene shows of the view that leaves the layer at `exit` along
// `direction`: the screen where the view would be as far beyond `exit` as the
// pixel holds the opaque scene, clamped to its edges. Where that point holds
// something in front of the layer, or something the view cannot meet (behind
// where it leaves, or under it as it goes up, or over it as it goes down:
// from under a rippled sea, the parts of a hull under the water where the view
// goes up into the air), the pixel shows its own.
float3 scene_refracted(float3 exit, float3 direction, float depth, float roughness, float2 uv) {
    float original = opaque_depth(uv);
    float reach = min(length(position_from_depth(uv, original) - exit), params.max_distance);
    float3 met = exit + direction * reach;
    float2 at = view_depth(met) > 0.0 ? project_uv(met) : uv;
    float2 edge = min(at, 1.0 - at) * frame.resolution;
    float on_screen = smoothstep(0.0, 2.0, min(edge.x, edge.y));
    float4 unused;
    float4 tap = on_screen > 0.0 ? refracted_sample(at, depth, 0u, exit, direction, false, unused) : float4(0.0);
    float3 fallback = scene.Load(int3(int2(uv * frame.resolution), 0)).rgb;
    if (!(tap.w > 0.0)) return scene_through(uv, depth, roughness, fallback, original);
    return lerp(fallback, scene_through(at, depth, roughness, tap.rgb, tap.w), on_screen);
}
#endif

#endif
