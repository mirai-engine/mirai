#include "native.slang"
// The rows of the spectral ocean, a group each: of each mode, h~(k,t) of Tessendorf eq. 43 at the time of the
// frame and the spectra of the eight real fields of it, two to a complex value (physics.spectrum_packed):
// P0 = h + i Dx, P1 = Dz + i dh/dx, P2 = dh/dz + i dDx/dx, P3 = dDz/dz + i dDx/dz; and their transform along x.
#include <shared_constants.slang>
#include "water_ocean_line.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Ocean_Params> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS0, 0)]] StructuredBuffer<Ocean_Mode> modes : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
// [cascade][column][row] so the next transform reads adjacent rows
[[vk::binding(SLOT_PASS1, 0)]] RWStructuredBuffer<Ocean_Fields> spectra : register(MIRAI_REGISTER(u, SLOT_PASS1), space0);

Ocean_Fields fields_of(Ocean_Mode mode) {
    float cycles = mode.k.z * params.turn;
    float phase = 6.2831853 * (cycles - floor(cycles));
    float c = cos(phase), s = sin(phase);
    float2 h = float2(mode.h.x * c - mode.h.y * s + mode.h.z * c + mode.h.w * s,
                      mode.h.x * s + mode.h.y * c + mode.h.w * c - mode.h.z * s) * params.gain;
    float2 k = mode.k.xy;
    float number = length(k);
    Ocean_Fields p;
    p.re = p.im = float4(0.0);
    if (!(number > 0.0)) return p;
    // D = +i (k / |k|) h~, the sign of Gerstner (physics.spectrum_packed says why), and i k h~: of each value,
    // the share of h~ and that of i h~ = (-h.y, h.x), its second field times i.
    float2 along = k / number;
    float4 plain = float4(1.0 - along.x, -k.x, 0.0, -k.y * along.y);
    float4 turned = float4(0.0, along.y, k.y - k.x * along.x, -k.x * along.y);
    p.re = plain * h.x - turned * h.y;
    p.im = plain * h.y + turned * h.x;
    return p;
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 thread : SV_GroupThreadID) {
    uint base = (params.step + group.y) * OCEAN_GRID;
    uint row = base + group.x * OCEAN_SIZE;
    Ocean_Fields v[4];
    for (uint k = 0u; k < 4u; k++) v[k] = fields_of(modes[row + ocean_line_from(thread.x, k)]);
    ocean_line(thread.x, v);
    for (uint k = 0u; k < 4u; k++) spectra[base + ocean_line_to(thread.x, k) * OCEAN_SIZE + group.x] = v[k];
}
