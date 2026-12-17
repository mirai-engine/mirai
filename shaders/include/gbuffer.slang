// The G-buffer as the passes after the geometry read it: each target is
// encoded by gbuffer_output.slang and decoded here alone. A pass defines the slots
// it binds the targets it reads to before it includes this:
//   GBUFFER_ALBEDO   RGBA8 sRGB: base color, a metallic
//   GBUFFER_NORMAL   RGBA16F: xy the shading normal (octahedral), z its
//                    roughness widened by specular antialiasing, w its
//                    MATERIAL_LAYER_* bits and the GBUFFER_* bits below
//   GBUFFER_EMISSION RGBA16F: emission in render units, a ambient occlusion
// The other targets of the G-buffer are bound for every pass: the views
// target pixel_views (pixel_view), the reflectance target surface_specular
// (pixel_reflectance, or a thin diffuse transmission: GBUFFER_TRANSMISSION_THIN),
// and while an instance with layers is in sight, the layers target
// gbuffer_layers_target, and while a batch gives the vertex
// hook values (FRAME_FLAG_SWAY), the rest target pixel_rests, which rest.comp
// writes after the resolve (pixel_rest). The motion target (RG16F, the offset
// of each pixel to the previous frame in UV) is bound by the passes that read
// it. The linear depth keeps its own decoders (depth_* of common.slang).
#ifndef MIRAI_GBUFFER_SLANG
#define MIRAI_GBUFFER_SLANG
#include "scene.slang"

float4 gbuffer_normal_pack(float3 normal, float roughness, uint layers) {
    return float4(oct_encode(normal), roughness, float(layers));
}
float3 gbuffer_normal_unpack(float4 texel) { return oct_decode(texel.xy); }
// The layer bits are a whole number below 2048, exact in a half float.
uint gbuffer_bits_unpack(float4 texel) { return uint(texel.w + 0.5); }

// The bits of the normal target besides the layers of the material
// (MATERIAL_LAYER_*):
// Its emission is relative to the exposure (EMISSION_RELATIVE): it shows in
// the image, but neither lights the scene nor is metered.
#define GBUFFER_EMISSION_RELATIVE 128u
// In a glass layer emission is absolute. The same bit marks an open
// absorbing surface whose position, rather than the background, owns TAA.
#define GBUFFER_GLASS_SHEET 128u
// A layer of glass that is a back face of the solid the camera is in: the view leaves the solid there.
#define GBUFFER_GLASS_EXIT 256u
// Its diffuse transmission, the one layer it has, is in the reflectance target
// in place of what it reflects, which its albedo and metallic give: a view
// without the layers target (gbuffer_thin_pack).
#define GBUFFER_TRANSMISSION_THIN 512u
// Its dielectric reflects nothing (a specular factor of 0, or a full metal):
// its albedo and metallic give what it reflects (gbuffer_specular_none) in
// every variant, with the reflectance target, without it or with a thin
// diffuse transmission in its place.
#define GBUFFER_SPECULAR_NONE 1024u
// F0 and F90 of a pixel with GBUFFER_SPECULAR_NONE (material_specular with a factor of 0).
float4 gbuffer_specular_none(float4 albedo) { return float4(albedo.rgb * albedo.a, albedo.a); }
// A thin diffuse transmission as the reflectance target (RGBA8 sRGB) holds it:
// its color in rgb, its weight in a.
float4 gbuffer_thin_pack(Material_Layers l) { return float4(saturate(l.diffuse_transmission_color), saturate(l.diffuse_transmission)); }

