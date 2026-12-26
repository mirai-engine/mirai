// The decal layers blend onto the receiver before lighting. Each is
// premultiplied, its coverage in alpha: the base color and the surface values
// (roughness, metallic, occlusion) and the emission go to what the decals
// give by their coverage; the shading normal is flattened to the smooth
// normal of the surface by the coverage of the normals of the decals, and
// turned by the differences their shading normals have from their smooth ones.
#ifndef MIRAI_DECAL_BUFFER_SLANG
#define MIRAI_DECAL_BUFFER_SLANG
#include "raster.slang"

[[vk::binding(SLOT_PASS9, 0)]] Texture2DArray<float4> decals : register(MIRAI_REGISTER(t, SLOT_PASS9), space0);

// smooth: the normal of the surface without its normal map, facing the viewer.
void decal_apply(inout Fragment f, int2 pixel, float3 smooth) {
    float4 color = decals.Load(int4(pixel, 0, 0));
    float4 normal = decals.Load(int4(pixel, 1, 0));
    float4 surface = decals.Load(int4(pixel, 2, 0));
    float4 emission = params.decals == 2u ? decals.Load(int4(pixel, 3, 0)) : float4(0.0);
    if (color.a > 0.0) f.values.base_color = f.values.base_color * (1.0 - color.a) + color.rgb;
    if (surface.a > 0.0) {
        f.material_roughness = clamp(f.material_roughness * (1.0 - surface.a) + surface.r, MIN_ROUGHNESS, 1.0);
        f.values.metallic = saturate(f.values.metallic * (1.0 - surface.a) + surface.g);
        f.values.occlusion = saturate(f.values.occlusion * (1.0 - surface.a) + surface.b);
    }
    if (color.a > 0.0 || surface.a > 0.0) material_specular(f.values, f.material.specular_color, f.material.ior, f.material.specular_factor);
    if (normal.a > 0.0) {
        float3 turned = lerp(f.normal, smooth, normal.a) + normal.xyz;
        f.normal = dot(turned, turned) > 1e-12 ? fragment_facing(normalize(turned), f.to_camera) : smooth;
    }
    if (emission.a > 0.0) {
        f.values.emission = f.values.emission * (1.0 - emission.a) + emission.rgb;
    }
}
#endif
