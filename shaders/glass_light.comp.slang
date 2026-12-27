#include "native.slang"
//! variant hw MIRAI_HW_RT=1
//! variant mapped MIRAI_NO_SHADOW_RAYS=1
// front: while no glass in sight may transmit diffusely (Translucent.transmits), the back of none is lit.
//! constant front MIRAI_GLASS_LIGHT_FRONT
//! constant dry MIRAI_DRY_VIEW
//! constant blend MIRAI_GLASS_BLEND
//! constant unlayered MIRAI_MATERIAL_NO_LAYERS
// panes: while the view is in no solid and sees no open one, without exits or sheets.
//! constant panes MIRAI_GLASS_PANES
// Shade a peel once. Only the sun can cast a per-pixel shadow here.
// Local and extension lights come from the half-resolution points.
#define GLASS_LIGHT
#define MIRAI_LIGHT_MAPS
#define SUN_SHADOW_SLOT SLOT_GLASS_DEPTH
#include "glass_pass.slang"
#include "direct_samples.slang"
#include "aerial.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1
[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float4> points : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS9, 0)]] Texture2D<float4> point_probes : register(MIRAI_REGISTER(t, SLOT_PASS9), space0); // glass_probes_texel
// The dispatches of the layers and the tiles this one covers (glass_points.comp).
[[vk::binding(SLOT_PASS3, 0)]] StructuredBuffer<uint> layer_tiles : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);

// The points the pixels of a tile take, read once for its 64: light as
// glass_points.comp wrote it, a 0 where there is none.
static const uint HELD = MIRAI_GROUP_X / 2 + 1;
groupshared float4 held_light[HELD * HELD];
groupshared float3 held_position[HELD * HELD];
groupshared float3 held_normal[HELD * HELD];
groupshared uint held_instance[HELD * HELD];
groupshared float4 held_diffuse[HELD * HELD];
groupshared float4 held_specular[HELD * HELD];

void glass_point_hold(int2 first, uint at) {
    int2 q = first + int2(int(at % HELD), int(at / HELD));
    float4 texel = all(q < glass_points_size()) ? points.Load(int3(q, 0)) : float4(0.0);
    held_light[at] = texel;
    if (!(texel.a > 0.5)) return;
    int2 source = min(q * 2 + glass_point_pixel(uint(texel.a) - 1u), int2(frame.resolution) - 1);
    held_instance[at] = layer_meta.Load(int3(source, 0)).y;
    held_position[at] = position_from_depth((float2(source) + 0.5) * frame.inv_resolution, layer_depth.Load(int3(source, 0)).r);
    held_normal[at] = glass_normal(source);
    held_diffuse[at] = point_probes.Load(int3(glass_probes_texel(q, 0u), 0));
    held_specular[at] = point_probes.Load(int3(glass_probes_texel(q, 1u), 0));
}

// What the points around pixel p of the layer give it: the light of the
// points over their reflectance, from those of the four around it that lie
// on its surface, as the pixels of the opaque scene take theirs
// (vis_light.slang); where none does, from the nearest of its instance,
// else from that of its own 2x2. The light of the probes comes from those on
// its surface that read it alone (`probes`).
struct Points_Seen {
    float3 light;
    float3 diffuse;
    float4 specular;
    bool probes;
};
Points_Seen glass_points_at(int2 p, Glass g, uint instance) {
    uint2 inside = uint2(p) % uint2(MIRAI_GROUP_X, MIRAI_GROUP_Y);
    uint low = (inside.y / 2u) * HELD + inside.x / 2u;
    float2 f = 0.5 * float2(inside & 1u);
    float4 normal = float4(g.normal, frame.footprint.x + frame.footprint.y * view_depth(g.position));
    float3 sum = float3(0.0), nearest = held_light[low].rgb, diffuse = float3(0.0);
    float4 specular = float4(0.0);
    float weight = 0.0, read = 0.0, best = -1.0;
    [unroll]
    for (uint i = 0u; i < 4u; i++) {
        uint2 o = uint2(i & 1u, i >> 1u);
        uint at = low + o.y * HELD + o.x;
        float4 texel = held_light[at];
        if (!(texel.a > 0.5) || held_instance[at] != instance) continue;
        float w = (o.x != 0u ? f.x : 1.0 - f.x) * (o.y != 0u ? f.y : 1.0 - f.y) + 1e-4;
        if (w > best) {
            best = w;
            nearest = texel.rgb;
        }
        if (!direct_surface(g.position, normal, held_position[at], held_normal[at], 2.0)) continue;
        sum += w * texel.rgb;
        weight += w;
        float4 d = held_diffuse[at];
        if (!(d.a >= 0.0)) continue;
        diffuse += w * d.rgb;
        specular += w * float4(held_specular[at].rgb, d.a);
        read += w;
    }
    Points_Seen seen;
    seen.light = weight > 0.0 ? sum / weight : nearest;
    seen.probes = read > 0.0;
    seen.diffuse = seen.probes ? diffuse / read : float3(0.0);
    seen.specular = seen.probes ? specular / read : float4(0.0);
    return seen;
}

