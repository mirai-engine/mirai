// The fluids of a frame of the water and the waves of Gerstner of their
// surfaces: the twin of wave_point and wave_surface of the physics
// (plugins/physics/runtime/sim/fluid_waves.odin), on the terms the CPU makes
// for each body (water.bodies_relative). What the shaders draw, light and
// cut is the surface the bodies float on.
#ifndef WATER_WAVES_SLANG
#define WATER_WAVES_SLANG

static const uint WATER_WAVES = 8u;

// water.Gpu_Body: a fluid or a dry box of the frame.
struct Water_Body {
    float4 to_box[3]; // rows: from the world to its box, whose sides are 1
    float4 surface;   // x the height of its still surface, y 1 for a plane, z 1 for a dry box, w priority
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

// The maps of a cascade of an ocean at uv, in repeats of its patch: from the world buffer the resolve writes
// where a stage binds it (WATER_OCEAN_BUFFER, as water_ocean_maps), else from the textures the renderer copies
// it into (WATER_OCEAN_TEXTURES); elsewhere none.
#if defined(WATER_OCEAN_BUFFER)
#include "water_ocean.slang"
// A level of a map at uv, bilinear and repeating. Value i of the inverse transform is the field at uv = i / N
// (as physics.spectrum_fields_at reads it); a texel of level l averages 2^l of them, so its centre is
// 2^l - 1 halves of a step of level 0 further.
float4 water_ocean_level(uint cascade, uint map, uint level, float2 uv) {
    uint side = OCEAN_SIZE >> level;
    float2 at = (uv - floor(uv)) * float(side) - 0.5 + 0.5 / float(1u << level);
    float2 low = floor(at);
    float2 f = at - low;
    int2 i0 = int2(low);
    uint first = ocean_level_first(cascade, map, level);
    float4 v[4];
    for (uint k = 0u; k < 4u; k++) {
        uint2 i = uint2((i0 + int2(k & 1u, k >> 1u)) & int(side - 1u));
        v[k] = ocean_unpack(water_ocean_maps[first + i.y * side + i.x]);
    }
    return lerp(lerp(v[0], v[1], f.x), lerp(v[2], v[3], f.x), f.y);
}

// lod: the level, blended between the two around it; past the last, the mean of the map (zero).
float4 water_ocean_map(Water_Body b, uint cascade, uint map, float2 uv, float lod) {
    if (!(lod < float(OCEAN_LEVELS - 1u))) return float4(0.0);
    float level = max(lod, 0.0);
    uint low = uint(level);
    float4 v = water_ocean_level(cascade, map, low, uv);
    float f = level - float(low);
    return f > 0.0 ? lerp(v, water_ocean_level(cascade, map, low + 1u, uv), f) : v;
}
#elif defined(WATER_OCEAN_TEXTURES)
#include "water_ocean.slang"
float4 water_ocean_map(Water_Body b, uint cascade, uint map, float2 uv, float lod) {
    uint index = asuint(b.phases[map][cascade]);
    return index == 0xffffffffu ? float4(0.0) : mirai_sample_texture_level(index, uv + 0.5 / float(OCEAN_SIZE), 0.0);
}
#else
#include "water_ocean.slang"
float4 water_ocean_map(Water_Body b, uint cascade, uint map, float2 uv, float lod) { return float4(0.0); }
#endif

// Where the water of an ocean that rests at p (x and z of the place of the frame) is, with each cascade
// scaled by its weight: its maps A and B summed (physics.spectrum_point).
Water_Point water_ocean_point(Water_Body b, float2 p, float lods[OCEAN_CASCADES]) {
    float4 a = float4(0.0), m = float4(0.0);
    for (uint c = 0u; c < OCEAN_CASCADES; c++) {
        float4 cascade = b.waves[c];
        if (!(cascade.x > 0.0)) continue;
        float2 uv = cascade.yz + p / cascade.x;
        a += water_ocean_map(b, c, 0u, uv, lods[c]);
        m += water_ocean_map(b, c, 1u, uv, lods[c]);
    }
    Water_Point w;
    w.offset = a.xyz;
    w.j = float2x2(1.0 + m.z, a.w, a.w, 1.0 + m.w);
    w.normal = ocean_normal(a, m);
    return w;
}

Water_Point water_ocean_point(Water_Body b, float2 p) {
    float lods[OCEAN_CASCADES] = { 0.0, 0.0, 0.0, 0.0 };
    return water_ocean_point(b, p, lods);
}

// The height of the surface of a body over x and z of the place of the frame,
// and its normal: its still surface, and its waves found back by Newton to
// where the water rests (wave_surface).
float water_surface_at(Water_Body b, float2 xz, out float3 normal) {
    normal = float3(0.0, 1.0, 0.0);
    if (water_is_ocean(b)) {
        // Newton from the place: where the map folds at it, the water over it; else the unfolded iterate that
        // misses least (physics.spectrum_surface).
        float2 p = xz;
        Water_Point w = water_ocean_point(b, p);
        Water_Point kept = w;
        float best = 3.4e38;
        for (int k = 0; k <= 8; k++) {
            float det = w.j[0][0] * w.j[1][1] - w.j[0][1] * w.j[1][0];
            if (!(det > 1e-3)) break;
            float2 miss = p + w.offset.xz - xz;
            float far = dot(miss, miss);
            if (far < best) { best = far; kept = w; }
            if (far < 1e-8 || k == 8) break;
            p -= float2(w.j[1][1] * miss.x - w.j[0][1] * miss.y, w.j[0][0] * miss.y - w.j[1][0] * miss.x) / det;
            w = water_ocean_point(b, p);
        }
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
        if (k == 3 || !(abs(det) > 1e-6)) break;
        p -= float2(w.j[1][1] * miss.x - w.j[0][1] * miss.y, w.j[0][0] * miss.y - w.j[1][0] * miss.x) / det;
    }
    return b.surface.x + height;
}

float water_surface_at(Water_Body b, float2 xz) {
    float3 normal;
    return water_surface_at(b, xz, normal);
}

// How far the waves of a body reach over and under its still surface.
float water_wave_reach(Water_Body b) {
    if (water_is_ocean(b)) return b.absorption.w;
    float reach = 0.0;
    for (uint i = 0u; i < water_wave_count(b); i++) reach += b.waves[i].z;
    return reach;
}
#endif
