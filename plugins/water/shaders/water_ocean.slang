// What the stages of the spectral ocean share (.agents/skills/mirai-world/references/oceanography.md):
// the modes the CPU makes (physics.spectrum_mode), the grids of each cascade
// and the maps the resolve writes for the sheet and the surface program.
#ifndef WATER_OCEAN_SLANG
#define WATER_OCEAN_SLANG
#include "halves.slang"

static const uint OCEAN_CASCADES = 4u;  // physics.SPECTRUM_CASCADES
static const uint OCEAN_SIZE = 256u;    // physics.SPECTRUM_SIZE
static const uint OCEAN_GRID = OCEAN_SIZE * OCEAN_SIZE;
static const uint OCEAN_MAPS = 2u;      // water.OCEAN_MAPS: A and B of each cascade
// Levels of each map: 0 the map, then each the average of 2 x 2 texels of the one before, down to one texel.
static const uint OCEAN_LEVELS = 9u;    // water.OCEAN_LEVELS
static const uint OCEAN_CHAIN = 21845u; // texels of levels 1 to 8 of a map: sum of (256 >> l)^2

// water.Gpu_Ocean_Mode, of physics.Spectrum_Mode.
struct Ocean_Mode {
    float4 h; // h~0(k) and the conjugate of h~0(-k) (Tessendorf eq. 42-43)
    float4 k; // x, z of k in radians a metre; z the quantized frequency in turns of 2 pi / T (eq. 35)
};

// water.Gpu_Ocean_Params.
struct Ocean_Params {
    float turn;       // the time of the frame over the repeat time, 0 to 1
    float choppiness; // lambda of eq. 44
    uint step;        // of the transform: 0 rows, 1 columns; of the levels, the level written
    float gain;       // sqrt(A) of eq. 40: the modes are of A = 1
};

// The first texel of a level of map m of cascade c in the buffer of the maps: every level 0, as the textures
// copy them, then the chain of each map ([cascade][map][level 1 .. 8][row][column]).
uint ocean_level_first(uint c, uint m, uint level) {
    if (level == 0u) return (c * OCEAN_MAPS + m) * OCEAN_GRID;
    uint first = OCEAN_CASCADES * OCEAN_MAPS * OCEAN_GRID + (c * OCEAN_MAPS + m) * OCEAN_CHAIN;
    for (uint j = 1u; j < level; j++) { uint side = OCEAN_SIZE >> j; first += side * side; }
    return first;
}

// The four RGBA16F texels of a map texel, packed as the textures take them.
uint2 ocean_pack(float4 v) {
    v = clamp(v, -65504.0, 65504.0);
    return uint2(half_nearest(v.x) | (half_nearest(v.y) << 16u), half_nearest(v.z) | (half_nearest(v.w) << 16u)); }
float4 ocean_unpack(uint2 w) { return float4(half_value(w.x & 0xffffu), half_value(w.x >> 16u), half_value(w.y & 0xffffu), half_value(w.y >> 16u)); }

// The surface from the summed maps: A = (lambda Dx, h, lambda Dz, lambda dDx/dz), B = (dh/dx, dh/dz,
// lambda dDx/dx, lambda dDz/dz). Its tangents along x and z of the rest point and their normal.
float3 ocean_normal(float4 a, float4 b) {
    float3 along_x = float3(1.0 + b.z, b.x, a.w);
    float3 along_z = float3(a.w, b.y, 1.0 + b.w);
    float3 n = cross(along_z, along_x);
    return dot(n, n) > 1e-20 ? normalize(n) : float3(0.0, 1.0, 0.0);
}

// The Jacobian of x -> x + lambda D of the summed maps (eq. 45).
float ocean_jacobian(float4 a, float4 b) { return (1.0 + b.z) * (1.0 + b.w) - a.w * a.w; }
#endif
