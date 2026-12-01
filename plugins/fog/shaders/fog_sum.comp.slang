#include "native.slang"
// The fog from the eye to the far end of each slice of a column of cells
// (fog.fog_record): the light it turns toward the eye (rgb) and the share of
// what is behind it lets through (a), slice after slice (medium.slang).
#include "fog.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

[[vk::binding(SLOT_PASS0, 0)]] [[vk::image_format("rgba16f")]] RWTexture3D<float4> fog_sum : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture3D<float4> fog_light : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    if (any(id.xy >= fog.cells.xy)) return;
    float2 uv = (float2(id.xy) + 0.5) / float2(fog.cells.xy);
    float stretch = length(view_ray(uv)); // metres along the ray per metre along the view
    float3 seen = float3(0.0);
    float through = 1.0;
    for (uint z = 0u; z < fog.cells.z; z++) {
        float4 cell = fog_light.Load(int4(int3(id.xy, z), 0));
        // The first slice begins at the eye.
        float thickness = (fog_depth(float(z + 1u)) - (z > 0u ? fog_depth(float(z)) : 0.0)) * stretch;
        float stops = max(cell.a, 1e-7);
        float passes = exp(-stops * thickness);
        seen += through * cell.rgb * ((1.0 - passes) / stops);
        through *= passes;
        fog_sum[int3(id.xy, z)] = float4(seen, through);
    }
}
