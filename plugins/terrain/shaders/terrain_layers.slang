//! mirai surface Terrain_Layers
//! parameter control {"kind":"texture"}
//! parameter normal {"kind":"texture"}
//! parameter paint {"kind":"texture","srgb":true}
//! parameter layers {"kind":"texture"}
//! parameter piece {"default":[2,2,0,1],"min":0,"max":100000}
//! parameter palette {"default":[0,1,2,3],"min":0,"max":31}
#include "terrain_blend.slang"
#include "terrain_projection.slang"
#include "terrain_surface.slang"
// A stage that evaluates the layers outside a program (the tests of the
// plugin) defines TERRAIN_SAMPLE, as it defines TERRAIN_TEXEL.
#ifndef TERRAIN_SAMPLE
#define TERRAIN_SAMPLE(index, uv, dx, dy) mirai_sample_texture_grad(index, uv, dx, dy)
#endif
namespace Terrain_Layers {
// The terrain plugin fills these: the maps of each piece (control, normal and
// paint, terrain.Surface_Maps) and piece, their size in texels, 1 in z for a
// piece of a Volume, which carries the weights of the four layers of its
// palette in uv0 and uv1 instead, and the metres of a texel in w; layers, the
// table of the layers of its source. uv0 is the place over the maps, in
// texels over their size (0 to 1).
struct Parameters {
    uint control;uint normal;uint paint;uint layers;
    float4 piece;float4 palette;
};

// A texture laid along a projection at scale repeats a metre, shifted by
// offset repeats, filtered by the footprint of the point.
float4 projected(Mirai_Surface_Context ctx, uint index, Projection p, float scale, float2 offset) {
    float2 shift = float2(origin_phase(ctx.origin, p.u * scale), origin_phase(ctx.origin, p.v * scale));
    float2 uv = shift + float2(dot(ctx.world_position, p.u), dot(ctx.world_position, p.v)) * scale + offset;
    float widen = ctx.ray ? scale : scale * exp2(ctx.lod);
    float2 dx = float2(dot(ctx.position_dx, p.u), dot(ctx.position_dx, p.v)) * widen;
    float2 dy = float2(dot(ctx.position_dy, p.u), dot(ctx.position_dy, p.v)) * widen;
    return TERRAIN_SAMPLE(index, uv, dx, dy);
}

// The base color (its alpha the height) and the normal map of a layer along
// a projection at one scale. With detile, a slow noise of the world (a
// feature every few repeats) runs through bands, each with a shift of the
// repeats of its own; a point blends the shifts of the two bands it lies
// between, the higher texel (alpha) first: no repeat lines up with the next.
void tiled(Mirai_Surface_Context ctx, Terrain_Layer l, Projection p, float scale, out float4 c, out float4 n) {
    if (l.detile <= 0.0) {
        c = projected(ctx, l.color, p, scale, float2(0.0));
        n = l.normal_strength > 0.0 ? projected(ctx, l.normal, p, scale, float2(0.0)) : float4(0.5, 0.5, 1.0, 1.0);
        return;
    }
    float k = mirai_noise(ctx, 4.0 / scale) * 8.0;
    int band = int(floor(k));
    float2 a = float2(mirai_cell_value(int3(band, 1, 0)), mirai_cell_value(int3(band, 2, 0))) * l.detile;
    float2 b = float2(mirai_cell_value(int3(band + 1, 1, 0)), mirai_cell_value(int3(band + 1, 2, 0))) * l.detile;
    float4 ca = projected(ctx, l.color, p, scale, a), cb = projected(ctx, l.color, p, scale, b);
    float t = smoothstep(0.2, 0.8, k - float(band) + 0.5 * (cb.a - ca.a));
    c = lerp(ca, cb, t);
    n = l.normal_strength > 0.0 ? lerp(projected(ctx, l.normal, p, scale, a), projected(ctx, l.normal, p, scale, b), t) : float4(0.5, 0.5, 1.0, 1.0);
}

// The base color and the normal in the world of a layer: each projection
// turns its normal map onto the surface (whiteout); far away its far tiling
// takes over from its tiling, over an octave of the footprint.
void layer_read(Mirai_Surface_Context ctx, Terrain_Layer l, float3 n, float3 weights, out float4 c, out float3 bent) {
    c = float4(0.0);
    bent = float3(0.0);
    // Without maps every projection reads white and turns no normal.
    if (l.color == 0xffffffffu && (l.normal_strength <= 0.0 || l.normal == 0xffffffffu)) {
        c = float4(1.0);
        bent = n;
        return;
    }
    float footprint = max(length(ctx.position_dx), length(ctx.position_dy));
    float far = l.far_scale > 0.0 ? saturate(log2(footprint) + l.far_bias) : 0.0;
    [loop]
    for (int which = 0; which < 3; which++) {
        float w = which == 0 ? weights.x : which == 1 ? weights.y : weights.z;
        if (w <= 0.0) continue;
        Projection p = projection(which, n);
        float4 color = float4(0.0), map = float4(0.0);
        [loop]
        for (int tiling = 0; tiling < 2; tiling++) {
            float share = tiling == 0 ? 1.0 - far : far;
            if (share <= 0.0) continue;
            float4 a, b;
            tiled(ctx, l, p, tiling == 0 ? l.scale : l.far_scale, a, b);
            color += share * a; map += share * b;
        }
        c += w * color;
        float3 t = float3(0.0, 0.0, 1.0);
        if (l.normal_strength > 0.0) {
            float2 xy = (map.rg * 2.0 - 1.0) * l.normal_strength;
            t = float3(xy, sqrt(saturate(1.0 - dot(xy, xy))));
        }
        float3 r = float3(t.x + dot(n, p.u), t.y + dot(n, p.up), abs(t.z) * dot(n, p.axis));
        bent += w * (r.x * p.u + r.y * p.up + r.z * p.axis);
    }
}

// A normal of the space of the object in the world.
float3 object_normal(Mirai_Surface_Context ctx, float3 n) {
    float3 w = n.x * ctx.object_x / max(dot(ctx.object_x, ctx.object_x), 1e-30) + n.y * ctx.object_y / max(dot(ctx.object_y, ctx.object_y), 1e-30) + n.z * ctx.object_z / max(dot(ctx.object_z, ctx.object_z), 1e-30);
    return dot(w, w) > 1e-30 ? normalize(w) : ctx.normal;
}

Mirai_Surface evaluate(Mirai_Surface_Context ctx, Parameters p) {
    Mirai_Surface s = mirai_surface_default(ctx);
    Terrain_Mix mix;
    float3 n = ctx.normal;
    float4 paint = float4(1.0, 1.0, 1.0, float(PAINT_ROUGHNESS_NEUTRAL) / 255.0);
    if (p.piece.z > 0.5 || p.control == 0xffffffffu) {
        // A piece of a Volume: the layers of its palette, their weights in its vertices.
        float4 w = max(float4(ctx.uv0, ctx.uv1), float4(0.0));
        float total = w.x + w.y + w.z + w.w;
        w = total > 0.0 ? w / total : float4(1.0, 0.0, 0.0, 0.0);
        mix.layers = uint4(p.palette + 0.5);
        mix.weights = w;
    } else {
        float2 size = max(p.piece.xy, float2(1.0));
        float2 at = ctx.uv0 * size;
        mix = terrain_weights_at(p.control, size, at);
        n = object_normal(ctx, terrain_map_at(p.normal, size, at).rgb * 2.0 - 1.0);
        if (p.paint != 0xffffffffu) paint = terrain_map_at(p.paint, size, at);
    }
    float3 weights = projection_weights(p.piece.z > 0.5 ? ctx.vertex_normal : n, ctx.ray);
    float4 shown = terrain_heaviest(mix.weights);
    // A fourth never shows (terrain_heaviest): the slot of a layer that does
    // not takes the fourth, and three are read.
    int none = shown.w <= 0.0 ? 3 : shown.z <= 0.0 ? 2 : shown.y <= 0.0 ? 1 : 0;
    bool3 moved = int3(0, 1, 2) == none;
    float3 share = select(moved, shown.www, shown.xyz);
    uint3 layers = select(moved, mix.layers.www, mix.layers.xyz);
    // What each layer gives, a component of each for each slot: one layer is
    // read at a time, so only its samples are live, and what it gives waits
    // for the blend of their heights. A component is picked by a mask, since
    // an array indexed in the loop would be held in memory.
    float3 red = float3(0.0), green = float3(0.0), blue = float3(0.0);
    float3 bent_x = float3(0.0), bent_y = float3(0.0), bent_z = float3(0.0);
    float3 heights = float3(0.0), height_blend = float3(0.0), roughness = float3(0.0), metallic = float3(0.0);
    [loop]
    for (int i = 0; i < 3; i++) {
        float3 at = float3(int3(0, 1, 2) == i);
        if (dot(at, share) <= 0.0) continue;
        Terrain_Layer layer = terrain_layer(p.layers, uint(dot(at, float3(layers))));
        float4 c;
        float3 bent;
        layer_read(ctx, layer, n, weights, c, bent);
        float shade = 1.0;
        if (layer.variation > 0.0) shade = lerp(1.0, 0.75 + 0.5 * (0.6 * mirai_noise(ctx, 31.0) + 0.4 * mirai_noise(ctx, 97.0)), layer.variation);
        float3 albedo = c.rgb * layer.tint * shade;
        red += at * albedo.r; green += at * albedo.g; blue += at * albedo.b;
        bent_x += at * bent.x; bent_y += at * bent.y; bent_z += at * bent.z;
        // The alpha of the base color map is the height of the layer.
        heights += at * c.a;
        height_blend += at * layer.height_blend;
        roughness += at * layer.roughness;
        metallic += at * layer.metallic;
    }
    float3 blend = terrain_height_blend(float4(share, 0.0), float4(heights, 0.0), float4(height_blend, 0.0)).xyz;
    float3 color = float3(dot(blend, red), dot(blend, green), dot(blend, blue));
    float3 normal = float3(dot(blend, bent_x), dot(blend, bent_y), dot(blend, bent_z));
    s.normal = normalize(dot(normal, normal) > 1e-12 ? normal : n);
    // The colors of a Mesh source and what is painted tint the layers, as they tint a material.
    s.base_color = color * ctx.vertex_color.rgb * paint.rgb;
    s.roughness = saturate(dot(blend, roughness) + (paint.a * 255.0 - float(PAINT_ROUGHNESS_NEUTRAL)) / (255.0 - float(PAINT_ROUGHNESS_NEUTRAL)));
    s.metallic = dot(blend, metallic);
    return s;
}
}