// The thickness of a solid that is a pane seen through one of its large
// faces, and the direction across it that leaves that face: its mesh lies on
// the two faces of its box across the axis that is thinner than a fifth of
// the others. 0 for any other solid.
float pane_thickness(uint instance, float3 normal, out float3 across) {
    Instance inst = instances[instance];
    Mesh mesh = meshes[instance_mesh(inst)];
    float3 half_size = 0.5 * (mesh.bounds_max.xyz - mesh.bounds_min.xyz);
    float thickness = FLT_MAX, sides = FLT_MAX;
    uint thin = 0u;
    across = 0.0;
    [ForceUnroll]
    for (uint i = 0u; i < 3u; i++) {
        float3 axis = float3(inst.world[0][i], inst.world[1][i], inst.world[2][i]);
        float scale = length(axis);
        float extent = 2.0 * half_size[i] * scale;
        sides = min(sides, max(thickness, extent));
        if (extent < thickness) {
            thickness = extent;
            thin = i;
            across = scale > 0.0 ? axis / scale : float3(0.0);
        }
    }
    if (dot(across, normal) < 0.0) across = -across;
    bool slab = ((mesh.slab_axes >> thin) & 1u) != 0u;
    return slab && thickness <= 0.2 * sides && dot(across, normal) >= 0.98 ? thickness : 0.0;
}

// The way of the view across a closed solid: a slab as thick as its pane, or
// else as its material says, under the face it entered, no farther than the
// box of the instance. It leaves by the parallel face, in its original
// direction; a face that would reflect it inside keeps the entry bend.
float solid_exit(Material m, Glass g, uint instance, inout float3 direction, out float3 exit) {
    float3 across;
    float pane = pane_thickness(instance, g.normal, across);
    if (!(pane > 0.0)) { pane = m.thickness; across = g.normal; }
    Instance inst = instances[instance];
    float path = min(pane / max(dot(direction, -across), 1e-3),
                     glass_box_exit(g.position, direction, inst.bounds_min.xyz, inst.bounds_max.xyz));
    exit = g.position + direction * path;
    float3 outside = refract(direction, across, m.ior);
    if (dot(outside, outside) > 0.0) direction = outside;
    return path;
}

// The view that leaves a solid through its inside face: `way` through the
// solid along the reflection, and the light `around` that comes back by it.
// Resolve the two sides of the critical angle over a pixel. Fresnel is
// continuous at the critical angle but its slope there is unbounded.
float3 glass_leave(int2 p, float2 uv, float depth, Glass g, Material m, Solid_Way way, float3 around) {
    float covered = saturate(g.alpha);
    float3 face = (1.0 - covered) * scene.Load(int3(p, 0)).rgb + covered * g.emission;
    if (!(covered > 0.0)) return face;
    float cosine = saturate(dot(g.view, g.normal));
    float eta = 1.0 / max(m.ior, 1e-3);
    float critical = sqrt(saturate(1.0 - eta * eta));
    float width = 0.5 * (frame.footprint.y + g.roughness * g.roughness);
    float reflection = fresnel_dielectric(cosine, eta);
    if (abs(cosine - critical) < width && critical > 0.0) {
        float share = saturate(0.5 + (cosine - critical) / (2.0 * width));
        cosine = min(1.0, 0.5 * (critical + cosine + width));
        reflection = lerp(1.0, fresnel_dielectric(cosine, eta), share);
    }
    if (reflection < 1.0) {
        float3 tangent = -g.view + dot(g.view, g.normal) * g.normal;
        float3 outside = tangent * m.ior - g.normal * sqrt(saturate(1.0 - m.ior * m.ior * (1.0 - cosine * cosine)));
        face += covered * scene_refracted(g.position, normalize(outside), depth, g.roughness, uv)
            * surface_exit(m, g.base_color, reflection);
    }
    float3 inside = around * way.through + way.sent;
    return face + covered * inside * reflection;
}

