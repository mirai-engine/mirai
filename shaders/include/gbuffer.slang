// The G-buffer as the passes after the geometry read it: what
// gbuffer_output.slang encodes is decoded here alone. A pass defines the slots
// it binds the targets it reads to before it includes this:
//   GBUFFER_ALBEDO   RGBA8 sRGB: base color, a metallic
//   GBUFFER_NORMAL   RG16: the shading normal, octahedral
//   GBUFFER_SURFACE  RGBA8: roughness widened by specular antialiasing,
//                    occlusion, and the normal of the triangle, octahedral
// The emission is in the image, in render units, where the light is added to
// it. What a pixel has past those is in the extra target, which is bound for
// every pass and holds 0 for most pixels: what it reflects at normal and
// grazing incidence where its color and metallic do not say it, the bits of
// its layers (MATERIAL_LAYER_*) and their values. The views target
// (pixel_view) is bound too, and the linear depth keeps its own decoders
// (depth.slang). The motion target (RG16F, the offset of each pixel to the
// previous frame in UV) is bound by the passes that read it.
#ifndef MIRAI_GBUFFER_SLANG
#define MIRAI_GBUFFER_SLANG
#include "scene.slang"
#include "pixel.slang"

float2 gbuffer_normal_pack(float3 normal) { return oct_encode(normal) * 0.5 + 0.5; }
float3 gbuffer_normal_unpack(float2 texel) { return oct_decode(texel * 2.0 - 1.0); }
// Of the triangle, in 8 bits an axis: what faces along an axis of the world is exact.
float2 gbuffer_face_pack(float3 face) { return (oct_encode(face) * 127.0 + 127.0) / 255.0; }
float3 gbuffer_face_unpack(float2 texel) { return oct_decode((texel * 255.0 - 127.0) / 127.0); }

// The bits of the first word of the extra target besides the layers of the material (MATERIAL_LAYER_*).
// Its emission is relative to the exposure (EMISSION_RELATIVE): it shows in
// the image, but neither lights the scene nor is metered.
#define GBUFFER_EMISSION_RELATIVE 128u
// It holds what the pixel reflects: without it, a dielectric of the default IOR or the metal of its color.
#define GBUFFER_REFLECTANCE 256u
#define GBUFFER_HEAD_BITS 9u

