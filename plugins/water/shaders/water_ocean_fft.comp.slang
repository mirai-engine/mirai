#include "native.slang"
// The inverse transform of the grids of the spectral ocean, in place: a group
// a line of OCEAN_SIZE complex values in group memory, all the rows of every
// grid, then (step 1) all the columns. Radix 2 on bit-reversed data, unscaled
// and with the sign of exp(+i k.x): h(x) is the sum of Tessendorf eq. 36.
#include <shared_constants.slang>
#include "water_ocean.slang"
#define MIRAI_GROUP_X 128
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Ocean_Params> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS1, 0)]] RWStructuredBuffer<float2> spectra : register(MIRAI_REGISTER(u, SLOT_PASS1), space0);

groupshared float2 values[OCEAN_SIZE];

static const uint OCEAN_BITS = 8u; // log2(OCEAN_SIZE)

// Where element e of line `line` of grid `grid` is.
uint element(uint grid, uint line, uint e) {
    uint at = params.step == 0u ? line * OCEAN_SIZE + e : e * OCEAN_SIZE + line;
    return grid * OCEAN_GRID + at;
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 thread : SV_GroupThreadID) {
    uint line = group.x, grid = group.y;
    uint t = thread.x;
    for (uint e = t; e < OCEAN_SIZE; e += MIRAI_GROUP_X) values[reversebits(e) >> (32u - OCEAN_BITS)] = spectra[element(grid, line, e)];
    GroupMemoryBarrierWithGroupSync();
    for (uint span = 1u; span < OCEAN_SIZE; span <<= 1u) {
        uint position = t & (span - 1u);
        uint i0 = ((t - position) << 1u) + position;
        uint i1 = i0 + span;
        float angle = 3.14159265 * float(position) / float(span);
        float2 w = float2(cos(angle), sin(angle));
        float2 a = values[i0], b = values[i1];
        float2 turned = float2(b.x * w.x - b.y * w.y, b.x * w.y + b.y * w.x);
        // Each thread reads and writes its own pair alone in a stage: only the next stage needs the sync.
        values[i0] = a + turned;
        values[i1] = a - turned;
        GroupMemoryBarrierWithGroupSync();
    }
    for (uint e = t; e < OCEAN_SIZE; e += MIRAI_GROUP_X) spectra[element(grid, line, e)] = values[e];
}
