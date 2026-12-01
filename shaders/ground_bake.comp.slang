#include "native.slang"
// The color of the ground of a chunk (render/ground.odin). Level 0: a thread a
// sample of the chunk, whose texel is the pixel of the view from above that
// drew the instance of the chunk alone: its base color, where it is there. A
// level above 0: a thread a texel of it, the mean of the four of the level
// before it covers.
#include "common.slang"
#include "depth.slang"
#define MIRAI_GROUP_X 32
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

struct Params_Block { uint level; uint pad0; uint pad1; uint pad2; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
// The texels of the levels, level after level, each as its texture takes it:
// sRGB, the color times what the texel covers, and that in its last byte.
[[vk::binding(SLOT_PASS0, 0)]] RWStructuredBuffer<uint> texels : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> albedo : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float4> linear_depth : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);

uint level_first(uint level) {
    uint first = 0u;
    for (uint l = 0u; l < level; l++) first += (GROUND_TEXELS >> l) * (GROUND_TEXELS >> l);
    return first;
}
float3 srgb_encode(float3 c) { return lerp(c * 12.92, 1.055 * pow(c, float3(1.0 / 2.4)) - 0.055, step(float3(0.0031308), c)); }
float3 srgb_decode(float3 c) { return lerp(c / 12.92, pow((c + 0.055) / 1.055, float3(2.4)), step(float3(0.04045), c)); }
uint texel_pack(float3 color, float cover) { return packUnorm4x8(float4(srgb_encode(saturate(color)), cover)); }

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 dispatch_id : SV_DispatchThreadID) {
    uint texel = dispatch_id.x;
    uint side = GROUND_TEXELS >> params.level;
    if (texel >= side * side) return;
    if (params.level != 0u) {
        uint2 at = uint2(texel % side, texel / side) * 2u;
        uint from = level_first(params.level - 1u);
        float4 sum = float4(0.0);
        for (uint k = 0u; k < 4u; k++) {
            float4 covered = unpackUnorm4x8(texels[from + (at.y + (k >> 1u)) * side * 2u + at.x + (k & 1u)]);
            sum += float4(srgb_decode(covered.rgb), covered.a);
        }
        texels[level_first(params.level) + texel] = texel_pack(sum.rgb * 0.25, sum.a * 0.25);
        return;
    }
    int2 p = int2(texel % side, texel / side);
    bool there = !depth_empty(linear_depth.Load(int3(p, 0)).r);
    texels[texel] = there ? texel_pack(albedo.Load(int3(p, 0)).rgb, 1.0) : 0u;
}
