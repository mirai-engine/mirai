//! mirai constant OCEAN_FOAM_SIDE int ../runtime/ocean.odin
//! mirai constant OCEAN_FOAM_REPEAT uint ../runtime/ocean.odin
#include "native.slang"
#include <constants/plugins/water.slang>
// The foam of the spectral ocean around the camera (water.ocean_record): a
// grid of the world whose texel w is kept at w modulo its side. Each texel
// takes map B of every cascade at its place of rest and the Jacobian of
// the whole map x -> x + lambda D there (Tessendorf eq. 45); its foam decays
// by 1/e in decay seconds and grows at rate a second for each unit the
// Jacobian is under bias. A texel that entered the grid since the frame before
// starts without foam. A thread keeps a texel and writes it into the R8
// texture of the grid the surface program samples; the first also writes where
// the grid is into the texture of its corner.
#include <shared_constants.slang>
#include "water_ocean.slang"
import texture_table;
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

// Texels of the grid are 13 of the finest cascade apart, so neighbours share nothing of its map in the cache. A
// group takes on each axis two runs of FOAM_NEAR texels a repeat of that cascade apart (4.96 m), which read
// almost the same place of it.
static const uint FOAM_NEAR = 4u;

// The texel of the storage a thread keeps, each of the grid once: groups fill blocks of two repeats.
uint2 foam_texel(uint2 group, uint2 thread) {
    uint across = OCEAN_FOAM_REPEAT / FOAM_NEAR;
    return group / across * (2u * OCEAN_FOAM_REPEAT) + group % across * FOAM_NEAR + thread / FOAM_NEAR * OCEAN_FOAM_REPEAT + thread % FOAM_NEAR;
}

// water.Gpu_Ocean_Foam.
struct Foam_Params {
    int2 low;      // the storage texel of the lowest corner of the grid
    int2 moved;    // texels the lowest corner moved since the frame before
    float4 phase_x; // of each cascade, the lowest corner in repeats of its patch
    float4 phase_z;
    float4 sides;  // m, of the patch of each cascade
    float texel;   // m
    float dt;      // s
    float bias;
    float rate;    // a second, for each unit of the Jacobian under bias
    float decay;   // s
    uint fresh;
    int2 corner;   // the texel of the world of the lowest corner, as i32 wrap it (water.ocean_record)
    uint4 maps;    // B of each cascade
};
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Foam_Params> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS3, 0)]] RWStructuredBuffer<float> foam : register(MIRAI_REGISTER(u, SLOT_PASS3), space0);
[[vk::binding(SLOT_PASS4, 0)]] [[vk::image_format("r8")]] RWTexture2D<float> foam_map : register(MIRAI_REGISTER(u, SLOT_PASS4), space0);
// 2 x 1: x and z of the corner, each an i32 of four bytes.
[[vk::binding(SLOT_PASS5, 0)]] [[vk::image_format("rgba8")]] RWTexture2D<float4> foam_corner : register(MIRAI_REGISTER(u, SLOT_PASS5), space0);

float4 bytes_of(int v) {
    uint u = asuint(v);
    return float4(uint4(u, u >> 8u, u >> 16u, u >> 24u) & 0xffu) / 255.0;
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 thread : SV_GroupThreadID) {
    uint2 id = foam_texel(group.xy, thread.xy);
    if (any(id >= uint2(OCEAN_FOAM_SIDE))) return;
    if (all(id == 0u)) {
        foam_corner[uint2(0u, 0u)] = bytes_of(params.corner.x);
        foam_corner[uint2(1u, 0u)] = bytes_of(params.corner.y);
    }
    int2 stored = int2(id);
    // Its place in the grid from the lowest corner, and whether it was in the grid of the frame before.
    int2 local = (stored - params.low + OCEAN_FOAM_SIDE) % OCEAN_FOAM_SIDE;
    int2 before = local + params.moved;
    bool entered = params.fresh != 0u || any(before < 0) || any(before >= OCEAN_FOAM_SIDE);
    float2 rest = (float2(local) + 0.5) * params.texel;
    float4 b = float4(0.0);
    for (uint c = 0u; c < OCEAN_CASCADES; c++) {
        float2 uv = float2(params.phase_x[c], params.phase_z[c]) + rest / params.sides[c];
        // The inverse transform puts sample i at i / N. Centre its texel on it.
        uv += 0.5 / float(OCEAN_SIZE);
        b += material_textures[params.maps[c]].SampleLevel(material_sampler, uv, 0.0);
    }
    float j = ocean_jacobian(b);
    uint at = uint(stored.y * OCEAN_FOAM_SIDE + stored.x);
    float kept = entered ? 0.0 : foam[at];
    float made = saturate(kept * exp(-params.dt / max(params.decay, 1e-3)) + params.rate * max(params.bias - j, 0.0) * params.dt);
    foam[at] = made;
    foam_map[id] = made;
}
