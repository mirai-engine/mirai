// Shared raster material sampling and specular antialiasing, also used by UI previews.
#ifndef MIRAI_MATERIAL_RASTER_SLANG
#define MIRAI_MATERIAL_RASTER_SLANG
#define MATERIAL_RASTER
#include "scene.slang"

// The variance of the normal over a pixel, from its steps to the next ones.
float normal_variance(float3 dx, float3 dy) { return 0.25 * (dot(dx, dx) + dot(dy, dy)); }

// Fragment programs evaluate whole quads.
float specular_antialiasing(float3 n, float roughness) {
    return roughness_widened(roughness, normal_variance(ddx(n), ddy(n)));
}

#endif