// Keep the local light tree out of the pixel bindings. The atlas answers
// every mapped front. Thin backs can recover light across other thin faces.
float3 glass_sun(Shading s) {
    float3 light = 0.0;
    uint sides = !MIRAI_GLASS_LIGHT_FRONT && SHADOW_RAYS && shading_transmits(s) ? 2u : 1u;
    [loop]
    for (uint side = 0u; side < sides; side++) {
        bool thin = side != 0u;
        Shading face = thin ? shading_back(s) : s;
        float3 sun;
        if (!direct_sun(face, 1.0, true, sun)) continue;
        float mapped = sun_shadow_seen(face.position, face.normal, true);
        float3 visible = mapped;
#ifndef MIRAI_NO_SHADOW_RAYS
        if (mapped < (thin ? 1.0 : 0.0)) {
            float3 origin = offset_origin(face.position, face.normal, view_bias(eye_distance(face.position)));
            float3 dir = frame.sun_direction.xyz;
            uint crossed;
            visible = trace_shadow(origin, dir, sun_reach(origin, dir), true, thin, face.diffuse, crossed);
            if (mapped >= 0.0) visible = mapped + (1.0 - mapped) * (crossed != 0u ? visible : 0.0);
        }
#endif
        light += sun * visible;
    }
    return light;
}

float3 glass_lit(Glass g, Shading s, Points_Seen seen, float3 around, float covered) {
    return (glass_sun(s) + g.emission + seen.light * glass_point_reflectance(s) + around) * covered;
}

