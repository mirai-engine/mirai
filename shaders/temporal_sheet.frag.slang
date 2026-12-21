#include "native.slang"
#include "scene.slang"
#include "pixel.slang"
// The upscaler takes hardware depth and UV motion. The opaque depths used
// by the rest of the renderer remain in the linear depth texture.
[[vk::binding(SLOT_PASS0, 0)]] Texture2D<float4> glass_depth : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> composition : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
#include "temporal.slang"

struct Sheet_Output {
    [[vk::location(0)]] float2 motion : SV_Target0;
    float depth : SV_Depth;
};

[shader("fragment")]
Sheet_Output main(float4 at : SV_Position) {
    Sheet_Output output;
    float sheet;
    if (!temporal_sheet(int3(int2(at.xy), 0), sheet, output.motion)) discard;
    float4 clip = view_clip(position_from_depth(at.xy * frame.inv_resolution, sheet));
    output.depth = saturate(clip.z / clip.w);
    return output;
}
