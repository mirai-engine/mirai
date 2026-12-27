//! mirai surface Terrain_Layers
// The terrain turns `stylized` on for a source with such a layer (terrain.resident_layers_override).
//! optional layers
//! parameter control {"kind":"texture"}
//! parameter normal {"kind":"texture"}
//! parameter paint {"kind":"texture","srgb":true}
//! parameter layers {"kind":"texture"}
//! parameter piece {"default":[2,2,0,1],"min":0,"max":100000}
//! parameter palette {"default":[0,1,2,3],"min":0,"max":31}
import base;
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

// Every other map follows the shifts and height blend of the base color.
float3 shifted_map(uint index, float2 a, float2 b, float2 dx, float2 dy, float t) {
    float3 value = TERRAIN_SAMPLE(index, t >= 1.0 ? b : a, dx, dy).rgb;
    if (t > 0.0 && t < 1.0) value = lerp(value, TERRAIN_SAMPLE(index, b, dx, dy).rgb, t);
    return value;
}

// The base color (its alpha the height) and the other maps of a layer along
// a projection at one scale. With detile, a slow noise of the world (a
// feature every few repeats) runs through bands, each with a shift of the
// repeats of its own; a point blends the shifts of the two bands it lies
// between, the higher texel (alpha) first: no repeat lines up with the next.
void tiled(Mirai_Surface_Context ctx, Terrain_Layer l, Projection p, float scale,
           out float4 c, out float2 n, out float3 orm) {
    float2 shift = float2(origin_phase(ctx.origin, p.u * scale),
                          origin_phase(ctx.origin, p.v * scale));
    float2 uv = shift + float2(dot(ctx.world_position, p.u), dot(ctx.world_position, p.v)) * scale;
    float2 a = uv, b = uv;
    float fraction = 0.0;
    if (l.detile > 0.0) {
        float k = mirai_noise(ctx, 4.0 / scale) * 8.0;
        int band = int(floor(k));
        fraction = k - float(band);
        a += float2(mirai_cell_value(int3(band, 1, 0)),
                    mirai_cell_value(int3(band, 2, 0))) * l.detile;
        b += float2(mirai_cell_value(int3(band + 1, 1, 0)),
                    mirai_cell_value(int3(band + 1, 2, 0))) * l.detile;
    }
    float widen = ctx.ray ? scale : scale * exp2(ctx.lod);
    float2 dx = float2(dot(ctx.position_dx, p.u), dot(ctx.position_dx, p.v)) * widen;
    float2 dy = float2(dot(ctx.position_dy, p.u), dot(ctx.position_dy, p.v)) * widen;
    c = float4(1.0);
    float t = 0.0;
    if (l.color != 0xffffffffu) {
        c = TERRAIN_SAMPLE(l.color, a, dx, dy);
        if (l.detile > 0.0) {
            float4 other = TERRAIN_SAMPLE(l.color, b, dx, dy);
            t = smoothstep(0.2, 0.8, fraction + 0.5 * (other.a - c.a));
            c = lerp(c, other, t);
        }
    } else if (l.detile > 0.0) {
        t = smoothstep(0.2, 0.8, fraction);
    }
    n = float2(0.5);
    if (l.normal_strength > 0.0) n = shifted_map(l.normal, a, b, dx, dy, t).rg;
    orm = float3(1.0);
    if (l.metallic_roughness != 0xffffffffu)
        orm = shifted_map(l.metallic_roughness, a, b, dx, dy, t);
    if (l.occlusion == 0xffffffffu) orm.r = 1.0;
    else if (l.occlusion != l.metallic_roughness)
        orm.r = shifted_map(l.occlusion, a, b, dx, dy, t).r;
}

