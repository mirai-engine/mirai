#include "native.slang"
// The focus of the ripples the bodies make (water.under_record), what scales the caustic pattern over their
// grid (render.Media_Pattern.focus, Tessendorf §7.2.2): WATER_RIPPLE_FOCUS_TEXELS a side, at each depth of
// WATER_CAUSTIC_DEPTHS, what ripple_focus scales the pattern by where the sun crossed there, planes 0 to 3 in
// the channels of one texture and plane 4 in the red of another. 1 past the ripples.
#define WATER_STAGE
#include "scene.slang"
#include "water.slang"
#include "water_ripple_light.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1
[[vk::binding(SLOT_PASS0, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> planes : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> deepest : register(MIRAI_REGISTER(u, SLOT_PASS1), space0);

static const uint WATER_RIPPLE_FOCUS_TEXELS = 128u; // water.RIPPLE_FOCUS_TEXELS

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    if (any(id.xy >= uint2(WATER_RIPPLE_FOCUS_TEXELS))) return;
    float value[WATER_CAUSTIC_PLANES] = { 1.0, 1.0, 1.0, 1.0, 1.0 };
    int at = -1;
    for (uint i = 0u; i < water.count; i++) if (bodies[i].ripples.x > 0.5) at = int(i);
    if (at >= 0 && frame.sun_direction.w > 0.5) {
        Water_Body b = bodies[at];
        float side = b.ripples.y * float(WATER_RIPPLE_CELLS);
        float2 crossed = b.ripples.zw + (float2(id.xy) + 0.5) * (side / float(WATER_RIPPLE_FOCUS_TEXELS));
        [loop] for (uint plane = 0u; plane < WATER_CAUSTIC_PLANES; plane++) value[plane] = ripple_focus(b, crossed, WATER_CAUSTIC_DEPTHS[plane], b.look.z);
    }
    planes[id.xy] = float4(value[0], value[1], value[2], value[3]);
    deepest[id.xy] = float4(value[4], 0.0, 0.0, 1.0);
}
