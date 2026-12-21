#include "native.slang"
// What the grid of the lights extensions write gives the points of params,
// which the tests compare with every light (render_test.odin): in texel i of
// the first row of the image, of point i, a white diffuse point there facing
// no side, the light the grid gives it, the light all the lights give it, the
// entries of its levels in the buckets of its cells, and whether a light reaches
// the box `radius` around it now (1) and reached it in the frame before (2).
#include "lighting.slang"
#define MIRAI_GROUP_X 16
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

struct Params_Block { float4 points[16]; uint count; uint pad0; uint pad1; uint pad2; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS0, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> image : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    if (id.x >= params.count) return;
    float4 point = params.points[id.x];
    Shading s = shading_diffuse(point.xyz, float3(0.0), float3(1.0));
    float grid = luminance(dynamic_lights_lighting(s, LIGHT_SHARE_ALL));
    float every = 0.0;
    uint count = dynamic_light_count();
    for (uint k = 0u; k < count; k++) every += luminance(dynamic_light_lighting(k, s, LIGHT_SHARE_ALL));
    uint read = 0u;
    uint half = dynamic_grid_half();
    uint levels = count > 0u ? dynamic_grid_word(DYNAMIC_GRID_LEVELS, half) : 0u;
    while (levels != 0u) {
        uint level = firstbitlow(levels);
        levels &= levels - 1u;
        uint bucket = dynamic_grid_word(dynamic_bucket(dynamic_cell(point.xyz, level), level), half);
        for (uint i = 0u; i < bucket >> 16u; i++) read += dynamic_grid_word(DYNAMIC_GRID_ENTRIES + (bucket & 0xFFFFu) + i, half) >> DYNAMIC_ENTRY_LEVEL == level ? 1u : 0u;
    }
    float3 low = point.xyz - point.w, high = point.xyz + point.w;
    uint reach = (dynamic_lights_reach(low, high) ? 1u : 0u) | (dynamic_lights_reach(low, high, true) ? 2u : 0u);
    image[int2(id.x, 0)] = float4(grid, every, float(read), float(reach));
}
