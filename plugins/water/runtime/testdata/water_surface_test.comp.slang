#include "native.slang"
// The surface the water draws over places of a test of the plugin (gpu_test.odin): water_surface_at of one
// body, a plane of Gerstner waves or a spectral ocean whose maps are bound as the sheet binds them, at each
// point, for the test to compare with the physics.
#include "common.slang"
[[vk::binding(SLOT_PASS6, 0)]] StructuredBuffer<uint2> water_ocean_maps : register(MIRAI_REGISTER(t, SLOT_PASS6), space0);
#define WATER_OCEAN_BUFFER
#include "water_waves.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

struct Test_Params {
    uint count; // points
    uint3 pad;
};
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Test_Params> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS0, 0)]] StructuredBuffer<Water_Body> body : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] StructuredBuffer<float2> points : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] RWStructuredBuffer<float> heights : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    if (id.x >= params.count) return;
    heights[id.x] = water_surface_at(body[0], points[id.x]);
}
