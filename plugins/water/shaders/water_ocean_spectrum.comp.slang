#include "native.slang"
// The spectra of the frame of the spectral ocean: of each mode of each cascade,
// h~(k,t) of Tessendorf eq. 43 at the time of the frame and the spectra of the
// eight real fields of it, two to a complex value (physics.spectrum_packed):
// P0 = h + i Dx, P1 = Dz + i dh/dx, P2 = dh/dz + i dDx/dx, P3 = dDz/dz + i dDx/dz.
#include <shared_constants.slang>
#include "water_ocean.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Ocean_Params> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS0, 0)]] StructuredBuffer<Ocean_Mode> modes : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
// [cascade][field][row][column]
[[vk::binding(SLOT_PASS1, 0)]] RWStructuredBuffer<float2> spectra : register(MIRAI_REGISTER(u, SLOT_PASS1), space0);

float2 add_i(float2 a, float2 b) { return float2(a.x - b.y, a.y + b.x); } // a + i b

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    if (any(id.xy >= uint2(OCEAN_SIZE)) || id.z >= OCEAN_CASCADES) return;
    uint texel = id.y * OCEAN_SIZE + id.x;
    Ocean_Mode mode = modes[id.z * OCEAN_GRID + texel];
    float cycles = mode.k.z * params.turn;
    float phase = 6.2831853 * (cycles - floor(cycles));
    float c = cos(phase), s = sin(phase);
    float2 h = float2(mode.h.x * c - mode.h.y * s + mode.h.z * c + mode.h.w * s,
                      mode.h.x * s + mode.h.y * c + mode.h.w * c - mode.h.z * s) * params.gain;
    float2 k = mode.k.xy;
    float number = length(k);
    float2 p[4] = { float2(0.0), float2(0.0), float2(0.0), float2(0.0) };
    if (number > 0.0) {
        // D = +i (k / |k|) h~, the sign of Gerstner (physics.spectrum_packed says why), and i k h~.
        float2 turned = float2(-h.y, h.x); // i h
        float2 dx = turned * (k.x / number), dz = turned * (k.y / number);
        float2 hx = turned * k.x, hz = turned * k.y;
        p[0] = add_i(h, dx);
        p[1] = add_i(dz, hx);
        p[2] = add_i(hz, -h * (k.x * k.x / number));
        p[3] = add_i(-h * (k.y * k.y / number), -h * (k.x * k.y / number));
    }
    for (uint f = 0u; f < 4u; f++) spectra[(id.z * 4u + f) * OCEAN_GRID + texel] = p[f];
}
