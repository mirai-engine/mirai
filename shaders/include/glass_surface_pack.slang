// How a layer of glass and the points of the water keep their surface (glass_of
// in glass_pass.slang reads it): base color and metallic, F0 and F90, normal,
// then roughness, alpha and flags, which a pass can test alone.
#ifndef MIRAI_GLASS_SURFACE_PACK_SLANG
#define MIRAI_GLASS_SURFACE_PACK_SLANG
#include "gbuffer.slang"

uint glass_color_pack(float3 color, float weight) {
    return packUnorm4x8(float4(linear_to_srgb(saturate(color)), saturate(weight)));
}
uint4 glass_surface_pack(Material_Sample values, float3 normal, uint bits) {
    return uint4(
        glass_color_pack(values.base_color, values.metallic),
        glass_color_pack(values.f0, values.f90),
        packSnorm2x16(oct_encode(normal)),
        gbuffer_unorm(values.roughness, 10u) | (gbuffer_unorm(values.alpha, 10u) << 10u) | (bits << 20u));
}
#endif
