// The inverse transform of a line of OCEAN_SIZE values of the spectral ocean, the four complex fields of a
// cascade at once (water_ocean_rows.comp, water_ocean_columns.comp): a group of 64 threads, each four
// values in registers a stage. Radix 4 in place on data in reversed order of its base 4 digits, unscaled and
// with the sign of exp(+i k.x): h(x) is the sum of Tessendorf eq. 36.
#ifndef WATER_OCEAN_LINE_SLANG
#define WATER_OCEAN_LINE_SLANG
#include "water_ocean.slang"

static const uint OCEAN_THREADS = OCEAN_SIZE / 4u;

// exp(2 pi i n / OCEAN_SIZE) of the first quarter of the turn.
static const float2 OCEAN_TURNS[OCEAN_THREADS] = {
    float2(1.0, 0.0), float2(0.999698819, 0.0245412285), float2(0.998795456, 0.0490676743),
    float2(0.997290457, 0.0735645636), float2(0.995184727, 0.0980171403), float2(0.992479535, 0.122410675),
    float2(0.98917651, 0.146730474), float2(0.985277642, 0.170961889), float2(0.98078528, 0.195090322),
    float2(0.97570213, 0.21910124), float2(0.970031253, 0.24298018), float2(0.963776066, 0.266712757),
    float2(0.956940336, 0.290284677), float2(0.949528181, 0.31368174), float2(0.941544065, 0.336889853),
    float2(0.932992799, 0.359895037), float2(0.923879533, 0.382683432), float2(0.914209756, 0.405241314),
    float2(0.903989293, 0.427555093), float2(0.893224301, 0.44961133), float2(0.881921264, 0.471396737),
    float2(0.870086991, 0.492898192), float2(0.85772861, 0.514102744), float2(0.844853565, 0.53499762),
    float2(0.831469612, 0.555570233), float2(0.817584813, 0.575808191), float2(0.803207531, 0.595699304),
    float2(0.788346428, 0.615231591), float2(0.773010453, 0.634393284), float2(0.757208847, 0.653172843),
    float2(0.740951125, 0.671558955), float2(0.724247083, 0.689540545), float2(0.707106781, 0.707106781),
    float2(0.689540545, 0.724247083), float2(0.671558955, 0.740951125), float2(0.653172843, 0.757208847),
    float2(0.634393284, 0.773010453), float2(0.615231591, 0.788346428), float2(0.595699304, 0.803207531),
    float2(0.575808191, 0.817584813), float2(0.555570233, 0.831469612), float2(0.53499762, 0.844853565),
    float2(0.514102744, 0.85772861), float2(0.492898192, 0.870086991), float2(0.471396737, 0.881921264),
    float2(0.44961133, 0.893224301), float2(0.427555093, 0.903989293), float2(0.405241314, 0.914209756),
    float2(0.382683432, 0.923879533), float2(0.359895037, 0.932992799), float2(0.336889853, 0.941544065),
    float2(0.31368174, 0.949528181), float2(0.290284677, 0.956940336), float2(0.266712757, 0.963776066),
    float2(0.24298018, 0.970031253), float2(0.21910124, 0.97570213), float2(0.195090322, 0.98078528),
    float2(0.170961889, 0.985277642), float2(0.146730474, 0.98917651), float2(0.122410675, 0.992479535),
    float2(0.0980171403, 0.995184727), float2(0.0735645636, 0.997290457), float2(0.0490676743, 0.998795456),
    float2(0.0245412285, 0.999698819),
};

groupshared Ocean_Fields line[OCEAN_SIZE];

Ocean_Fields ocean_turned(Ocean_Fields v, float2 w) {
    Ocean_Fields r;
    r.re = v.re * w.x - v.im * w.y;
    r.im = v.re * w.y + v.im * w.x;
    return r;
}

// The transform of four values, in place.
void ocean_four(inout Ocean_Fields v[4]) {
    float4 a_re = v[0].re + v[2].re, a_im = v[0].im + v[2].im;
    float4 b_re = v[0].re - v[2].re, b_im = v[0].im - v[2].im;
    float4 c_re = v[1].re + v[3].re, c_im = v[1].im + v[3].im;
    float4 d_re = v[3].im - v[1].im, d_im = v[1].re - v[3].re; // i (v1 - v3)
    v[0].re = a_re + c_re;
    v[0].im = a_im + c_im;
    v[1].re = b_re + d_re;
    v[1].im = b_im + d_im;
    v[2].re = a_re - c_re;
    v[2].im = a_im - c_im;
    v[3].re = b_re - d_re;
    v[3].im = b_im - d_im;
}

// Which value of the line thread t takes as v[k] of ocean_line, and which one v[k] is once it returns.
uint ocean_line_from(uint t, uint k) { return ((t & 3u) << 4u | (t & 12u) | t >> 4u) + k * OCEAN_THREADS; }
uint ocean_line_to(uint t, uint k) { return t + k * OCEAN_THREADS; }

void ocean_line(uint t, inout Ocean_Fields v[4]) {
    ocean_four(v);
    for (uint k = 0u; k < 4u; k++) line[4u * t + k] = v[k];
    for (uint span = 4u; span < OCEAN_SIZE; span *= 4u) {
        GroupMemoryBarrierWithGroupSync();
        uint position = t & (span - 1u);
        uint first = (t - position) * 4u + position;
        float2 w = OCEAN_TURNS[position * (OCEAN_THREADS / span)];
        float2 w2 = float2(w.x * w.x - w.y * w.y, 2.0 * w.x * w.y);
        float2 w3 = float2(w2.x * w.x - w2.y * w.y, w2.x * w.y + w2.y * w.x);
        v[0] = line[first];
        v[1] = ocean_turned(line[first + span], w);
        v[2] = ocean_turned(line[first + 2u * span], w2);
        v[3] = ocean_turned(line[first + 3u * span], w3);
        ocean_four(v);
        // Each thread reads and writes its own four alone in a stage: only the next stage needs the sync.
        if (span < OCEAN_THREADS) for (uint k = 0u; k < 4u; k++) line[first + k * span] = v[k];
    }
}
#endif
