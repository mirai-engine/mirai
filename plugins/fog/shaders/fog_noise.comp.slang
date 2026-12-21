#include "native.slang"
// The noise the wisps of the variable volumes are read from (fog_cells.slang
// fog_wisps_read), made once when the view makes its texture
// (fog.fog_record): the value noise of fog.slang fog_noise over
// FOG_NOISE_PERIOD cells a side, which repeats, FOG_NOISE_STEP texels a cell
// and a texel more on each side. Texel t holds the noise at (t - 1) /
// FOG_NOISE_STEP cells.
#include "fog.slang"
#define MIRAI_GROUP_X 4
#define MIRAI_GROUP_Y 4
#define MIRAI_GROUP_Z 4

[[vk::binding(SLOT_PASS0, 0)]] [[vk::image_format("r8")]] RWTexture3D<float> noise : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);

// The lattice of the noise, which repeats.
float fog_noise_lattice(int3 cell) { return fog_hash(int3(uint3(cell) & (FOG_NOISE_PERIOD - 1u)), 0u); }

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    if (any(id >= uint3(uint(FOG_NOISE_SIDE)))) return;
    float3 at = (float3(id) - 1.0) / FOG_NOISE_STEP;
    float3 whole = floor(at);
    float3 within = at - whole;
    int3 cell = int3(whole);
    float3 f = within * within * within * (within * (within * 6.0 - 15.0) + 10.0);
    float x00 = lerp(fog_noise_lattice(cell), fog_noise_lattice(cell + int3(1, 0, 0)), f.x);
    float x10 = lerp(fog_noise_lattice(cell + int3(0, 1, 0)), fog_noise_lattice(cell + int3(1, 1, 0)), f.x);
    float x01 = lerp(fog_noise_lattice(cell + int3(0, 0, 1)), fog_noise_lattice(cell + int3(1, 0, 1)), f.x);
    float x11 = lerp(fog_noise_lattice(cell + int3(0, 1, 1)), fog_noise_lattice(cell + int3(1, 1, 1)), f.x);
    noise[id] = lerp(lerp(x00, x10, f.y), lerp(x01, x11, f.y), f.z);
}
