#include "native.slang"
//! variant tested MIRAI_SHADOW_TESTED=1
// The depth alone of the maps of the shadows: of the clusters of a map
// (vis_raster.vert shadow). tested: of a masked material, only where its mask map
// covers, as a shadow ray reads it; a blended one none; of an instance that
// fades, the texels whose threshold its fade does not reach, fixed so that
// the maps keep them, and their filter softens them.
#ifdef MIRAI_SHADOW_TESTED
#define MATERIAL_RASTER
#include "trace.slang"
// The mask map, program or not, sampled with the derivatives of its uv: a
// texel of the map wide, as the footprint of a shadow ray.
[shader("fragment")]
void main(float4 position : SV_Position, [[vk::location(0)]] float2 uv : UV0, [[vk::location(1)]] nointerpolation uint3 material : MATERIAL) {
    Material m = material_row(material.x, material.y);
    float fade = max(material_values_fade(material.y), float(material.z) / 65535.0);
    if (material_apart(m) || fade_threshold(uint2(position.xy)) < fade) discard;
    if (m.alpha_mode == ALPHA_MASK && !material_covers(m, material_mask(m, uv, uv, float2(0.0), false))) discard;
}
#else
[shader("fragment")]
void main() {}
#endif
