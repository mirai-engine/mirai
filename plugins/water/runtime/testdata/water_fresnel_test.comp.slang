#include "native.slang"
// The Fresnel reflectance of brdf.slang (fresnel_dielectric) over cases of a test of the plugin (gpu_test.odin):
// each a cosine of incidence and a ratio of indices, for the test to compare with Tessendorf eq. 62 in its own
// form of sines and tangents; then, after them, the base of a Shading with that index and its F0
// (shading_fresnel), as glass seen from outside reflects.
#include "scene.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

struct Test_Params {
    uint count; // cases
    uint3 pad;
};
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Test_Params> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS0, 0)]] StructuredBuffer<float2> cases : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] RWStructuredBuffer<float> reflected : register(MIRAI_REGISTER(u, SLOT_PASS1), space0);

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    if (id.x >= params.count) return;
    float2 c = cases[id.x];
    reflected[id.x] = fresnel_dielectric(c.x, c.y);
    Shading s = (Shading)0;
    float r = (c.y - 1.0) / (c.y + 1.0);
    s.f0 = float3(r * r);
    s.f90 = float3(1.0);
    s.eta = c.y;
    reflected[params.count + id.x] = shading_fresnel(s, c.x).x;
}
