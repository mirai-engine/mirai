#ifndef WATER_RIPPLE_LIGHT_SLANG
#define WATER_RIPPLE_LIGHT_SLANG
// The ripples the bodies make where the light of the sun crosses them (water_light.comp, and their focus
// for the shafts in water_ripple_caustics.comp), after water.slang under WATER_STAGE.
// What keeps the repeats of the pattern from lining up: a second reading of it
// turned by the angle of a 3-4-5 triangle, which shares its grid every
// WATER_CAUSTIC_TURNS repeats so that origin_wrap stays exact, chosen against
// the first in patches narrower than a repeat. The patches have their own
// period, far beyond what a view takes in.
static const float WATER_CAUSTIC_TURNS = 5.0;
static const float WATER_CAUSTIC_PATCHES = 280.0;

// The heights of the ripples the bodies make on the body that has them (Water_Body.ripples), row by row from
// the lowest cell of their grid; one value for none.
[[vk::binding(SLOT_PASS6, 0)]] StructuredBuffer<float> ripples : register(MIRAI_REGISTER(t, SLOT_PASS6), space0);

float ripple_cell(int2 c) {
    if (any(c < 0) || any(c >= int(WATER_RIPPLE_CELLS))) return 0.0;
    return ripples[c.y * WATER_RIPPLE_CELLS + c.x];
}

// The ripples at xz in cells of their grid, between the middles of the cells as the physics takes them.
float ripple_height(float2 at) {
    at -= 0.5;
    int2 i0 = int2(floor(at));
    float2 f = at - float2(i0);
    return lerp(lerp(ripple_cell(i0), ripple_cell(i0 + int2(1, 0)), f.x), lerp(ripple_cell(i0 + int2(0, 1)), ripple_cell(i0 + int2(1, 1)), f.x), f.y);
}

// The slope of the ripples at xz in cells of their grid: the derivative of the bilinear surface between the
// middles of the cells, cells off the grid 0, as the physics feels it (fluid_ripple_at).
float2 ripple_slope(float2 at, float cell) {
    at -= 0.5;
    int2 i0 = int2(floor(at));
    float2 f = at - float2(i0);
    float a = ripple_cell(i0), b = ripple_cell(i0 + int2(1, 0)), c = ripple_cell(i0 + int2(0, 1)), d = ripple_cell(i0 + int2(1, 1));
    return float2((b - a) * (1.0 - f.y) + (d - c) * f.y, (c - a) * (1.0 - f.x) + (d - b) * f.x) / cell;
}

// The slope of the waves the caustic pattern is made of at a crossing: one repeat of the cascade of a spectral
// ocean where it is, or the detail waves (as pattern_varied reads them).
float2 pattern_slope(float2 crossed) {
    if (water.caustic_body >= 0) {
        float4 cascade = bodies[water.caustic_body].waves[water.caustic_cascade];
        return water_ocean_map(bodies[water.caustic_body], water.caustic_cascade, 1u, cascade.yz + crossed / water.caustic_side, 0.0).xy;
    }
    return water_detail_slope(crossed + origin_wrap(frame.origin.xyz, float3(WATER_DETAIL_SIZE * WATER_CAUSTIC_TURNS)).xz, frame.time.x);
}

// Where the light of the sun that crosses at xz, where the surface has a slope, lands `under` metres down
// (as water_caustics.comp lands it).
float2 ripple_landing(float2 xz, float2 slope, float3 sun, float under, float ior) {
    float3 normal = normalize(float3(-slope.x, 1.0, -slope.y));
    float3 down = refract(-sun, normal, 1.0 / ior);
    return xz + down.xz * (under / max(-down.y, 0.2));
}

// Where the sun crosses ripples, the light they bend gathers and spreads with that of the waves of the pattern (§7.2.1): the bundles land as the sum of the two slopes
// sends them, so their focus is 1 / area of the landing of both over a patch of half a cell, and the
// pattern (blurred by the sun and the finer waves) is scaled by that over the focus of its waves alone at
// the same patch. Up to WATER_RIPPLE_FOCUS, which the disc of the sun keeps any focus under. 1 without
// ripples, or with WATER_LIGHT_UNRIPPLED.
static const float WATER_RIPPLE_FOCUS = 6.0;
float ripple_focus(Water_Body b, float2 crossed, float under, float ior) {
    if (!(b.ripples.x > 0.5) || !(b.ripples.y > 0.0) || (water.flags & WATER_LIGHT_UNRIPPLED) != 0u) return 1.0;
    float cell = b.ripples.y;
    float2 at = (crossed - b.ripples.zw) / cell;
    if (any(at < 0.0) || any(at > float(WATER_RIPPLE_CELLS))) return 1.0;
    float3 sun = frame.sun_direction.xyz;
    float step = 0.5 * cell;
    float2 corners[4] = { float2(-0.5, 0), float2(0.5, 0), float2(0, -0.5), float2(0, 0.5) };
    float2 both[4], waves[4];
    for (uint i = 0u; i < 4u; i++) {
        float2 xz = crossed + corners[i] * step;
        float2 c = at + corners[i] * 0.5;
        // A difference over a cell, not ripple_slope: the derivative of the bilinear surface is constant across
        // a cell along its axis, so its landing would focus by cell edges alone.
        float2 rippled = float2(ripple_height(c + float2(0.5, 0)) - ripple_height(c - float2(0.5, 0)),
            ripple_height(c + float2(0, 0.5)) - ripple_height(c - float2(0, 0.5))) / cell;
        float2 own = pattern_slope(xz);
        both[i] = ripple_landing(xz, own + rippled, sun, under, ior);
        waves[i] = ripple_landing(xz, own, sun, under, ior);
    }
    float2 bx = both[1] - both[0], bz = both[3] - both[2], wx = waves[1] - waves[0], wz = waves[3] - waves[2];
    float area_both = abs(bx.x * bz.y - bx.y * bz.x), area_waves = abs(wx.x * wz.y - wx.y * wz.x);
    // Both floored alike: a flat grid (both the same) changes nothing, whatever the waves focus.
    float floor_area = 1e-3 * step * step;
    return clamp(max(area_waves, floor_area) / max(area_both, floor_area), 0.0, WATER_RIPPLE_FOCUS);
}


// Of the normal where the sun crosses, tilted by the slope of the ripples there; as it is without ripples, or
// with WATER_LIGHT_UNRIPPLED.
float3 ripple_normal(Water_Body b, float2 crossed, float3 normal) {
    if (!(b.ripples.x > 0.5) || !(b.ripples.y > 0.0) || (water.flags & WATER_LIGHT_UNRIPPLED) != 0u) return normal;
    float cell = b.ripples.y;
    float2 at = (crossed - b.ripples.zw) / cell;
    float2 slope = ripple_slope(at, cell);
    return normalize(float3(normal.x - slope.x * normal.y, normal.y, normal.z - slope.y * normal.y));
}
#endif
