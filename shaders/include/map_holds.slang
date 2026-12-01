// What of the maps of a view may hold a box of the world (cull_map_items.comp,
// cull_map_copies.comp), a bit each: MAP_HELD_SUN << level, MAP_HELD_SKY,
// MAP_HELD_LIGHTS, MAP_HELD_AROUND << face.
#ifndef MIRAI_MAP_HOLDS_SLANG
#define MIRAI_MAP_HOLDS_SLANG
#include "cull.slang"
#define LIGHT_LISTS_SLOT SLOT_LIGHT_LISTS
#include "light_lists.slang"

#define MAP_HELD_SUN 1u
#define MAP_HELD_SKY (1u << SUN_LEVELS)
#define MAP_HELD_LIGHTS (2u << SUN_LEVELS)
#define MAP_HELD_AROUND (4u << SUN_LEVELS)
static const float2 SUN_KEEP = float2(1.0, 4.0); // texels across the smallest caster of a level, and of one from SUN_WHOLE on

// The levels of the sun that hold a box whose shadow reaches what the view shows.
uint sun_holds(float3 low, float3 high, float across) {
    float3 center = (low + high) * 0.5, half_size = (high - low) * 0.5;
    bool seen = true;
    for (uint i = 0u; i < 6u && seen; i++) {
        float4 plane = params.swept[i];
        seen = dot(plane.xyz, center) + plane.w + dot(abs(plane.xyz), half_size) >= 0.0;
    }
    float2 at = float2(dot(center, params.sun_right.xyz), dot(center, params.sun_above.xyz));
    float2 spread = float2(dot(half_size, abs(params.sun_right.xyz)), dot(half_size, abs(params.sun_above.xyz)));
    uint held = 0u;
    float2 eye = float2(dot(params.around_eye.xyz, params.sun_right.xyz), dot(params.around_eye.xyz, params.sun_above.xyz));
    if (!seen && any(abs(at - eye) > spread + params.around_eye.w)) return 0u;
    for (uint k = seen ? 0u : SUN_WHOLE; k < params.sun; k++) {
        float texel = params.sun_right.w * float(1u << k);
        if (across < texel * (k < SUN_WHOLE ? SUN_KEEP.x : SUN_KEEP.y)) break;
        if (all(abs(at - params.sun_levels[k].xy) <= spread + 0.5 * texel * params.sun_above.w)) held |= MAP_HELD_SUN << k;
    }
    return held;
}

// The faces of the cube about the eye a box reaches into, of those drawn this frame.
uint around_holds(float3 low, float3 high, float across) {
    float3 d = (low + high) * 0.5 - params.around_eye.xyz;
    float r = length(high - low) * 0.5;
    float away = max(length(d) - r, 0.0);
    if (away > params.around_eye.w || across < params.around_detail.z * params.around_detail.x * away) return 0u;
    uint held = 0u;
    for (uint face = 0u; face < 6u; face++) {
        if ((params.around >> face & 1u) == 0u) continue;
        uint axis = face >> 1u;
        float along = (face & 1u) != 0u ? -d[axis] : d[axis];
        float a = abs(d[(axis + 1u) % 3u]), b = abs(d[(axis + 2u) % 3u]);
        // The faces drawn are opposite ones: the first target takes the one its axis points to, the other the other.
        if (along + r > 0.0 && along - a > -1.42 * r && along - b > -1.42 * r) held |= MAP_HELD_AROUND << (face & 1u);
    }
    return held;
}

// across: of the largest of what the box holds. shadow: it casts shadows. word and flags: Instance.meta x and w.
uint map_holds(float3 low, float3 high, float across, bool shadow, uint word, uint flags) {
    uint held = 0u;
    if (shadow) {
        held = sun_holds(low, high, across);
        float3 near = clamp(params.sky.xyz, low, high);
        if (params.sky.w > 0.0 && across >= params.sky_detail.z && all(abs(near - params.sky.xyz) <= params.sky.w)) held |= MAP_HELD_SKY;
        for (uint g = 0u; g < params.groups; g++) {
            float4 sphere = light_group_sphere(g);
            float3 to = clamp(sphere.xyz, low, high) - sphere.xyz;
            if (dot(to, to) < sphere.w * sphere.w) {
                held |= MAP_HELD_LIGHTS;
                break;
            }
        }
    }
    if (params.around != 0u && view_draws(word, flags) && !view_owns(flags)) held |= around_holds(low, high, across);
    return held;
}
#endif