float3 glass_composite(int2 p, float2 uv, float depth) {
    uint4 surface = layer_surface.Load(int3(p, 0));
    uint4 meta = layer_meta.Load(int3(p, 0));
    uint bits = glass_bits(surface);
    uint instance = meta.y;
    Material m = material_row(meta.x, material_values_of(instance));
    Glass g = glass_of(p, uv, depth, surface, meta);
    float covered = saturate(g.alpha);
    bool leaving = !MIRAI_GLASS_BLEND && !MIRAI_GLASS_PANES && (bits & GBUFFER_GLASS_EXIT) != 0u;
    bool sheet = !MIRAI_GLASS_PANES && !leaving && (bits & GBUFFER_GLASS_SHEET) != 0u;
    Shading s = glass_shading(m, g);
    bool matched = m.transmission == 1.0 && g.f90 == 0.0 && all(g.f0 == 0.0) && g.layers.bits == 0u;
    bool lit = !leaving && covered > 0.0 && !matched && (s.layers & MATERIAL_LAYER_UNLIT) == 0u;
    Points_Seen seen = (Points_Seen)0;
    if (lit && params.points != 0u) seen = glass_points_at(p, g, instance);
    bool shared = seen.probes && glass_probes_shared(s);
    Solid_Way way = (Solid_Way)0;
    if (leaving && covered > 0.0) {
        // What is left of the clear way from the eye goes on past the reflection, as part of its way.
        float3 inside = reflect(-g.view, g.normal);
        float clear = max(media_clear() - eye_distance(g.position), 0.0);
        way = solid_way(m, instance, g.position + clear * inside, inside, max(params.max_distance - clear, 0.0), params.medium_top);
    }
    // What the probes give a face the view enters and one it leaves, through
    // one call: a second would be a second copy of the read of the volume.
    uint wants = 0u;
    if (leaving) wants = any(way.through != 0.0) ? INDIRECT_SPECULAR : 0u;
    else if (lit && !shared) wants = glass_wants(s, true);
    Indirect light = indirect_make(float3(0.0), float3(0.0), g.occlusion);
    light.coat_radiance = float3(0.0);
    [branch]
    if (wants != 0u) light = indirect_lobes(g.position, g.normal, g.view, s, wants, g.occlusion, sheet);
    if (leaving) {
        glass_coverage(p, covered);
        return glass_leave(p, uv, depth, g, m, way, light.radiance);
    }
    if (lit && shared) light = glass_indirect_given(g, s, seen.diffuse, seen.specular, sheet);
    float3 own = g.emission * covered;
    if (lit) own = glass_lit(g, s, seen, indirect_compose(s, light), covered);
    Air_Between air = air_between(uv, length(g.position - frame.camera_position.xyz));
    // Lit blends outside a medium need no scene copy.
    if (MIRAI_GLASS_BLEND || (!(m.transmission > 0.0) && params.medium == 0u)) {
        glass_coverage(p, covered);
        return own * air.kept + (1.0 - covered) * out_color[p].rgb + covered * air.sent;
    }
    // Without a request of the layer there may be no copy, and the pixel still holds what is behind it.
    bool copied = params.medium != 0u || (bits & GBUFFER_GLASS_THROUGH) != 0u;
    float3 sharp = copied ? scene.Load(int3(p, 0)).rgb : finite_or_zero(out_color[p].rgb);
    float4 effect = 0.0;
    float3 behind = sharp;
    if (sheet && params.wet_blend != 0u) {
        effect = wet_effect[p];
        if (covered < 1.0) behind = max(0.0, behind * (1.0 - effect.a) + effect.rgb);
    }
    if (!(covered > 0.0)) return behind;
    behind *= 1.0 - covered;
    float3 through = covered * glass_through(m, g, s);
    if (!material_solid(m)) {
        float3 passed = (1.0 - covered) + through;
        glass_coverage(p, 1.0 - luminance(saturate(passed)));
        float roughness = m.transmission > 0.0 ? g.roughness : 0.0;
        return own * air.kept + behind + scene_through(uv, depth, roughness, sharp, opaque_depth(uv)) * through
            + saturate(1.0 - passed) * air.sent;
    }
    float3 radiance;
    float3 absorbed;
    float3 scattered;
    if (sheet) {
        Sheet_Seen seen = sheet_through(m, g, uv, instance, sharp, effect);
        absorbed = seen.absorbed;
        scattered = seen.scattered;
        radiance = seen.radiance;
    } else {
        float3 exit;
        float3 direction = refract(-g.view, g.normal, 1.0 / m.ior);
        float3 outside = direction;
        float path = solid_exit(m, g, instance, outside, exit);
        absorbed = material_absorption(m, path);
        // Through a top that faces up the view entered at the height of the top.
        scattered = solid_scatter(m, instance, solid_scatters(m) ? solid_around() : float3(0.0), g.position, direction, path, g.normal.y > 0.7 ? g.position.y : SOLID_TOP_UNKNOWN);
        radiance = scene_refracted(exit, outside, depth, g.roughness, uv) * absorbed;
    }
    float3 passed = (1.0 - covered) + absorbed * through;
    glass_coverage(p, 1.0 - luminance(saturate(passed)), sheet && covered >= 0.5);
    return (own + scattered * through) * air.kept + behind + radiance * through + saturate(1.0 - passed) * air.sent;
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 thread : SV_GroupThreadID, uint local : SV_GroupIndex) {
    uint2 tile = group.xy;
    if (params.tile_list != 0u) {
        uint listed = group.y * 65535u + group.x;
        if (listed >= layer_tiles[params.tile_word + 3u]) return;
        uint word = layer_tiles[params.tile_list + listed];
        tile = uint2(word & 0xffffu, word >> 16u);
    }
    int2 corner = int2(tile * uint2(MIRAI_GROUP_X, MIRAI_GROUP_Y));
    if (params.points != 0u) {
        if (local < HELD * HELD) glass_point_hold(corner / 2, local);
        GroupMemoryBarrierWithGroupSync();
    }
    int2 p = corner + int2(thread.xy);
    if (any(p >= int2(frame.resolution))) return;
    float depth = layer_depth.Load(int3(p, 0)).r;
    if (depth <= 0.0) return;
    float2 uv = (float2(p) + 0.5) * frame.inv_resolution;
    out_color[p] = float4(finite_or_zero(glass_composite(p, uv, depth)), 1.0);
}
