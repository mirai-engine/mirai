// The fluids of a frame of the water and the waves of Gerstner of their
// surfaces: the twin of wave_point and wave_surface of the physics
// (plugins/physics/runtime/sim/fluid_waves.odin), on the terms the CPU makes
// for each body (water.bodies_relative). What the shaders draw, light and
// cut is the surface the bodies float on.
#ifndef WATER_WAVES_SLANG
#define WATER_WAVES_SLANG

static const uint WATER_WAVES = 8u;

// water.Gpu_Body: a fluid of the frame.
struct Water_Body {
    float4 to_box[3]; // rows: from the world to its box, whose sides are 1
    float4 surface;   // x the height of its still surface; y what it fills of its box (MEDIA_*); z how many of frame.media.places outrank it, from the first; w priority
    float4 look;      // x caustics, y the share of absorption diffuse light takes (water.diffuse_share), z the index of refraction of its surface, w its waves
    float4 absorption; // xyz 1/m it takes of red, green and blue light; w of a spectral ocean, how far its waves reach (0 for others)
    float4 waves[WATER_WAVES]; // of a plane: physics.Wave_Term k along x and z, amplitude, across; of an ocean, of each cascade: its side, x and z of the origin in repeats of it (0 to 1) and its mean square slope
    float4 phases[2];          // of each wave, at the origin and the time of the frame; of an ocean, the indices of the textures of its maps A and B
    float4 ripples;            // of a plane with ripples (physics.fluid_ripples): x 1, y m of a cell, z and w the lowest corner of their grid; else 0
};
static const int WATER_RIPPLE_CELLS = 64; // physics.RIPPLE_CELLS

// Whether a body is a spectral ocean (.agents/skills/mirai-world/references/oceanography.md), whose surface its maps hold.
bool water_is_ocean(Water_Body b) { return b.absorption.w > 0.0; }

uint water_wave_count(Water_Body b) { return uint(b.look.w); }
float water_wave_phase(Water_Body b, uint i) { return b.phases[i >> 2u][i & 3u]; }

// What the waves leave of a wave at a point: weight 1, all of it.
struct Water_Point {
    float3 offset; // from the point of the still surface where the water rests
    float3 normal;
    float2x2 j;    // how the place it reaches changes with where it rests
};

// Where the water that rests at p (x and z of the place of the frame) is, with
// each wave scaled by its weight (1 at the physics, less where a mesh is too
// coarse to show it); wave_point.
Water_Point water_wave_point(Water_Body b, float2 p, float weights[WATER_WAVES]) {
    Water_Point w;
    w.offset = float3(0.0);
    w.j = float2x2(1.0, 0.0, 0.0, 1.0);
    float2 slope = float2(0.0);
    uint count = water_wave_count(b);
    for (uint i = 0u; i < count; i++) {
        float4 wave = b.waves[i];
        float amplitude = wave.z * weights[i], across = wave.w * weights[i];
        float theta = dot(wave.xy, p) + water_wave_phase(b, i);
        float s = sin(theta), c = cos(theta);
        float number = length(wave.xy);
        float2 d = wave.xy / number;
        w.offset.x -= across * d.x * s;
        w.offset.z -= across * d.y * s;
        w.offset.y += amplitude * c;
        slope -= amplitude * s * wave.xy;
        float bend = across * number * c;
        w.j[0][0] -= bend * d.x * d.x;
        w.j[0][1] -= bend * d.x * d.y;
        w.j[1][0] -= bend * d.y * d.x;
        w.j[1][1] -= bend * d.y * d.y;
    }
    float3 along_x = float3(w.j[0][0], slope.x, w.j[1][0]);
    float3 along_z = float3(w.j[0][1], slope.y, w.j[1][1]);
    float3 n = cross(along_z, along_x);
    w.normal = dot(n, n) > 1e-20 ? normalize(n) : float3(0.0, 1.0, 0.0);
    return w;
}

Water_Point water_wave_point(Water_Body b, float2 p) {
    float weights[WATER_WAVES] = { 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0 };
    return water_wave_point(b, p, weights);
}

#include "water_ocean.slang"
import texture_table;

// Value i of the inverse transform is the field at i / N. The same half-texel
// shift keeps that centre fixed across the levels the sheet blends.
float4 water_ocean_map(Water_Body b, uint cascade, uint map, float2 uv, float lod) {
    uint index = asuint(b.phases[map][cascade]);
    if (index == 0xffffffffu || !(lod < float(OCEAN_LEVELS - 1u))) return float4(0.0);
    return material_textures[mirai_nonuniform(index)].SampleLevel(material_sampler,
        uv + 0.5 / float(OCEAN_SIZE), max(lod, 0.0));
}

// The slope along x and z of the waves of a cascade.
float2 water_ocean_slope(Water_Body b, uint cascade, float2 uv) {
    return float2(water_ocean_map(b, cascade, 1u, uv, 0.0).x, water_ocean_map(b, cascade, 0u, uv, 0.0).w);
}

