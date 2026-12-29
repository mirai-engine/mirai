// What the stages of the spectral ocean share (.agents/skills/mirai-world/references/oceanography.md):
// the modes the CPU makes (physics.spectrum_mode), the grids of each cascade
// and the maps the columns write into their textures for the sheet and the surface program.
#ifndef WATER_OCEAN_SLANG
#define WATER_OCEAN_SLANG

static const uint OCEAN_CASCADES = 4u;  // physics.SPECTRUM_CASCADES
static const uint OCEAN_SIZE = 256u;    // physics.SPECTRUM_SIZE
static const uint OCEAN_GRID = OCEAN_SIZE * OCEAN_SIZE;
static const uint OCEAN_MAPS = 3u;      // water.OCEAN_MAPS: A, B and slope moments
// Levels of each map: 0 the map, then each the average of 2 x 2 texels of the one before, down to one texel.
static const uint OCEAN_LEVELS = 9u;    // water.OCEAN_LEVELS

// water.Gpu_Ocean_Mode, of physics.Spectrum_Mode.
struct Ocean_Mode {
    float4 h; // h~0(k) and the conjugate of h~0(-k) (Tessendorf eq. 42-43)
    float4 k; // x, z of k in radians a metre; z the quantized frequency in turns of 2 pi / T (eq. 35)
};

// The four complex fields of a texel (water_ocean_rows.comp), P0 to P3 in x to w.
struct Ocean_Fields {
    float4 re;
    float4 im;
};

// water.Gpu_Ocean_Params.
struct Ocean_Params {
    float turn;       // the time of the frame over the repeat time, 0 to 1
    float choppiness; // lambda of eq. 44
    uint step;        // first cascade of rows, cascade of columns, or first level written
    float slope;      // mean square slope of the cascade
    float gain;       // sqrt(A) of eq. 40: the modes are of A = 1
};

// A texel of a map as its RGBA16F texture keeps it: finite.
float4 ocean_finite(float4 v) { return clamp(v, -65504.0, 65504.0); }

// Fade across the last square ring, measured from the snapped grid centre.
float ocean_wave_weight(float2 grid, float radius) {
    if (!(radius > 0.0)) return 1.0; // previews without a mesh
    return 1.0 - smoothstep(0.5 * radius, radius, max(abs(grid.x), abs(grid.y)));
}

// The surface from the summed maps: A = (lambda Dx, h, lambda Dz, dh/dz), B = (dh/dx, lambda dDx/dz,
// lambda dDx/dx, lambda dDz/dz): the foam reads B alone. Its tangents along x and z of the rest point and
// their normal.
float3 ocean_normal(float4 a, float4 b, float3 fallback = float3(0.0, 1.0, 0.0)) {
    float3 along_x = float3(1.0 + b.z, b.x, b.y);
    float3 along_z = float3(b.y, a.w, 1.0 + b.w);
    float3 n = cross(along_z, along_x);
    return dot(n, n) > 1e-20 ? normalize(n) : fallback;
}

// The Jacobian of x -> x + lambda D of the summed map B (eq. 45).
float ocean_jacobian(float4 b) { return (1.0 + b.z) * (1.0 + b.w) - b.y * b.y; }
#endif
