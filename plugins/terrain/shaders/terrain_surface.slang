//! mirai constant LAYERS_TEXELS int ../runtime/layers.odin
//! mirai constant WEIGHT_FULL int ../runtime/layers.odin
//! mirai constant WEIGHT_LAYER_BITS int ../runtime/layers.odin
//! mirai constant WEIGHT_VALUES_SHIFT int ../runtime/layers.odin
//! mirai constant PAINT_ROUGHNESS_NEUTRAL int ../runtime/paint.odin
// What a piece of a terrain shows between its vertices (terrain.Surface_Maps):
// the weights of the layers of each of its samples, its normal and its
// paint, read texel by texel and blended between the four around a point,
// and the table of the layers of its source
// (terrain.layers_table), a row of LAYERS_TEXELS texels each. None of them
// streams: Terrain_Layers, Terrain_Weights and terrain_displace.comp load them
// texel by texel alike, and a stage without the program API defines
// TERRAIN_TEXEL.
#ifndef TERRAIN_SURFACE_SLANG
#define TERRAIN_SURFACE_SLANG
#include <constants/plugins/terrain.slang>
#ifndef TERRAIN_TEXEL
#define TERRAIN_TEXEL(texture, texel) mirai_load_texture(texture, texel)
#endif

// The four bytes of a texel of a map, as the terrain wrote them.
uint terrain_word(float4 texel) {
    uint4 b = uint4(round(saturate(texel) * 255.0));
    return b.x | (b.y << 8u) | (b.z << 16u) | (b.w << 24u);
}

// The layers that weigh most at a point, their weights adding up to 1, from
// the heaviest; a layer past count has no weight.
struct Terrain_Mix {
    uint4 layers;
    float4 weights;
};

// The texel of a map of size texels at the low corner of the four around
// texel coordinates at, and where at lies between them.
int2 terrain_corner(float2 size, float2 at, out float2 f) {
    float2 p = clamp(at, float2(0.0), size - 1.0);
    int2 low = int2(min(floor(p), max(size - 2.0, float2(0.0))));
    f = p - float2(low);
    return low;
}

// A map of a piece of size texels at texel coordinates at, bilinear between
// its four texels around, as the weights are.
float4 terrain_map_at(uint map, float2 size, float2 at) {
    float2 f;
    int2 low = terrain_corner(size, at, f);
    int2 last = int2(size) - 1;
    float4 a = TERRAIN_TEXEL(map, low), b = TERRAIN_TEXEL(map, min(low + int2(1, 0), last));
    float4 c = TERRAIN_TEXEL(map, min(low + int2(0, 1), last)), d = TERRAIN_TEXEL(map, min(low + 1, last));
    return lerp(lerp(a, b, f.x), lerp(c, d, f.x), f.y);
}

float3 terrain_amounts(uint word) {
    float first = float(word >> uint(WEIGHT_VALUES_SHIFT) & 255u);
    float second = float(word >> uint(WEIGHT_VALUES_SHIFT + 8) & 255u);
    return float3(first, second, max(float(WEIGHT_FULL) - first - second, 0.0));
}

