#include "native.slang"
// The foam of the spectral ocean around the camera (water.ocean_record): a
// grid of the world whose texel w is kept at w modulo its side. Each texel
// takes the maps of every cascade at its place of rest and the Jacobian of
// the whole map x -> x + lambda D there (Tessendorf eq. 45); its foam decays
// by 1/e in decay seconds and grows at rate a second for each unit the
// Jacobian is under bias. A texel that entered the grid since the frame before
// starts without foam. A thread writes four texels along x and their bytes,
// which the renderer copies into the R8 texture of the grid.
#include <shared_constants.slang>
#include "water_ocean.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

static const int FOAM_SIDE = 1024; // water.OCEAN_FOAM_SIDE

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
    uint2 pad;
};
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Foam_Params> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS2, 0)]] StructuredBuffer<uint2> maps : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS3, 0)]] RWStructuredBuffer<float> foam : register(MIRAI_REGISTER(u, SLOT_PASS3), space0);
[[vk::binding(SLOT_PASS4, 0)]] RWStructuredBuffer<uint> foam_bytes : register(MIRAI_REGISTER(u, SLOT_PASS4), space0);

// Map m of cascade c at uv, in repeats of its patch: bilinear, repeating.
float4 map_at(uint c, uint m, float2 uv) {
    // Value i of the inverse transform is the field at uv = i / N (as physics.spectrum_fields_at reads it).
    float2 at = (uv - floor(uv)) * float(OCEAN_SIZE);
    float2 low = floor(at);
    float2 f = at - low;
    int2 i0 = int2(low);
    uint first = (c * OCEAN_MAPS + m) * OCEAN_GRID;
    float4 v[4];
    for (uint k = 0u; k < 4u; k++) {
        uint2 i = uint2((i0 + int2(k & 1u, k >> 1u)) & int(OCEAN_SIZE - 1u));
        v[k] = ocean_unpack(maps[first + i.y * OCEAN_SIZE + i.x]);
    }
    return lerp(lerp(v[0], v[1], f.x), lerp(v[2], v[3], f.x), f.y);
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    if (id.x >= uint(FOAM_SIDE / 4) || id.y >= uint(FOAM_SIDE)) return;
    uint packed = 0u;
    for (uint b = 0u; b < 4u; b++) {
        int2 stored = int2(int(id.x * 4u + b), int(id.y));
        // Its place in the grid from the lowest corner, and whether it was in the grid of the frame before.
        int2 local = (stored - params.low + FOAM_SIDE) % FOAM_SIDE;
        int2 before = local + params.moved;
        bool entered = params.fresh != 0u || any(before < 0) || any(before >= FOAM_SIDE);
        float2 rest = (float2(local) + 0.5) * params.texel;
        float4 a = float4(0.0), m = float4(0.0);
        for (uint c = 0u; c < OCEAN_CASCADES; c++) {
            float2 uv = float2(params.phase_x[c], params.phase_z[c]) + rest / params.sides[c];
            a += map_at(c, 0u, uv);
            m += map_at(c, 1u, uv);
        }
        float j = ocean_jacobian(a, m);
        uint at = uint(stored.y * FOAM_SIDE + stored.x);
        float kept = entered ? 0.0 : foam[at];
        float made = saturate(kept * exp(-params.dt / max(params.decay, 1e-3)) + params.rate * max(params.bias - j, 0.0) * params.dt);
        foam[at] = made;
        packed |= uint(made * 255.0 + 0.5) << (8u * b);
    }
    foam_bytes[id.y * uint(FOAM_SIDE / 4) + id.x] = packed;
}
