// What the stages of the water share: its fluids of the frame and the small
// waves of its surfaces, which its material bends the light with and its
// caustics follow.
#ifndef WATER_SLANG
#define WATER_SLANG
#include "fog_pattern.slang"
#include "box_interval.slang"

// The trains of small waves over a surface of water: each runs along a
// direction of whole turns across WATER_DETAIL_SIZE metres, so what they make
// repeats across that size, at the speed of waves of its length in deep water.
static const float WATER_DETAIL_SIZE = 8.0;
// The 3-4-5 rotation in fog_pattern shares the grid every five repeats.
static const float WATER_CAUSTIC_TURNS = 5.0;
static const float WATER_CAUSTIC_PATCHES = 280.0;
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
float2 water_detail(float2 xz, float time, float2 dx, float2 dy, out float3 covariance) {
    float2 detail = float2(0.0);
    covariance = float3(0.0);
    [unroll]
    for (int i = 0; i < WATER_TRAINS; i++) {
        float3 train = WATER_TRAIN[i];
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

// Choose the same patch on the sheet as in the light it focuses.
float water_patch(float2 xz, int3 origin) {
    float2 place = xz + origin_wrap(origin, float3(WATER_CAUSTIC_PATCHES)).xz;
    return sun_pattern_choice(place / WATER_CAUSTIC_PATCHES);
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
};
static const uint WATER_CAUSTICS_SHARP = 1u; // water.WATER_CAUSTICS_SHARP
static const uint WATER_LIGHT_UNRIPPLED = 2u; // water.WATER_LIGHT_UNRIPPLED
// m under the surface of the planes of the caustic pattern, a layer each (water.CAUSTIC_PLANES): twice as deep
// each, as the light focuses and spreads again on a scale of the depth.
static const uint WATER_CAUSTIC_PLANES = 5u;
static const float WATER_CAUSTIC_DEPTHS[WATER_CAUSTIC_PLANES] = { 1.5, 3.0, 6.0, 12.0, 24.0 };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Water_Params> water : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);

[[vk::binding(SLOT_PASS4, 0)]] StructuredBuffer<Water_Body> bodies : register(MIRAI_REGISTER(t, SLOT_PASS4), space0);

bool water_inside(Water_Body b, float3 position) {
    if (b.surface.y > 0.5) {
        float reach = water_wave_reach(b);
        if (position.y <= b.surface.x - reach || position.y > b.surface.x + reach) return position.y <= b.surface.x;
        return position.y <= water_surface_at(b, position.xz);
    }
    return all(abs(transform_point(b.to_box, position)) <= 0.5);
}

struct Water_Dry_Boxes : IDry_Boxes {
    uint dry_count() { return water.count; }
    float dry_priority_of(uint i) { Water_Body b = bodies[i]; return b.surface.z > 0.5 ? b.surface.w : DRY_NONE; }
    bool dry_holds(uint i, float3 position) { return water_inside(bodies[i], position); }
};

// The fluid a point is in under its surface, out of the dry boxes of higher
// priority it is in; -1 in none.
int water_at(float3 position) {
    int found = -1;
    Water_Dry_Boxes boxes;
    float dry = dry_priority(boxes, position);
    for (uint i = 0u; i < water.count; i++) {
        Water_Body b = bodies[i];
        // A dry cabin can occupy the whole screen within reach of the waves.
        // Reject it before inverting the displaced surface for every pixel.
        if (b.surface.z > 0.5 || dry_takes(dry, b.surface.w)) continue;
        if (found >= 0 && b.surface.w <= bodies[found].surface.w) continue;
        if (water_inside(b, position)) found = int(i);
    }
    return found;
}

// The direction the light of the sun goes in under a flat surface of an index of refraction.
float3 water_sun_under(float ior) {
    return refract(-frame.sun_direction.xyz, float3(0.0, 1.0, 0.0), 1.0 / ior);
}

// The way back from a point under the surface of a body, up along toward,
// to where its light crossed the surface: over waves, the surface where it
// crosses it. under: the depth of the point there, 0 or less over the surface;
// normal: of the surface where the light crossed it (up on a still one).
float2 water_crossed(Water_Body b, float3 position, float3 toward, out float under, out float3 normal) {
    bool plane = b.surface.y > 0.5;
    normal = float3(0.0, 1.0, 0.0);
    under = (plane ? water_surface_at(b, position.xz, normal) : b.surface.x) - position.y;
    float rise = max(toward.y, 0.2);
    float2 crossed = position.xz + toward.xz * (under / rise);
    // Over waves (of Gerstner or of the spectral ocean, whose look.w counts no trains) the surface where the way
    // crosses it; a still plane gives the same again.
    if (plane && under > 0.0) {
        under = max(water_surface_at(b, crossed, normal) - position.y, 0.0);
        crossed = position.xz + toward.xz * (under / rise);
    }
    return crossed;
}

float2 water_crossed(Water_Body b, float3 position, float3 toward, out float under) {
    float3 normal;
    return water_crossed(b, position, toward, under, normal);
}

// What of the light that reaches a point at a depth under a body, from up
// along toward, the water lets through: exp(-taken x the way to the surface),
// within the box of a prism. taken: 1/m of each color, the absorption of the
// body for a beam, less for diffuse light (water_diffuse_through).
float3 water_through(Water_Body b, float3 position, float3 toward, float under, float3 taken) {
    float way = under / max(toward.y, 0.2);
    if (b.surface.y < 0.5) {
        float3 o = transform_point(b.to_box, position);
        float3 d = transform_vector(b.to_box, toward);
        way = min(way, max(box_interval(o, d, float3(0.5)).y, 0.0));
    }
    return exp(-taken * max(way, 0.0));
}

// What the water lets through of the diffuse light that comes down to a
// point at a depth: straight up, at the share of absorption diffuse light
// takes (water.diffuse_share).
float3 water_diffuse_through(Water_Body b, float3 position, float under) {
    return water_through(b, position, float3(0.0, 1.0, 0.0), under, b.absorption.xyz * b.look.y);
}
#endif