// The extra target (RGBA32 uint): its 128 bits in this order, from the low
// bits of x up, each value in as many bits as it says, and only what its head
// says it has: the head (GBUFFER_HEAD_BITS); the reflectance at normal
// incidence as square roots and at grazing (8 each); of a coat, its normal
// (octahedral, 11 an axis), weight, roughness and IOR ((ior - 1) / 2) (7, 7 and
// 6) and color (4, 5, 5); of a fuzz, its weight and roughness (6 each) and
// color (5 a channel); of an anisotropy, its tangent (octahedral, 9 an axis)
// and amount (6); of a diffuse transmission or, in its place, a subsurface,
// its weight (6) and color, or the radius of each channel
// (subsurface_radius_code), 5 a channel. A stylized pixel, which has none of
// the others, holds its softness (8) and shade (8 a channel). Colors are as
// their square roots. What does not fit in the 128 bits after what comes
// before it is left out, its bit too.
// The layers whose values it holds.
#define MATERIAL_LAYERS_HELD (MATERIAL_LAYER_COAT | MATERIAL_LAYER_FUZZ | MATERIAL_LAYER_ANISOTROPY | MATERIAL_LAYER_DIFFUSE_TRANSMISSION | MATERIAL_LAYER_SUBSURFACE | MATERIAL_LAYER_STYLIZED)
#define GBUFFER_COAT_BITS 56u
#define GBUFFER_FUZZ_BITS 27u
#define GBUFFER_ANISOTROPY_BITS 24u
#define GBUFFER_TRANSMISSION_BITS 21u
uint gbuffer_unorm(float value, uint bits) { return uint(round(saturate(value) * float((1u << bits) - 1u))); }
// `bits` of `value` at bit `at` of the 128, which may cross from one word into the next.
void gbuffer_put(inout uint4 v, inout uint at, uint value, uint bits) {
    uint word = at >> 5u, shift = at & 31u;
    uint low = value << shift, high = shift + bits > 32u ? value >> (32u - shift) : 0u;
    v |= uint4(word == 0u ? low : 0u, word == 1u ? low : word == 0u ? high : 0u, word == 2u ? low : word == 1u ? high : 0u, word == 3u ? low : word == 2u ? high : 0u);
    at += bits;
}
uint gbuffer_take(uint4 v, inout uint at, uint bits) {
    uint word = at >> 5u, shift = at & 31u;
    uint value = v[word] >> shift;
    if (shift + bits > 32u) value |= v[word + 1u] << (32u - shift);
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

// What the color and metallic of a pixel say it reflects.
bool reflectance_plain(float3 base_color, float metallic, float3 f0, float f90) {
    float3 plain = specular_f0(base_color, metallic);
    return all(abs(f0 - plain) <= float3(1.0 / 255.0)) && f90 >= 254.0 / 255.0;
}

uint4 gbuffer_extra_pack(float3 base_color, float metallic, float3 f0, float f90, bool relative, Material_Layers l) {
    uint bits = material_layers_allowed(l.bits & (MATERIAL_LAYERS_HELD | MATERIAL_LAYER_UNLIT));
    uint4 v = uint4(0u);
    bool reflects = !reflectance_plain(base_color, metallic, f0, f90);
    if (bits == 0u && !relative && !reflects) return v;
    uint room = 128u - GBUFFER_HEAD_BITS - (reflects ? 32u : 0u);
    if ((bits & MATERIAL_LAYER_STYLIZED) != 0u) bits = MATERIAL_LAYER_STYLIZED;
    if ((bits & MATERIAL_LAYER_COAT) != 0u) room -= GBUFFER_COAT_BITS;
    if ((bits & MATERIAL_LAYER_FUZZ) != 0u) {
        if (room >= GBUFFER_FUZZ_BITS) room -= GBUFFER_FUZZ_BITS; else bits &= ~MATERIAL_LAYER_FUZZ;
    }
    if ((bits & MATERIAL_LAYER_ANISOTROPY) != 0u) {
        if (room >= GBUFFER_ANISOTROPY_BITS) room -= GBUFFER_ANISOTROPY_BITS; else bits &= ~MATERIAL_LAYER_ANISOTROPY;
    }
    uint thin = MATERIAL_LAYER_DIFFUSE_TRANSMISSION | MATERIAL_LAYER_SUBSURFACE;
    if ((bits & thin) != 0u && room < GBUFFER_TRANSMISSION_BITS) bits &= ~thin;
    uint at = 0u;
    gbuffer_put(v, at, bits | (relative ? GBUFFER_EMISSION_RELATIVE : 0u) | (reflects ? GBUFFER_REFLECTANCE : 0u), GBUFFER_HEAD_BITS);
    if (reflects) {
        gbuffer_put_color(v, at, f0, uint3(8u, 8u, 8u));
        gbuffer_put_unorm(v, at, f90, 8u);
    }
    if ((bits & MATERIAL_LAYER_STYLIZED) != 0u) {
        gbuffer_put_unorm(v, at, l.stylized_softness, 8u);
        gbuffer_put_color(v, at, l.stylized_shade, uint3(8u, 8u, 8u));
        return v;
    }
    if ((bits & MATERIAL_LAYER_COAT) != 0u) {
        gbuffer_put_oct(v, at, l.coat_normal, 11u);
        gbuffer_put_unorm(v, at, l.coat, 7u);
        gbuffer_put_unorm(v, at, l.coat_roughness, 7u);
        gbuffer_put_unorm(v, at, (l.coat_ior - 1.0) * 0.5, 6u);
        gbuffer_put_color(v, at, l.coat_color, uint3(4u, 5u, 5u));
    }
    if ((bits & MATERIAL_LAYER_FUZZ) != 0u) {
        gbuffer_put_unorm(v, at, l.fuzz, 6u);
        gbuffer_put_unorm(v, at, l.fuzz_roughness, 6u);
        gbuffer_put_color(v, at, l.fuzz_color, uint3(5u, 5u, 5u));
    }
    if ((bits & MATERIAL_LAYER_ANISOTROPY) != 0u) {
        gbuffer_put_oct(v, at, l.tangent, 9u);
        gbuffer_put_unorm(v, at, l.anisotropy, 6u);
    }
    if ((bits & MATERIAL_LAYER_SUBSURFACE) != 0u) {
        float3 radius = l.subsurface_radius * saturate(l.subsurface_color);
        gbuffer_put_unorm(v, at, l.subsurface, 6u);
        gbuffer_put(v, at, subsurface_radius_code(radius.r), 5u);
        gbuffer_put(v, at, subsurface_radius_code(radius.g), 5u);
        gbuffer_put(v, at, subsurface_radius_code(radius.b), 5u);
    } else if ((bits & MATERIAL_LAYER_DIFFUSE_TRANSMISSION) != 0u) {
        gbuffer_put_unorm(v, at, l.diffuse_transmission, 6u);
        gbuffer_put_color(v, at, l.diffuse_transmission_color, uint3(5u, 5u, 5u));
    }
    return v;
}

// What the extra target says of a pixel of that color and metallic.
struct Gbuffer_Extra { uint bits; float3 f0; float f90; Material_Layers layers; };
Gbuffer_Extra gbuffer_extra_unpack(uint4 v, float3 base_color, float metallic) {
    Gbuffer_Extra e;
    e.bits = 0u;
    e.f0 = specular_f0(base_color, metallic);
    e.f90 = 1.0;
    Material_Layers l = material_layers_none();
    if (v.x != 0u) {
        uint at = 0u;
        e.bits = gbuffer_take(v, at, GBUFFER_HEAD_BITS);
        if ((e.bits & GBUFFER_REFLECTANCE) != 0u) {
            e.f0 = gbuffer_take_color(v, at, uint3(8u, 8u, 8u));
            e.f90 = gbuffer_take_unorm(v, at, 8u);
        }
        l.bits = material_layers_allowed(e.bits & (MATERIAL_LAYERS_HELD | MATERIAL_LAYER_UNLIT));
        if ((l.bits & MATERIAL_LAYER_STYLIZED) != 0u) {
            l.stylized_softness = gbuffer_take_unorm(v, at, 8u);
            l.stylized_shade = gbuffer_take_color(v, at, uint3(8u, 8u, 8u));
        } else {
            if ((l.bits & MATERIAL_LAYER_COAT) != 0u) {
                l.coat_normal = gbuffer_take_oct(v, at, 11u);
                l.coat = gbuffer_take_unorm(v, at, 7u);
                l.coat_roughness = gbuffer_take_unorm(v, at, 7u);
                l.coat_ior = 1.0 + 2.0 * gbuffer_take_unorm(v, at, 6u);
                l.coat_color = gbuffer_take_color(v, at, uint3(4u, 5u, 5u));
            }
            if ((l.bits & MATERIAL_LAYER_FUZZ) != 0u) {
                l.fuzz = gbuffer_take_unorm(v, at, 6u);
                l.fuzz_roughness = gbuffer_take_unorm(v, at, 6u);
                l.fuzz_color = gbuffer_take_color(v, at, uint3(5u, 5u, 5u));
            }
            if ((l.bits & MATERIAL_LAYER_ANISOTROPY) != 0u) {
                l.tangent = gbuffer_take_oct(v, at, 9u);
                l.anisotropy = gbuffer_take_unorm(v, at, 6u);
            }
            if ((l.bits & MATERIAL_LAYER_SUBSURFACE) != 0u) {
                l.subsurface = gbuffer_take_unorm(v, at, 6u);
                float3 radius;
                radius.r = subsurface_radius_of(gbuffer_take(v, at, 5u));
                radius.g = subsurface_radius_of(gbuffer_take(v, at, 5u));
                radius.b = subsurface_radius_of(gbuffer_take(v, at, 5u));
                l.subsurface_radius = max(radius.r, max(radius.g, radius.b));
                l.subsurface_color = l.subsurface_radius > 0.0 ? radius / l.subsurface_radius : float3(1.0);
            } else if ((l.bits & MATERIAL_LAYER_DIFFUSE_TRANSMISSION) != 0u) {
                l.diffuse_transmission = gbuffer_take_unorm(v, at, 6u);
                l.diffuse_transmission_color = gbuffer_take_color(v, at, uint3(5u, 5u, 5u));
            }
        }
    }
    e.layers = l;
    return e;
}
[[vk::binding(SLOT_EXTRA, 0)]] Texture2D<uint4> gbuffer_extra_target : register(MIRAI_REGISTER(t, SLOT_EXTRA), space0);
// Whether the emission of a pixel is relative to the exposure: it lights
// nothing and is not metered.
bool gbuffer_relative(int2 p) { return (gbuffer_extra_target.Load(int3(p, 0)).x & GBUFFER_EMISSION_RELATIVE) != 0u; }

#ifdef GBUFFER_NORMAL
[[vk::binding(GBUFFER_NORMAL, 0)]] Texture2D<float4> gbuffer_normal_target : register(MIRAI_REGISTER(t, GBUFFER_NORMAL), space0);
float3 gbuffer_normal(int2 p) { return gbuffer_normal_unpack(gbuffer_normal_target.Load(int3(p, 0)).xy); }
#endif
#ifdef GBUFFER_SURFACE
[[vk::binding(GBUFFER_SURFACE, 0)]] Texture2D<float4> gbuffer_surface_target : register(MIRAI_REGISTER(t, GBUFFER_SURFACE), space0);
float gbuffer_roughness(int2 p) { return gbuffer_surface_target.Load(int3(p, 0)).x; }
// The normal of the triangle of a pixel.
float3 gbuffer_face(int2 p) { return gbuffer_face_unpack(gbuffer_surface_target.Load(int3(p, 0)).zw); }
#endif
#if defined(GBUFFER_NORMAL) && defined(GBUFFER_SURFACE)
// The shading normal in xyz and its roughness in w.
float4 gbuffer_normal_roughness(int2 p) { return float4(gbuffer_normal(p), gbuffer_roughness(p)); }
#endif
#ifdef GBUFFER_ALBEDO
[[vk::binding(GBUFFER_ALBEDO, 0)]] Texture2D<float4> gbuffer_albedo_target : register(MIRAI_REGISTER(t, GBUFFER_ALBEDO), space0);
#endif

// A pixel of the G-buffer.
struct Gbuffer_Pixel {
    float3 base_color;
    float metallic;
    float3 normal;
    float3 face;      // the normal of its triangle
    float roughness;  // widened by specular antialiasing
    float occlusion;
    float3 f0;
    float f90;        // the grazing reflectance of its specular lobe
    uint bits;        // MATERIAL_LAYER_* and GBUFFER_*
    Material_Layers layers;
};

#if defined(GBUFFER_ALBEDO) && defined(GBUFFER_NORMAL) && defined(GBUFFER_SURFACE)
Gbuffer_Pixel gbuffer_read(int2 p) {
    Gbuffer_Pixel g;
    float4 albedo = gbuffer_albedo_target.Load(int3(p, 0));
    float4 surface = gbuffer_surface_target.Load(int3(p, 0));
    g.base_color = albedo.rgb;
    g.metallic = albedo.a;
    g.normal = gbuffer_normal(p);
    g.roughness = surface.x;
    g.occlusion = surface.y;
    g.face = gbuffer_face_unpack(surface.zw);
    Gbuffer_Extra e = gbuffer_extra_unpack(gbuffer_extra_target.Load(int3(p, 0)), g.base_color, g.metallic);
    g.bits = e.bits;
    g.f0 = e.f0;
    g.f90 = e.f90;
    g.layers = e.layers;
    return g;
}
#endif

// The point of a pixel as the lights see it, with its layers.
Shading gbuffer_shading(Gbuffer_Pixel g, Pixel pixel) {
    Shading s = shading_surface(pixel.position, g.normal, -pixel.view, g.base_color, g.metallic, g.roughness, g.f0, g.f90);
    shading_layers(s, g.layers, g.metallic);
    s.footprint = frame.footprint.x + frame.footprint.y * pixel.distance;
    return s;
}

#endif
