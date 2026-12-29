#include "native.slang"
// The band of the waves of a plane around the camera (water.under_record), what the light of the sun crosses
// the surface by where its waves reach (render.Media_Band): over a square of the world, at the detail of the frame,
// the height of the surface the waves displace over its still height and its normal there, found back
// by Newton to where the water rests (water_surface_at) once a texel, not once a pixel.
#define WATER_STAGE
#include "scene.slang"
#include "water.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1
[[vk::binding(SLOT_PASS0, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> band : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    // band_size is a multiple of the group size at every detail.
    if (water.band_body < 0) return;
    Water_Body b = bodies[water.band_body];
    float2 xz = water.band_low + (float2(id.xy) + 0.5) * water.band_texel;
    float3 normal;
    // At one metre per cell the finest cascade is below the grid.
    if (water_is_ocean(b) && water.band_texel >= 1.0) b.waves[OCEAN_CASCADES - 1u].x = 0.0;
    float height = water_surface_at(b, xz, normal);
    band[id.xy] = float4(height - b.surface.x, normal.x, normal.z, 1.0);
}