// Bilinear weights at a point of the control map, in texels. A positive layer
// occurs at most once per texel (weights_quantize). At its first positive
// slot, add its shares from all later corners in order before ranking it.
Terrain_Mix terrain_weights_at(uint control, float2 size, float2 at) {
    float2 f;
    int2 low = terrain_corner(size, at, f);
    uint4 words;
    float4 shares;
    [ForceUnroll]
    for (int corner = 0; corner < 4; corner++) {
        int2 offset = int2(corner & 1, corner >> 1);
        shares[corner] = (offset.x == 1 ? f.x : 1.0 - f.x) *
                         (offset.y == 1 ? f.y : 1.0 - f.y) / float(WEIGHT_FULL);
        words[corner] = terrain_word(TERRAIN_TEXEL(control, min(low + offset, int2(size) - 1)));
    }
    Terrain_Mix m;
    m.weights = float4(-1.0);
    m.layers = uint4(0u);
    uint seen = 0u;
    uint mask = (1u << uint(WEIGHT_LAYER_BITS)) - 1u;
    [ForceUnroll]
    for (int corner = 0; corner < 4; corner++) {
        uint ids = words[corner];
        float3 weights = terrain_amounts(ids) * shares[corner];
        [loop]
        for (int slot = 0; slot < 3; slot++) {
            // Slots descend within a texel. Only the first four candidates
            // can contribute zero-weight padding to a sparse mix.
            if (3 * corner + slot >= 4 && weights.x <= 0.0) break;
            uint layer = ids & mask;
            ids >>= uint(WEIGHT_LAYER_BITS);
            precise float weight = weights.x;
            weights = weights.yzx;
            uint bit = 1u << layer;
            if (weight > 0.0 && (seen & bit) == 0u) {
                seen |= bit;
                [ForceUnroll]
                for (int j = corner + 1; j < 4; j++) {
                    uint word = words[j];
                    uint3 other = uint3(word, word >> uint(WEIGHT_LAYER_BITS),
                                        word >> uint(2 * WEIGHT_LAYER_BITS)) & mask;
                    weight += shares[j] * dot(float3(other == layer), terrain_amounts(word));
                }
            } else {
                weight = 0.0;
            }
            // Strict insertion keeps earlier slots first on ties.
            if (weight > m.weights.w) {
                bool4 before = weight > m.weights;
                bool4 shift = bool4(false, before.xyz);
                m.weights = select(shift, m.weights.xxyz,
                                   select(before, float4(weight), m.weights));
                m.layers = select(shift, m.layers.xxyz,
                                  select(before, uint4(layer), m.layers));
            }
        }
    }
    float total = m.weights.x + m.weights.y + m.weights.z + m.weights.w;
    m.weights = total > 0.0 ? m.weights / total : float4(1.0, 0.0, 0.0, 0.0);
    return m;
}

// A layer of the table of its source (terrain.layers_table), with what a
// point reads of it already worked out there.
struct Terrain_Layer {
    uint color;            // its base color map, the alpha its height; INVALID: none
    uint normal;           // its normal map
    uint metallic_roughness;
    uint occlusion;
    float occlusion_strength;
    float3 tint;           // the base color of its material
    float roughness;
    float metallic;
    float height_blend;
    float detile;
    float variation;
    float scale;           // repeats a metre
    bool stylized;         // its material is (terrain_layer_look)
    float far_scale;       // far away; 0: scale everywhere
    float normal_strength; // 0 without a normal map
    float far_bias;        // how far its far tiling has taken over, less log2 of the footprint in metres
};
Terrain_Layer terrain_layer(uint table, uint layer) {
    int y = int(layer);
    Terrain_Layer l;
    l.color = terrain_word(TERRAIN_TEXEL(table, int2(0, y)));
    l.normal = terrain_word(TERRAIN_TEXEL(table, int2(1, y)));
    float4 values = TERRAIN_TEXEL(table, int2(2, y));
    l.tint = values.rgb;
    l.roughness = values.a;
    float4 more = TERRAIN_TEXEL(table, int2(3, y));
    l.metallic = more.x; l.height_blend = more.y; l.detile = more.z; l.variation = more.w;
    float scale = asfloat(terrain_word(TERRAIN_TEXEL(table, int2(4, y))));
    l.scale = abs(scale);
    l.stylized = scale < 0.0;
    l.far_scale = asfloat(terrain_word(TERRAIN_TEXEL(table, int2(5, y))));
    l.normal_strength = asfloat(terrain_word(TERRAIN_TEXEL(table, int2(6, y))));
    l.far_bias = asfloat(terrain_word(TERRAIN_TEXEL(table, int2(7, y))));
    l.metallic_roughness = terrain_word(TERRAIN_TEXEL(table, int2(9, y)));
    l.occlusion = terrain_word(TERRAIN_TEXEL(table, int2(10, y)));
    l.occlusion_strength = asfloat(terrain_word(TERRAIN_TEXEL(table, int2(11, y))));
    return l;
}
// The shade (rgb) and the softness of a stylized layer.
float4 terrain_layer_look(uint table, uint layer) { return TERRAIN_TEXEL(table, int2(8, int(layer))); }
#endif
