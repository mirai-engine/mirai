#include "native.slang"
// The levels of the copy of what lies behind a layer of glass
// (render.Targets.scene_copy), over which glass_pass.slang blurs it: level 0
// holds the scene, and in alpha 1 where the layer stands in front of it
// (glass.comp, params.snapshot); each level after it the mean of 2x2 texels of
// the one before, weighed by that alpha and multiplied by it, so that what
// stands in front of the layer does not spread into what the layer shows. Odd
// sizes fold the extra row and column in.
#include "scene.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

// first: 1 for level 1, whose source, level 0, is not multiplied by its alpha.
struct Params_Block { int2 source_size; uint first; uint count; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS0, 0)]] Texture2D<float4> source : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> target0 : register(MIRAI_REGISTER(u, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> target1 : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS3, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> target2 : register(MIRAI_REGISTER(u, SLOT_PASS3), space0);
[[vk::binding(SLOT_PASS4, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> target3 : register(MIRAI_REGISTER(u, SLOT_PASS4), space0);

// A group owns eight texels on each axis, plus the tail of up to seven in
// the last group. Thus even a 31-wide source reduces to 15, 7, 3 and 1
// without needing a neighbour's tile. Alternate banks across the barriers.
// Keep the same RGBA16F rounding as a texture read between levels.
groupshared mhalf4 tile[15 * 15 + 7 * 7];

float4 fetch(int2 p) {
    float4 c = source.Load(int3(min(p, params.source_size - 1), 0));
    float a = saturate(c.a);
    if (!(a > 0.0)) return float4(0.0);
    return float4(finite_or_zero(params.first != 0u ? c.rgb * a : c.rgb), a);
}

float4 downsample(int2 p, int2 size) {
    int2 s = p * 2;
    int2 far = int2((params.source_size.x & 1) != 0 && p.x == size.x - 1 ? 2 : 1, (params.source_size.y & 1) != 0 && p.y == size.y - 1 ? 2 : 1);
    float4 sum = float4(0.0);
    // Downsample the first level in exposure-compressed space. One subpixel
    // HDR highlight must not light a full square of the rough refraction mip.
    float coverage = 0.0;
    for (int y = 0; y <= far.y; y++) {
        for (int x = 0; x <= far.x; x++) {
            float4 sample = fetch(s + int2(x, y));
            coverage += sample.a;
            float weight = params.first != 0u ? rcp(1.0 + max(luminance(sample.rgb), 0.0) * frame.exposure) : 1.0;
            sum += sample * weight;
        }
    }
    if (params.first != 0u && sum.a > 0.0) sum = float4(sum.rgb * (coverage / sum.a), coverage);
    return sum / float((far.x + 1) * (far.y + 1));
}

float4 reduce_tile(int bank, int stride, int2 size, int2 p) {
    int2 s = p * 2;
    int at = bank + s.y * stride + s.x;
    int dx = size.x > 1 ? 1 : 0;
    int dy = size.y > 1 ? stride : 0;
    bool extra = size.x - s.x == 3;
    float4 sum = float4(tile[at]) + float4(tile[at + dx]);
    if (extra) sum += float4(tile[at + 2]);
    at += dy;
    sum += float4(tile[at]);
    sum += float4(tile[at + dx]);
    if (extra) sum += float4(tile[at + 2]);
    if (size.y - s.y == 3) {
        at += dy;
        sum += float4(tile[at]);
        sum += float4(tile[at + dx]);
        if (extra) sum += float4(tile[at + 2]);
    }
    return sum / float((extra ? 3 : 2) * (size.y - s.y == 3 ? 3 : 2));
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 tid : SV_GroupThreadID) {
    int2 origin = int2(group.xy) * 8;
    int2 size = max(params.source_size >> 1, int2(1));
    // A dispatch of the groups of the view has more than a level needs.
    if (any(int2(group.xy) >= max(size >> 3, int2(1)))) return;
    int2 left = size - origin;
    int2 span = select(left < 16, left, int2(8));
    for (int y = int(tid.y); y < span.y; y += 8) {
        for (int x = int(tid.x); x < span.x; x += 8) {
            int2 p = origin + int2(x, y);
            float4 c = downsample(p, size);
            target0[p] = c;
            if (params.count > 1u) tile[y * 15 + x] = mhalf4(c);
        }
    }
    int2 local = int2(tid.xy);
    for (uint level = 1u; level < params.count; level++) {
        GroupMemoryBarrierWithGroupSync();
        int2 next = max(span >> 1, int2(1));
        origin >>= 1;
        if (all(local < next)) {
            bool odd = (level & 1u) != 0u;
            float4 c = reduce_tile(odd ? 0 : 225, odd ? 15 : 7, span, local);
            int2 p = origin + local;
            if (level == 1u) target1[p] = c;
            else if (level == 2u) target2[p] = c;
            else target3[p] = c;
            if (level + 1u < params.count) {
                tile[odd ? 225 + local.y * 7 + local.x : local.y * 15 + local.x] = mhalf4(c);
            }
        }
        span = next;
    }
}
