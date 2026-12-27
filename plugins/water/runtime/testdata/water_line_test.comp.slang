#include "native.slang"
// The line of a surface on the lens (water_over.frag) over every pixel of a view for a test of the plugin
// (gpu_test.odin): how many pixels show it within three of where it crosses the lens (farther, only strays of
// Newton do), how many of those lie in a cell water_over.vert leaves out, and how many lie in the cells it draws.
#include "common.slang"
#include "water_waves.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

struct Test_Params {
    uint2 size;
    uint2 cells;
    float2 eye;    // x and z; it is `over` m over the surface there
    float over;
    float near;
    float pitch;   // radians
    float half;    // tan of half the view
    float width;   // m, water.LENS_WIDTH
    uint run;      // whose three counts are written
};
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Test_Params> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS0, 0)]] StructuredBuffer<Water_Body> body : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] RWStructuredBuffer<uint> counts : register(MIRAI_REGISTER(u, SLOT_PASS1), space0);

float3 lens_at(float2 uv, float height) {
    float2 at = float2(2.0 * uv.x - 1.0, 1.0 - 2.0 * uv.y) * params.half * float2(float(params.size.x) / float(params.size.y), 1.0);
    float c = cos(params.pitch), s = sin(params.pitch);
    return float3(params.eye.x, height, params.eye.y) + params.near * float3(at.x, at.y * c + s, at.y * s - c);
}

float line_at(float2 pixel, float height) {
    float3 lens = lens_at(pixel / float2(params.size), height);
    return lens.y - water_surface_at(body[0], lens.xz);
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    if (any(id.xy >= params.size)) return;
    float height = water_surface_at(body[0], params.eye) + params.over;
    float2 pixel = float2(id.xy) + 0.5;
    uint2 cell = id.xy * params.cells / params.size;
    float3 lens[4];
    for (uint i = 0u; i < 4u; i++) lens[i] = lens_at(float2(cell + uint2(i & 1u, i >> 1u)) / float2(params.cells), height);
    bool drawn = water_crosses(body[0], true, lens);
    // The derivatives of the pixel, of its quad.
    float2 quad = float2(id.xy & ~1u) + 0.5;
    float line = line_at(pixel, height);
    float dx = line_at(float2(quad.x + 1.0, pixel.y), height) - line_at(float2(quad.x, pixel.y), height);
    float dy = line_at(float2(pixel.x, quad.y + 1.0), height) - line_at(float2(pixel.x, quad.y), height);
    float texel = 2.0 * params.half * params.near / float(params.size.y); // m of the lens
    bool shows = abs(line) < min(min(params.width, 1.5 * (abs(dx) + abs(dy))), 3.0 * texel);
    if (shows) InterlockedAdd(counts[3u * params.run], 1u);
    if (shows && !drawn) InterlockedAdd(counts[3u * params.run + 1u], 1u);
    if (drawn) InterlockedAdd(counts[3u * params.run + 2u], 1u);
}