// The ocean at rest point p (physics.spectrum_point). Fade the displacements
// and their derivatives together before forming the normal at the sheet's rim.
Water_Point water_ocean_point(Water_Body b, float2 p, float lods[OCEAN_CASCADES], float weight) {
    float4 a = float4(0.0), m = float4(0.0);
    for (uint c = 0u; c < OCEAN_CASCADES; c++) {
        float4 cascade = b.waves[c];
        if (!(cascade.x > 0.0)) continue;
        float2 uv = cascade.yz + p / cascade.x;
        a += water_ocean_map(b, c, 0u, uv, lods[c]);
        m += water_ocean_map(b, c, 1u, uv, lods[c]);
    }
    a *= weight;
    m *= weight;
    Water_Point w;
    w.offset = a.xyz;
    w.j = float2x2(1.0 + m.z, m.y, m.y, 1.0 + m.w);
    w.normal = ocean_normal(a, m);
    return w;
}

Water_Point water_ocean_point(Water_Body b, float2 p) {
    float lods[OCEAN_CASCADES] = { 0.0, 0.0, 0.0, 0.0 };
    return water_ocean_point(b, p, lods, 1.0);
}

// The height of the surface of a body over x and z of the place of the frame,
// and its normal: its still surface, and its waves found back by Newton to
// where the water rests (wave_surface). least: the least Jacobian along
// that way, or zero on a miss. Near zero the map folds.
float water_surface_at(Water_Body b, float2 xz, out float3 normal, out float least, bool band = false) {
    normal = float3(0.0, 1.0, 0.0);
    least = 1.0;
#ifdef WATER_STAGE
    // Cell culling and the pixels of the lens must agree on the same surface.
    float height_at_lens;
    if (band && media_band_at(xz, height_at_lens, normal)) return height_at_lens;
#endif
    if (water_is_ocean(b)) {
        // Start with the displacement itself. The local Jacobian can point
        // across a fold when the first step spans several short waves.
        Water_Point kept = water_ocean_point(b, xz);
        float2 p = xz - kept.offset.xz;
        float best = dot(kept.offset.xz, kept.offset.xz);
        const float tolerance2 = 0.01 * 0.01; // one centimetre, squared
        for (int k = 0; ; k++) {
            if (best < tolerance2) break;
            Water_Point w = water_ocean_point(b, p);
            float det = w.j[0][0] * w.j[1][1] - w.j[0][1] * w.j[1][0];
            least = min(least, det);
            if (!(det > 1e-3)) break;
            float2 miss = p + w.offset.xz - xz;
            float far = dot(miss, miss);
            if (far < best) { best = far; kept = w; }
            if (k == 3) break;
            p -= float2(w.j[1][1] * miss.x - w.j[0][1] * miss.y, w.j[0][0] * miss.y - w.j[1][0] * miss.x) / det;
        }
        if (!(best < tolerance2)) least = 0.0;
        normal = kept.normal;
        return b.surface.x + kept.offset.y;
    }
    if (water_wave_count(b) == 0u) return b.surface.x;
    // Newton from the place, physics.WAVE_ITERATIONS steps; of its iterates the one that misses least
    // (physics.wave_surface).
    float2 p = xz;
    float best = 3.4e38;
    float height = 0.0;
    for (int k = 0; k <= 3; k++) {
        Water_Point w = water_wave_point(b, p);
        float2 miss = p + w.offset.xz - xz;
        float far = dot(miss, miss);
        if (far < best) { best = far; height = w.offset.y; normal = w.normal; }
        float det = w.j[0][0] * w.j[1][1] - w.j[0][1] * w.j[1][0];
        if (far == 0.0 || k == 3 || !(abs(det) > 1e-6)) break;
        p -= float2(w.j[1][1] * miss.x - w.j[0][1] * miss.y, w.j[0][0] * miss.y - w.j[1][0] * miss.x) / det;
    }
    return b.surface.x + height;
}

float water_surface_at(Water_Body b, float2 xz, out float3 normal) {
    float least;
    return water_surface_at(b, xz, normal, least);
}

float water_surface_at(Water_Body b, float2 xz) {
    float3 normal;
    return water_surface_at(b, xz, normal);
}

// Whether a surface, with its waves or still, may cross a cell of the lens of a view, from its corners: they
// are not all on one side of it by more than their height over it changes across the cell, or it folds by one.
static const float WATER_FOLDS = 0.3;    // the Jacobian under which it may
static const float WATER_STRAYS = 0.002; // m the heights Newton finds side by side stray at the edges of the texels of the maps
bool water_crosses(Water_Body b, bool waves, float3 lens[4], bool band = false) {
    float low = 3.4e38, high = -3.4e38;
    for (uint i = 0u; i < 4u; i++) {
        float3 normal;
        float least = 1.0;
        float over = lens[i].y - (waves ? water_surface_at(b, lens[i].xz, normal, least, band) : b.surface.x);
        if (least < WATER_FOLDS) return true;
        low = min(low, over);
        high = max(high, over);
    }
    float margin = high - low + WATER_STRAYS;
    return low <= margin && high >= -margin;
}

// How far the waves of a body reach over and under its still surface.
float water_wave_reach(Water_Body b) {
    if (water_is_ocean(b)) return b.absorption.w;
    float reach = 0.0;
    for (uint i = 0u; i < water_wave_count(b); i++) reach += b.waves[i].z;
    return reach;
}
#endif