// The layers target (RGBA32 uint), while some instance with layers is in
// sight: its 128 bits in this order, from the low bits of x up, each value
// in as many bits as it says: the normal of the coat (octahedral, 11 per
// axis), the tangent (octahedral, 9 per axis), the weight, roughness and IOR
// ((ior - 1) / 2) of the coat (7, 7 and 6), the amount of anisotropy (6), the
// weight and roughness of the fuzz (6 each), the weight of the diffuse
// transmission (6), and the colors of the coat (4, 5, 5), of the fuzz and of
// the diffuse transmission (5 per channel each), as their square roots. A
// subsurface, which a pixel holds in place of a diffuse transmission, keeps
// its weight where that weight goes and the radius of each channel where its
// color goes (subsurface_radius_code). A stylized pixel, which has none of the
// others, holds its softness (8) and the square roots of its shade (8 per
// channel) alone.
// The layers whose values the layers target holds.
#define MATERIAL_LAYERS_HELD (MATERIAL_LAYER_COAT | MATERIAL_LAYER_FUZZ | MATERIAL_LAYER_ANISOTROPY | MATERIAL_LAYER_DIFFUSE_TRANSMISSION | MATERIAL_LAYER_SUBSURFACE | MATERIAL_LAYER_STYLIZED)
uint gbuffer_unorm(float value, uint bits) { return uint(round(saturate(value) * float((1u << bits) - 1u))); }
// `bits` of `value` at bit `at` of the 128, which may cross from one word into the next.
void gbuffer_put(inout uint4 v, inout uint at, uint value, uint bits) {
    uint word = at >> 5u, shift = at & 31u;
    v[word] |= value << shift;
    if (shift + bits > 32u) v[word + 1u] |= value >> (32u - shift);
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
uint4 gbuffer_layers_pack(Material_Layers l) {
    bool scatters = (l.bits & MATERIAL_LAYER_SUBSURFACE) != 0u;
    uint4 v = uint4(0u);
    uint at = 0u;
    if ((l.bits & MATERIAL_LAYER_STYLIZED) != 0u) {
        gbuffer_put_unorm(v, at, l.stylized_softness, 8u);
        gbuffer_put_color(v, at, l.stylized_shade, uint3(8u, 8u, 8u));
        return v;
    }
    gbuffer_put_oct(v, at, l.coat_normal, 11u);
    gbuffer_put_oct(v, at, l.tangent, 9u);
    gbuffer_put_unorm(v, at, l.coat, 7u);
    gbuffer_put_unorm(v, at, l.coat_roughness, 7u);
    gbuffer_put_unorm(v, at, (l.coat_ior - 1.0) * 0.5, 6u);
    gbuffer_put_unorm(v, at, l.anisotropy, 6u);
    gbuffer_put_unorm(v, at, l.fuzz, 6u);
    gbuffer_put_unorm(v, at, l.fuzz_roughness, 6u);
    gbuffer_put_unorm(v, at, scatters ? l.subsurface : l.diffuse_transmission, 6u);
    gbuffer_put_color(v, at, l.coat_color, uint3(4u, 5u, 5u));
    gbuffer_put_color(v, at, l.fuzz_color, uint3(5u, 5u, 5u));
    if (scatters) {
        float3 radius = l.subsurface_radius * saturate(l.subsurface_color);
        gbuffer_put(v, at, subsurface_radius_code(radius.r), 5u);
        gbuffer_put(v, at, subsurface_radius_code(radius.g), 5u);
        gbuffer_put(v, at, subsurface_radius_code(radius.b), 5u);
    } else {
        gbuffer_put_color(v, at, l.diffuse_transmission_color, uint3(5u, 5u, 5u));
    }
    return v;
}
Material_Layers gbuffer_layers_unpack(uint4 v, uint bits) {
    Material_Layers l = material_layers_none();
    uint held = MATERIAL_LAYERS_HELD;
    l.bits = bits & (held | MATERIAL_LAYER_UNLIT);
    if ((l.bits & held) == 0u) return l;
    uint at = 0u;
    if ((l.bits & MATERIAL_LAYER_STYLIZED) != 0u) {
        l.stylized_softness = gbuffer_take_unorm(v, at, 8u);
        l.stylized_shade = gbuffer_take_color(v, at, uint3(8u, 8u, 8u));
        return l;
    }
    l.coat_normal = gbuffer_take_oct(v, at, 11u);
    l.tangent = gbuffer_take_oct(v, at, 9u);
    l.coat = gbuffer_take_unorm(v, at, 7u);
    l.coat_roughness = gbuffer_take_unorm(v, at, 7u);
    l.coat_ior = 1.0 + 2.0 * gbuffer_take_unorm(v, at, 6u);
    l.anisotropy = gbuffer_take_unorm(v, at, 6u);
    l.fuzz = gbuffer_take_unorm(v, at, 6u);
    l.fuzz_roughness = gbuffer_take_unorm(v, at, 6u);
    float share = gbuffer_take_unorm(v, at, 6u);
    l.coat_color = gbuffer_take_color(v, at, uint3(4u, 5u, 5u));
    l.fuzz_color = gbuffer_take_color(v, at, uint3(5u, 5u, 5u));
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
    if ((bits & MATERIAL_LAYER_COAT) == 0u) l.coat = 0.0;
    if ((bits & MATERIAL_LAYER_ANISOTROPY) == 0u) l.anisotropy = 0.0;
    if ((bits & MATERIAL_LAYER_FUZZ) == 0u) l.fuzz = 0.0;
    if ((bits & MATERIAL_LAYER_DIFFUSE_TRANSMISSION) == 0u) l.diffuse_transmission = 0.0;
    return l;
}
[[vk::binding(SLOT_LAYERS, 0)]] Texture2D<uint4> gbuffer_layers_target : register(MIRAI_REGISTER(t, SLOT_LAYERS), space0);
// The layers of the pixel `p` whose normal target holds `bits`: the unlit bit
// alone without the others, or a pass that reads none.
Material_Layers gbuffer_layers(int2 p, uint bits) {
    Material_Layers l = material_layers_none();
    l.bits = bits & MATERIAL_LAYER_UNLIT;
    // A pass that runs while no instance with layers is in sight reads none
    // (its constant MIRAI_GBUFFER_NO_LAYERS): its shading of them folds away,
    // and with it what it would hold.
#ifdef MIRAI_GBUFFER_NO_LAYERS
    if (MIRAI_GBUFFER_NO_LAYERS) return l;
#endif
    if ((bits & GBUFFER_TRANSMISSION_THIN) != 0u) {
        float4 thin = surface_specular.Load(int3(p, 0));
        l.bits |= MATERIAL_LAYER_DIFFUSE_TRANSMISSION;
        l.diffuse_transmission = thin.a;
        l.diffuse_transmission_color = thin.rgb;
    } else if ((bits & MATERIAL_LAYERS_HELD) != 0u) {
        l = gbuffer_layers_unpack(gbuffer_layers_target.Load(int3(p, 0)), bits);
    }
    return l;
}

// The rest target (RG32 uint): x where the vertex hook moved the point of a
// pixel from where it rests, each axis in 10 bits, signed, in 511ths of the
// range of 0.25, 1, 4 or 16 m the top 2 bits choose; y the bits of the linear
// depth of the pixel it was written for, so that a pixel a surface of the
// Gbuffer stage of an extension drew over after the resolve reads none.
uint rest_pack(float3 moved) {
    float most = max(abs(moved.x), max(abs(moved.y), abs(moved.z)));
    uint range = most <= 0.25 ? 0u : most <= 1.0 ? 1u : most <= 4.0 ? 2u : 3u;
    uint3 q = uint3(int3(round(clamp(moved / (0.25 * exp2(2.0 * float(range))), -1.0, 1.0) * 511.0))) & 1023u;
    return q.x | (q.y << 10u) | (q.z << 20u) | (range << 30u);
}
float3 rest_unpack(uint v) {
    int3 q = int3(uint3(v << 22u, v << 12u, v << 2u)) >> 22;
    return float3(q) * (0.25 * exp2(2.0 * float(v >> 30u)) / 511.0);
}
[[vk::binding(SLOT_REST, 0)]] Texture2D<uint2> pixel_rests : register(MIRAI_REGISTER(t, SLOT_REST), space0);
// What the vertex hook moved the point of pixel p, of linear depth `depth`
// as the G-buffer holds it, from where it rests: what rays and the maps that
// draw it at rest meet is tested from there. 0 for every other pixel.
float3 pixel_rest(int2 p, float depth) {
    if ((frame.flags & FRAME_FLAG_SWAY) == 0u) return float3(0.0);
    uint2 v = pixel_rests.Load(int3(p, 0));
    return v.y == asuint(depth) ? rest_unpack(v.x) : float3(0.0);
}
#ifdef GBUFFER_REST_OUT
// The rest target, for a pass that draws pixels the vertex hook or a wind
// moved (rest.comp, and an extension through pass_rest_write).
[[vk::binding(GBUFFER_REST_OUT, 0)]] [[vk::image_format("rg32ui")]] RWTexture2D<uint2> gbuffer_rest_out : register(MIRAI_REGISTER(u, GBUFFER_REST_OUT), space0);
// What pixel p shows, of linear depth `depth` as the G-buffer holds it, was
// moved by `moved` from where it rests.
void gbuffer_rest_write(int2 p, float3 moved, float depth) {
    if ((frame.flags & FRAME_FLAG_SWAY) != 0u) gbuffer_rest_out[p] = uint2(rest_pack(moved), asuint(depth));
}
#endif

#ifdef GBUFFER_NORMAL
[[vk::binding(GBUFFER_NORMAL, 0)]] Texture2D<float4> gbuffer_normal_target : register(MIRAI_REGISTER(t, GBUFFER_NORMAL), space0);
float4 gbuffer_normal_texel(int2 p) { return gbuffer_normal_target.Load(int3(p, 0)); }
float3 gbuffer_normal(int2 p) { return gbuffer_normal_unpack(gbuffer_normal_texel(p)); }
// The shading normal in xyz and its roughness in w.
float4 gbuffer_normal_roughness(int2 p) {
    float4 texel = gbuffer_normal_texel(p);
    return float4(gbuffer_normal_unpack(texel), texel.z);
}
#endif
#ifdef GBUFFER_ALBEDO
[[vk::binding(GBUFFER_ALBEDO, 0)]] Texture2D<float4> gbuffer_albedo_target : register(MIRAI_REGISTER(t, GBUFFER_ALBEDO), space0);
#endif
#ifdef GBUFFER_EMISSION
[[vk::binding(GBUFFER_EMISSION, 0)]] Texture2D<float4> gbuffer_emission_target : register(MIRAI_REGISTER(t, GBUFFER_EMISSION), space0);
#endif

// A pixel of the G-buffer.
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

#if defined(GBUFFER_ALBEDO) && defined(GBUFFER_NORMAL)
// stored: the reflectance target holds what each pixel reflects. Without
// GBUFFER_EMISSION, the pixel has no emission and no occlusion.
Gbuffer_Pixel gbuffer_read(int2 p, bool stored, float4 normal) {
    Gbuffer_Pixel g;
    float4 albedo = gbuffer_albedo_target.Load(int3(p, 0));
    g.base_color = albedo.rgb;
    g.metallic = albedo.a;
    g.normal = gbuffer_normal_unpack(normal);
    g.roughness = normal.z;
    g.bits = gbuffer_bits_unpack(normal);
    g.layers = gbuffer_layers(p, g.bits);
    float4 specular = (g.bits & GBUFFER_SPECULAR_NONE) != 0u ? gbuffer_specular_none(albedo)
        : pixel_reflectance(p, albedo, stored && (g.bits & GBUFFER_TRANSMISSION_THIN) == 0u);
    g.f0 = specular.rgb;
    g.f90 = specular.a;
#ifdef GBUFFER_EMISSION
    float4 emission = gbuffer_emission_target.Load(int3(p, 0));
    g.emission = emission.rgb;
    g.occlusion = emission.a;
#else
    g.emission = float3(0.0);
    g.occlusion = 1.0;
#endif
    return g;
}
Gbuffer_Pixel gbuffer_read(int2 p) { return gbuffer_read(p, (frame.flags & FRAME_FLAG_REFLECTANCE) != 0u, gbuffer_normal_texel(p)); }
#endif

// The emission of a pixel that shows in the image but lights nothing and is
// not metered (GBUFFER_EMISSION_RELATIVE); zero for a physical one.
float3 gbuffer_relative_emission(Gbuffer_Pixel g) { return (g.bits & GBUFFER_EMISSION_RELATIVE) != 0u ? g.emission : float3(0.0); }
#if defined(GBUFFER_NORMAL) && defined(GBUFFER_EMISSION)
// A pixel's emission by how it is measured: physical, light that lights the
// scene and that a meter counts, or relative to the exposure, which a meter
// takes away from what the pixel shows and counts as nothing.
float3 gbuffer_relative_emission(int2 p) {
    if ((gbuffer_bits_unpack(gbuffer_normal_target.Load(int3(p, 0))) & GBUFFER_EMISSION_RELATIVE) == 0u) return float3(0.0);
    return gbuffer_emission_target.Load(int3(p, 0)).rgb;
}
float3 gbuffer_physical_emission(int2 p) {
    if ((gbuffer_bits_unpack(gbuffer_normal_target.Load(int3(p, 0))) & GBUFFER_EMISSION_RELATIVE) != 0u) return float3(0.0);
    return gbuffer_emission_target.Load(int3(p, 0)).rgb;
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
