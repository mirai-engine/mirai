#ifndef MIRAI_GBUFFER_SLANG
#define MIRAI_GBUFFER_SLANG
#include "scene.slang"

// The material flags of the opaque normal are bits 0..7.
// Relative emission on an opaque surface is visible without lighting the scene
// or contributing to metering (EMISSION_RELATIVE).
#define GBUFFER_EMISSION_RELATIVE 256u

uint gbuffer_normal_pack(float3 normal, uint bits) {
    uint2 q = uint2(int2(round(oct_encode(normal) * 2047.0))) & 4095u;
    uint flags = bits & 255u;
    return q.x | (q.y << 12u) | (flags << 24u);
}
float3 gbuffer_normal_unpack(uint texel) {
    int2 q = int2(uint2(texel << 20u, texel << 8u)) >> 20;
    return oct_decode(float2(q) / 2047.0);
}
// Diffuse transmission and subsurface
// each take 21 bits (weight and tint or radii), stylized shading takes 32.
// Coat normal x fills the first word, y shares the second with fuzz tint
// and coat IOR. Tangent and coat tint fill the third, scalar weights and
// roughness the last. No component crosses a word boundary.
#define MATERIAL_LAYERS_HELD (MATERIAL_LAYER_COAT | MATERIAL_LAYER_FUZZ | MATERIAL_LAYER_ANISOTROPY | MATERIAL_LAYER_DIFFUSE_TRANSMISSION | MATERIAL_LAYER_SUBSURFACE | MATERIAL_LAYER_STYLIZED | MATERIAL_LAYER_HAIR)
uint gbuffer_unorm(float value, uint bits) { return uint(round(saturate(value) * float((1u << bits) - 1u))); }
void gbuffer_put(inout uint4 v, inout uint at, uint value, uint bits) {
    uint word = at >> 5u, shift = at & 31u;
    v[word] |= value << shift;
    at += bits;
}
uint gbuffer_take(uint4 v, inout uint at, uint bits) {
    uint word = at >> 5u, shift = at & 31u;
    uint value = v[word] >> shift;
    at += bits;
    return value & ((1u << bits) - 1u);
}
void gbuffer_put_unorm(inout uint4 v, inout uint at, float value, uint bits) { gbuffer_put(v, at, gbuffer_unorm(value, bits), bits); }
float gbuffer_take_unorm(uint4 v, inout uint at, uint bits) { return float(gbuffer_take(v, at, bits)) / float((1u << bits) - 1u); }
void gbuffer_put_oct(inout uint4 v, inout uint at, float3 n, uint bits) {
    float2 p = oct_encode(n) * 0.5 + 0.5;
    gbuffer_put_unorm(v, at, p.x, bits);
    gbuffer_put_unorm(v, at, p.y, bits);
}
float3 gbuffer_take_oct(uint4 v, inout uint at, uint bits) {
    float x = gbuffer_take_unorm(v, at, bits);
    float y = gbuffer_take_unorm(v, at, bits);
    return oct_decode(float2(x, y) * 2.0 - 1.0);
}
void gbuffer_put_color(inout uint4 v, inout uint at, float3 color, uint3 bits) {
    float3 root = sqrt(saturate(color));
    gbuffer_put_unorm(v, at, root.r, bits.x);
    gbuffer_put_unorm(v, at, root.g, bits.y);
    gbuffer_put_unorm(v, at, root.b, bits.z);
}
float3 gbuffer_take_color(uint4 v, inout uint at, uint3 bits) {
    float3 root;
    root.r = gbuffer_take_unorm(v, at, bits.x);
    root.g = gbuffer_take_unorm(v, at, bits.y);
    root.b = gbuffer_take_unorm(v, at, bits.z);
    return root * root;
}
// The radius of a subsurface along one channel in 5 bits: 0 none, then 31
// steps from SUBSURFACE_RADIUS_LOW to MATERIAL_SUBSURFACE_RADIUS_MAX, each
// the same share wider than the one before.
static const float SUBSURFACE_RADIUS_LOW = 1e-4;
uint subsurface_radius_code(float radius) {
    if (!(radius >= 0.5 * SUBSURFACE_RADIUS_LOW)) return 0u;
    float steps = 30.0 * log2(radius / SUBSURFACE_RADIUS_LOW) / log2(MATERIAL_SUBSURFACE_RADIUS_MAX / SUBSURFACE_RADIUS_LOW);
    return uint(clamp(round(steps), 0.0, 30.0)) + 1u;
}
float subsurface_radius_of(uint code) {
    if (code == 0u) return 0.0;
    return SUBSURFACE_RADIUS_LOW * exp2(float(code - 1u) / 30.0 * log2(MATERIAL_SUBSURFACE_RADIUS_MAX / SUBSURFACE_RADIUS_LOW));
}
uint4 gbuffer_layers_pack(Material_Layers l) {
    if ((l.bits & MATERIAL_LAYERS_HELD) == 0u) return uint4(0u);
    bool scatters = (l.bits & MATERIAL_LAYER_SUBSURFACE) != 0u;
    uint4 v = uint4(0u);
    uint at = 0u;
    if ((l.bits & MATERIAL_LAYER_HAIR) != 0u) {
        gbuffer_put_oct(v, at, l.tangent, 16u);
        gbuffer_put_unorm(v, at, l.hair_scatter, 8u);
        gbuffer_put_unorm(v, at, l.hair_backlit, 8u);
        return v;
    }
    if ((l.bits & MATERIAL_LAYER_STYLIZED) != 0u) {
        gbuffer_put_unorm(v, at, l.stylized_softness, 8u);
        gbuffer_put_color(v, at, l.stylized_shade, uint3(8u, 8u, 8u));
        return v;
    }
    gbuffer_put_unorm(v, at, scatters ? l.subsurface : l.diffuse_transmission, 6u);
    if (scatters) {
        float3 radius = l.subsurface_radius * saturate(l.subsurface_color);
        gbuffer_put(v, at, subsurface_radius_code(radius.r), 5u);
        gbuffer_put(v, at, subsurface_radius_code(radius.g), 5u);
        gbuffer_put(v, at, subsurface_radius_code(radius.b), 5u);
    } else {
        gbuffer_put_color(v, at, l.diffuse_transmission_color, uint3(5u, 5u, 5u));
    }
    gbuffer_put_oct(v, at, l.coat_normal, 11u);
    gbuffer_put_color(v, at, l.fuzz_color, uint3(5u, 5u, 5u));
    gbuffer_put_unorm(v, at, (l.coat_ior - 1.0) * 0.5, 6u);
    gbuffer_put_oct(v, at, l.tangent, 9u);
    gbuffer_put_color(v, at, l.coat_color, uint3(4u, 5u, 5u));
    gbuffer_put_unorm(v, at, l.coat, 7u);
    gbuffer_put_unorm(v, at, l.coat_roughness, 7u);
    gbuffer_put_unorm(v, at, l.anisotropy, 6u);
    gbuffer_put_unorm(v, at, l.fuzz, 6u);
    gbuffer_put_unorm(v, at, l.fuzz_roughness, 6u);
    return v;
}
Material_Layers gbuffer_layers_unpack(uint4 v, uint bits) {
    Material_Layers l = material_layers_none();
    uint held = MATERIAL_LAYERS_HELD;
    l.bits = bits & (held | MATERIAL_LAYER_UNLIT);
    if ((l.bits & held) == 0u) return l;
    uint at = 0u;
    if ((l.bits & MATERIAL_LAYER_HAIR) != 0u) {
        l.tangent = gbuffer_take_oct(v, at, 16u);
        l.hair_scatter = gbuffer_take_unorm(v, at, 8u);
        l.hair_backlit = gbuffer_take_unorm(v, at, 8u);
        return l;
    }
    if ((l.bits & MATERIAL_LAYER_STYLIZED) != 0u) {
        l.stylized_softness = gbuffer_take_unorm(v, at, 8u);
        l.stylized_shade = gbuffer_take_color(v, at, uint3(8u, 8u, 8u));
        return l;
    }
    float share = gbuffer_take_unorm(v, at, 6u);
    if ((bits & MATERIAL_LAYER_SUBSURFACE) != 0u) {
        float3 radius;
        radius.r = subsurface_radius_of(gbuffer_take(v, at, 5u));
        radius.g = subsurface_radius_of(gbuffer_take(v, at, 5u));
        radius.b = subsurface_radius_of(gbuffer_take(v, at, 5u));
        l.subsurface = share;
        l.subsurface_radius = max(radius.r, max(radius.g, radius.b));
        l.subsurface_color = l.subsurface_radius > 0.0 ? radius / l.subsurface_radius : float3(1.0);
    } else {
        l.diffuse_transmission = share;
        l.diffuse_transmission_color = gbuffer_take_color(v, at, uint3(5u, 5u, 5u));
    }
    l.coat_normal = gbuffer_take_oct(v, at, 11u);
    l.fuzz_color = gbuffer_take_color(v, at, uint3(5u, 5u, 5u));
    l.coat_ior = 1.0 + 2.0 * gbuffer_take_unorm(v, at, 6u);
    l.tangent = gbuffer_take_oct(v, at, 9u);
    l.coat_color = gbuffer_take_color(v, at, uint3(4u, 5u, 5u));
    l.coat = gbuffer_take_unorm(v, at, 7u);
    l.coat_roughness = gbuffer_take_unorm(v, at, 7u);
    l.anisotropy = gbuffer_take_unorm(v, at, 6u);
    l.fuzz = gbuffer_take_unorm(v, at, 6u);
    l.fuzz_roughness = gbuffer_take_unorm(v, at, 6u);
    if ((bits & MATERIAL_LAYER_COAT) == 0u) l.coat = 0.0;
    if ((bits & MATERIAL_LAYER_ANISOTROPY) == 0u) l.anisotropy = 0.0;
    if ((bits & MATERIAL_LAYER_FUZZ) == 0u) l.fuzz = 0.0;
    if ((bits & MATERIAL_LAYER_DIFFUSE_TRANSMISSION) == 0u) l.diffuse_transmission = 0.0;
    return l;
}
// Material values passed directly to lighting.
struct Gbuffer_Pixel {
    float3 base_color;
    float metallic;
    float3 normal;
    float roughness;  // widened by specular antialiasing
    float3 f0;
    float f90;        // the grazing reflectance of its specular lobe
    float3 emission;  // render units
    float occlusion;
    uint bits;        // MATERIAL_LAYER_* and GBUFFER_*
    Material_Layers layers;
};

