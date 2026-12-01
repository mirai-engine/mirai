#include "native.slang"
// The light of the sun and of the Sky at the eye, once a frame (light.slang):
// the sun; its mean about a place in open air; and what the sky gives a surface
// by its normal, in the harmonics of two bands, of as many normals.
#include "scene.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

[[vk::binding(SLOT_PASS0, 0)]] RWStructuredBuffer<float4> rows : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);
static const uint TURNS = 2u; // normals of each lane
struct Part { float3 c[9]; };
groupshared Part parts[MIRAI_GROUP_X];

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint local : SV_GroupIndex) {
    Part part = (Part)0;
    for (uint i = 0u; i < TURNS; i++) {
        float k = float(local * TURNS + i) + 0.5;
        float y = 1.0 - 2.0 * k / float(MIRAI_GROUP_X * TURNS), turn = k * 2.39996323;
        float2 out_to = sqrt(saturate(1.0 - y * y)) * float2(cos(turn), sin(turn));
        float3 n = float3(out_to.x, y, out_to.y);
        // The share of the sphere each stands for, times the square of the constant of each harmonic.
        float3 light = finite_or_zero(sky_irradiance(n)) / float(MIRAI_GROUP_X * TURNS);
        part.c[0] += light;
        part.c[1] += light * (3.0 * n.y);
        part.c[2] += light * (3.0 * n.z);
        part.c[3] += light * (3.0 * n.x);
        part.c[4] += light * (15.0 * n.x * n.y);
        part.c[5] += light * (15.0 * n.y * n.z);
        part.c[6] += light * (1.25 * (3.0 * n.z * n.z - 1.0));
        part.c[7] += light * (15.0 * n.x * n.z);
        part.c[8] += light * (3.75 * (n.x * n.x - n.y * n.y));
    }
    parts[local] = part;
    GroupMemoryBarrierWithGroupSync();
    if (local != 0u) return;
    for (uint j = 1u; j < MIRAI_GROUP_X; j++) for (uint k = 0u; k < 9u; k++) part.c[k] += parts[j].c[k];
    rows[0] = float4(sun_light(frame.camera_position.xyz), 0.0);
    rows[1] = float4(0.5 * (sky_irradiance(float3(0.0, 1.0, 0.0)) + sky_irradiance(float3(0.0, -1.0, 0.0))), 0.0);
    for (uint k = 0u; k < 9u; k++) rows[2u + k] = float4(part.c[k] * frame.indirect, 0.0);
}
