#define BC_COOK_ACTIVITY
#include "bcn.slang"

// Horizontal box moments. Two rows per record allow a half-block halo
// above and below the block in the vertical pass.
[shader("compute")]
[numthreads(BC_COOK_GROUP, BC_COOK_GROUP, 1)]
void main(uint3 id : SV_DispatchThreadID) {
    uint2 blocks = (uint2(params.width, params.height) + 3) / 4;
    if (id.x >= blocks.x || id.y >= blocks.y + 2) return;
    Moments outv = {};
    for (int y = 0; y < 4; ++y) {
        int row = clamp(int(id.y) * 4 - 4 + y + int(params.source_y),
            0, int(params.source_rows) - 1);
        float4 sum = 0;
        for (int x = -2; x < 6; ++x) {
            int col = clamp(int(id.x) * 4 + x, 0, int(params.width) - 1);
            float4 v = source_texel(uint(row) * params.width + uint(col));
            float3 s;
            if (params.hdr != 0) {
                s = clamp(v.xyz, 0, 65504);
            } else {
                v = saturate(v);
                s = params.normal != 0 ? float3(v.xy, 0) :
                    float3(dot(v.xyz, float3(0.25, 0.5, 0.25)), (v.x - v.z) * 0.5, v.w * 0.5);
            }
            sum += float4(s, dot(s, s));
        }
        if (y < 2) outv.top += sum;
        else outv.bottom += sum;
    }
    moments[id.y * blocks.x + id.x] = outv;
}
