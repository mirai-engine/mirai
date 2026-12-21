// What the stages of the water share: its fluids of the frame and the small
// waves of its surfaces, which its material bends the light with and its
// caustics follow.
#ifndef WATER_SLANG
#define WATER_SLANG
#include "box_interval.slang"

// The trains of small waves over a surface of water: each runs along a
// direction of whole turns across WATER_DETAIL_SIZE metres, so what they make
// repeats across that size, at the speed of waves of its length in deep water.
static const float WATER_DETAIL_SIZE = 8.0;
static const float WATER_SURFACE_TILES = 64.0;
static const float WATER_SURFACE_SIZE = WATER_SURFACE_TILES * WATER_DETAIL_SIZE;
// The 3-4-5 rotation of the second reading of the sun pattern shares the grid every five repeats.
static const float WATER_CAUSTIC_TURNS = 5.0;
// Directions stratified over four wavelength bands. Spread the energy
// over the headings in each band at a combined RMS slope of 0.048.
static const int WATER_TRAINS = 17;
static const float3 WATER_TRAIN[WATER_TRAINS] = {
    // x, y: turns across WATER_DETAIL_SIZE along x and z; z: height, metres
    float3(-2.0, -3.0, 0.0079), float3(1.0, -3.0, 0.009),
    float3(-3.0, 3.0, 0.00671), float3(5.0, -1.0, 0.00558),
    float3(4.0, 3.0, 0.00569), float3(6.0, 1.0, 0.0032),
    float3(3.0, 6.0, 0.0029), float3(-1.0, -7.0, 0.00275),
    float3(-4.0, 7.0, 0.00242), float3(-9.0, 4.0, 0.00198),
    float3(-1.0, 11.0, 0.00144), float3(-13.0, 4.0, 0.00117),
    float3(-14.0, -6.0, 0.00104), float3(-14.0, -14.0, 0.000801),
    float3(-24.0, 3.0, 0.000535), float3(22.0, 18.0, 0.000455),
    float3(-19.0, 29.0, 0.000373),
};

// Slope in metres per metre. Keep the second moments (xx, zz, xz) of
// the part each pixel cannot resolve, in the direction of each train.
float2 water_detail(float2 xz, float time, float2 dx, float2 dy, out float3 covariance, bool tiled = true) {
    float2 detail = float2(0.0);
    covariance = float3(0.0);
    [unroll]
    for (int i = 0; i < WATER_TRAINS; i++) {
        float3 train = WATER_TRAIN[i];
        // Stagger open-water headings within a swell instead of crossing
        // perpendicular trains at a common period. Quantize the
        // waves on a longer repeat, preserving each band's energy.
        if (!tiled) {
            float heading = (frac(float(i + 1) * 0.618034) - 0.5) * 0.86 + 0.24;
            float2 axis = float2(sin(heading), -cos(heading));
            float2 wave = round(axis * (WATER_SURFACE_TILES * length(train.xy))) / WATER_SURFACE_TILES;
            train.z *= length(train.xy) / length(wave);
            train.xy = wave;
        }
        float2 k = train.xy * (6.2831853 / WATER_DETAIL_SIZE);
        float2 turns = float2(dot(train.xy, dx), dot(train.xy, dy)) / WATER_DETAIL_SIZE;
        // The Gaussian has the pixel's box variance (1/12). Roll off the
        // last octave to zero at Nyquist on either screen axis.
        float band = max(abs(turns.x), abs(turns.y));
        float weight = exp2(-2.3731 * dot(turns, turns)) * (1.0 - smoothstep(0.25, 0.5, band));
        float speed = sqrt(9.81 * length(k));
        float2 slope = train.z * k;
        detail += weight * slope * cos(dot(k, xz) - speed * time + float(i) * 1.7);
        covariance += 0.5 * float3(slope * slope, slope.x * slope.y) * (1.0 - weight * weight);
    }
    return detail;
}

float2 water_detail_slope(float2 xz, float time) {
    float3 covariance;
    return water_detail(xz, time, 0.0, 0.0, covariance);
}

// A place of the world relative to the origin of the render (frame.origin,
// ctx.origin, in steps) on the repeat of the small waves: what the origin adds
// to it (origin.slang).
float2 water_detail_place(float2 xz, int3 origin) {
    return xz + origin_wrap(origin, float3(WATER_DETAIL_SIZE * WATER_CAUSTIC_TURNS)).xz;
}

#endif

#ifdef WATER_STAGE
#include "fog_dry.slang"
#include "water_waves.slang"

// water.Gpu_Params.
struct Water_Params {
    uint count;  // bodies
    uint texels; // across the caustic pattern
    float lens;  // m over and under the near plane where the line of the surface shows on the lens
    float ior;   // of the surface the caustic pattern is made for
    int caustic_body;     // the spectral ocean the pattern is made of, one repeat of a cascade; -1: the detail waves
    uint caustic_cascade; // its cascade
    float caustic_side;   // m: the repeat of the pattern
    uint flags;           // WATER_CAUSTICS_SHARP, WATER_LIGHT_UNRIPPLED
    float sun_radius;     // radians: the angular radius of the sun over the water
    int band_body;        // the plane whose band of waves water_band.comp writes; -1 none
    float band_texel;     // m across a texel of the band
    float2 band_low;      // x and z of the lowest corner of its square
};
static const uint WATER_CAUSTICS_SHARP = 1u; // water.WATER_CAUSTICS_SHARP
static const uint WATER_LIGHT_UNRIPPLED = 2u; // water.WATER_LIGHT_UNRIPPLED
// m under the surface of the planes of the caustic pattern, a layer each (water.CAUSTIC_PLANES): twice as deep
// each, as the light focuses and spreads again on a scale of the depth.
static const uint WATER_CAUSTIC_PLANES = 5u;
static const uint WATER_CAUSTIC_SAMPLES = 256u; // water.CAUSTIC_SAMPLES
static const uint WATER_PHOTON_UNITS = 32768u;
static const float WATER_CAUSTIC_DEPTHS[WATER_CAUSTIC_PLANES] = { 1.5, 3.0, 6.0, 12.0, 24.0 };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Water_Params> water : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);

[[vk::binding(SLOT_PASS4, 0)]] StructuredBuffer<Water_Body> bodies : register(MIRAI_REGISTER(t, SLOT_PASS4), space0);

bool water_inside(Water_Body b, float3 position, out float top, out bool sampled) {
    top = b.surface.x;
    sampled = false;
    if (b.surface.y > 0.5) {
        float reach = water_wave_reach(b);
        if (position.y <= b.surface.x - reach || position.y > b.surface.x + reach) return position.y <= b.surface.x;
        sampled = true;
        top = water_surface_at(b, position.xz);
        return position.y <= top;
    }
    return all(abs(transform_point(b.to_box, position)) <= 0.5);
}

struct Water_Dry_Boxes : IDry_Boxes {
    uint dry_count() { return water.count; }
    float dry_priority_of(uint i) { Water_Body b = bodies[i]; return b.surface.z > 0.5 ? b.surface.w : DRY_NONE; }
    bool dry_holds(uint i, float3 position) {
        float top;
        bool sampled;
        return water_inside(bodies[i], position, top, sampled);
    }
};

// The direction the light of the sun goes in under a flat surface of an index of refraction.
float3 water_sun_under(float ior) {
    return refract(-frame.sun_direction.xyz, float3(0.0, 1.0, 0.0), 1.0 / ior);
}

#endif
