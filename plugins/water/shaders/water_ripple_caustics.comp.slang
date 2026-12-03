#include "native.slang"
// The focus of the ripples the bodies make (water.under_record), for the shafts the fog lights by the caustic
// pattern (fog.Sun_Pattern.local, Tessendorf §7.2.2): over their grid, WATER_RIPPLE_FOCUS_TEXELS a side, one
// layer at each depth of WATER_CAUSTIC_DEPTHS, what ripple_focus scales the pattern by where the sun crossed
// there. 1 past the ripples.
#define WATER_STAGE
#include "scene.slang"
#include "water.slang"
#include "water_ripple_light.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1
[[vk::binding(SLOT_PASS0, 0)]] [[vk::image_format("r16f")]] RWTexture2DArray<float> focus : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);

static const uint WATER_RIPPLE_FOCUS_TEXELS = 128u; // water.RIPPLE_FOCUS_TEXELS

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    if (any(id.xy >= uint2(WATER_RIPPLE_FOCUS_TEXELS)) || id.z >= WATER_CAUSTIC_PLANES) return;
    float value = 1.0;
    int at = -1;
    for (uint i = 0u; i < water.count; i++) if (bodies[i].ripples.x > 0.5) at = int(i);
    if (at >= 0 && frame.sun_direction.w > 0.5) {
        Water_Body b = bodies[at];
        float side = b.ripples.y * float(WATER_RIPPLE_CELLS);
        float2 crossed = b.ripples.zw + (float2(id.xy) + 0.5) * (side / float(WATER_RIPPLE_FOCUS_TEXELS));
        value = ripple_focus(b, crossed, WATER_CAUSTIC_DEPTHS[id.z], b.look.z);
    }
    focus[id] = value;
}