// The base color and the normal in the world of a layer: each projection
// turns its normal map onto the surface (whiteout); far away its far tiling
// takes over from its tiling, over an octave of the footprint.
void layer_read(Mirai_Surface_Context ctx, Terrain_Layer l, float3 n, float3 weights,
                out float4 c, out float3 bent, out float3 orm) {
    c = float4(0.0);
    bent = float3(0.0);
    orm = float3(0.0);
    // Without maps every projection reads white and turns no normal.
    if (l.color == 0xffffffffu && l.normal_strength <= 0.0 &&
        l.metallic_roughness == 0xffffffffu && l.occlusion == 0xffffffffu) {
        orm = float3(1.0);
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
        float4 color = float4(0.0);
        float2 map = float2(0.0);
        [loop]
        for (int tiling = far >= 1.0 ? 1 : 0; tiling < 2; tiling++) {
            float share = tiling == 0 ? 1.0 - far : far;
            float4 a;
            float2 b;
            float3 factors;
            tiled(ctx, l, p, tiling == 0 ? l.scale : l.far_scale, a, b, factors);
            orm += (w * share) * factors;
            color += share * a; map += share * b;
            if (far <= 0.0) break;
        }
        c += w * color;
        float3 t = float3(0.0, 0.0, 1.0);
        if (l.normal_strength > 0.0) {
            float2 xy = (map * 2.0 - 1.0) * l.normal_strength;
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
    mhalf3 red = mhalf3(0.0), green = mhalf3(0.0), blue = mhalf3(0.0);
    mhalf3 bent_x = mhalf3(0.0), bent_y = mhalf3(0.0), bent_z = mhalf3(0.0);
    mhalf3 heights = mhalf3(0.0), height_blend = mhalf3(0.0);
    mhalf3 roughness = mhalf3(0.0), metallic = mhalf3(0.0), occlusion = mhalf3(0.0);
    bool3 stylized = bool3(false);
    bool have_variation = false;
    float variation_noise = 0.0;
    [loop]
    for (int i = 0; i < 3; i++) {
        bool3 at = int3(0, 1, 2) == i;
        if (dot(float3(at), share) <= 0.0) continue;
        Terrain_Layer layer = terrain_layer(p.layers, uint(dot(float3(at), float3(layers))));
        height_blend = select(at, mhalf3(layer.height_blend), height_blend);
        stylized = select(at, bool3(layer.stylized), stylized);
        float4 c;
        float3 bent, orm;
        layer_read(ctx, layer, n, weights, c, bent, orm);
        roughness = select(at, mhalf3(layer.roughness * orm.g), roughness);
        metallic = select(at, mhalf3(layer.metallic * orm.b), metallic);
        occlusion = select(at, mhalf3(lerp(1.0, orm.r, layer.occlusion_strength)), occlusion);
        // The alpha of the base color map is the height of the layer.
        heights = select(at, mhalf3(c.a), heights);
        // Whiteout adds the surface slope before the final normalization.
        mhalf3 direction = mhalf3(clamp(bent, -MHALF_MAX, MHALF_MAX));
        bent_x = select(at, direction.xxx, bent_x);
        bent_y = select(at, direction.yyy, bent_y);
        bent_z = select(at, direction.zzz, bent_z);
        float shade = 1.0;
        if (layer.variation > 0.0) {
            if (!have_variation) {
                variation_noise = 0.6 * mirai_noise(ctx, 31.0) + 0.4 * mirai_noise(ctx, 97.0);
                have_variation = true;
            }
            shade = lerp(1.0, 0.75 + 0.5 * variation_noise, layer.variation);
        }
        mhalf3 albedo = mhalf3(min(c.rgb * layer.tint * shade, MHALF_MAX));
        red = select(at, albedo.rrr, red);
        green = select(at, albedo.ggg, green);
        blue = select(at, albedo.bbb, blue);
    }
    float3 blend = terrain_height_blend(float4(share, 0.0), float4(heights, 0.0),
                                        float4(height_blend, 0.0)).xyz;
    float3 color = float3(dot(blend, float3(red)), dot(blend, float3(green)),
                          dot(blend, float3(blue)));
    float3 normal = float3(dot(blend, float3(bent_x)), dot(blend, float3(bent_y)),
                           dot(blend, float3(bent_z)));
    s.normal = normalize(dot(normal, normal) > 1e-12 ? normal : n);
    // The colors of a Mesh source and what is painted tint the layers, as they tint a material.
    s.base_color = color * ctx.vertex_color.rgb * paint.rgb;
    float neutral = float(PAINT_ROUGHNESS_NEUTRAL);
    s.roughness = saturate(dot(blend, float3(roughness)) + (paint.a * 255.0 - neutral) /
                          (255.0 - neutral));
    s.metallic = dot(blend, float3(metallic));
    s.occlusion = dot(blend, float3(occlusion));
    if (any(stylized)) {
        // The others weigh as a softness and a shade of 1, which is their own diffuse
        // light: the look fades with no step where a layer comes in.
        float3 painted = blend * float3(stylized);
        float4 look = float4(1.0 - (painted.x + painted.y + painted.z));
        [ForceUnroll]
        for (int i = 0; i < 3; i++) {
            if (stylized[i]) look += painted[i] * terrain_layer_look(p.layers, layers[i]);
        }
        s.stylized = true;
        s.stylized_shade = look.rgb;
        s.stylized_softness = look.a;
    }
    return s;
}
}