Gbuffer_Pixel surface_pixel(Material_Sample values, float3 normal) {
    Gbuffer_Pixel g;
    g.base_color = saturate(values.base_color);
    g.metallic = values.metallic;
    g.normal = normal;
    g.roughness = values.roughness;
    g.f0 = values.f0;
    g.f90 = values.f90;
    g.emission = values.emission;
    g.occlusion = values.occlusion;
    g.bits = values.layers.bits | (values.emission_relative ? GBUFFER_EMISSION_RELATIVE : 0u);
    g.layers = values.layers;
    return g;
}

// The emission of a pixel that shows in the image but lights nothing and is
// not metered (GBUFFER_EMISSION_RELATIVE); zero for a physical one.
float3 gbuffer_relative_emission(Gbuffer_Pixel g) { return (g.bits & GBUFFER_EMISSION_RELATIVE) != 0u ? g.emission : float3(0.0); }

// The point of a pixel as the lights see it, with its layers.
Shading gbuffer_shading(Gbuffer_Pixel g, Pixel pixel) {
    Shading s = shading_surface(pixel.position, g.normal, -pixel.view, g.base_color, g.metallic, g.roughness, g.f0, g.f90);
    shading_layers(s, g.layers, g.metallic);
    s.footprint = frame.footprint.x + frame.footprint.y * pixel.distance;
    return s;
}

#endif
