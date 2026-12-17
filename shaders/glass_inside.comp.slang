#include "native.slang"
// The path from the eye to the nearest interface, or to the opaque scene
// even if every boundary of the enclosing solid lies outside the frustum.
#include "glass_pass.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 dispatch_id : SV_DispatchThreadID) {
    int2 p = int2(dispatch_id.xy);
    if (any(p >= int2(frame.resolution))) return;
    float depth = params.layered != 0u ? layer_depth.Load(int3(p, 0)).r : 0.0;
    bool leaving = false;
    if (depth > 0.0 && layer_ids.Load(int3(p, 0)).y + 1u == params.medium) {
        leaving = (gbuffer_bits_unpack(layer_normal.Load(int3(p, 0))) & GBUFFER_GLASS_EXIT) != 0u;
        if (!leaving) return;
    }
    float2 uv = (float2(p) + 0.5) * frame.inv_resolution;
    float3 seen = solid_segment(p, uv, out_color[p].rgb, 0.0, depth, leaving);
    out_color[p] = float4(finite_or_zero(seen), 1.0);
}
