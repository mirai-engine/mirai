// The light of the sun and the Sky on a place (render/light.odin). What of the
// sun reaches it is what its maps let through: the depth toward it of the
// scene drawn from it every frame (render/maps.odin). A place takes the level
// of the maps whose texel its pixel spans and goes over to the next one as
// that grows, and past the last fades to none: nothing steps with the distance.
// What of the Sky reaches it is what the maps of the sky let through. Nothing
// of the frame before: the same scene and view give the same light every frame.
#ifndef MIRAI_LIGHT_SLANG
#define MIRAI_LIGHT_SLANG
#include "scene.slang"

// render.Gpu_Light_Frame.
struct Light_Frame {
    float4 sun;                    // toward the sun; w the tangent of its angular radius
    float4 sun_right;              // the axes of its maps; w the metres of a texel of the finest level, 0 where it casts no shadow
    float4 sun_above;              // w the texels a side of a level
    float4 sun_toward;             // w the metres of depth either side of the middle of a map
    float4 sun_levels[SUN_LEVELS]; // of each, its middle along those axes
    float4 map_atlas;              // xy the texels of the atlas of the sun and the sky, zw one over them
    float4 sky_right[SKY_TURNS];   // of each direction of the sky, the axes of its map, w where its middle is along each
    float4 sky_above[SKY_TURNS];
    float4 sky_toward[SKY_TURNS];
    float4 sky_reach;              // x the metres from the middle of a map to its sides, y its texels a side, z as w of sun_toward, w 1 where they are drawn
    float4 around_eyes[3];         // of each two opposite faces of what surrounds the eye, where they were drawn from; w 1 where they were
    uint4 around;                  // x a bit for each face drawn this frame
    float4 tint_right;             // the axes of the map of what glass lets through of the sun, w where its middle is along each
    float4 tint_above;
    float4 tint_reach;             // x the metres from its middle to its sides, 0 where none is drawn
    uint4 local;                   // of the local lights (light_lists.slang): x the rows, y and z the tiles of the view across and down, w the texels a side of the atlas of their maps, 0 without one
    float4 local_off;              // x pixels the surfaces of the view may be off those of the maps
    uint4 quality;                 // x QUALITY_* bits, y the steps of a reflected ray over the image, 0 none, z the slices of the ambient occlusion, w the levels of the sun
};
[[vk::binding(SLOT_LIGHT, 0)]] ConstantBuffer<Light_Frame> light : register(MIRAI_REGISTER(b, SLOT_LIGHT), space0);
[[vk::binding(SLOT_SKY_LIGHT, 0)]] StructuredBuffer<float4> sky_light_rows : register(MIRAI_REGISTER(t, SLOT_SKY_LIGHT), space0);
[[vk::binding(SLOT_SUN_MAPS, 0)]] Texture2D<float> map_atlas : register(MIRAI_REGISTER(t, SLOT_SUN_MAPS), space0); // of the sun and the sky: the depth toward each, 1 nearest it

// The rows of sky_light_rows (sky_light.comp): the sun at the eye; the mean of
// the sky above and below a place in open air; the harmonics of what it gives
// a surface by its normal; then of what surrounds the eye, its light and how
// much of the directions it covers, their mean and how they lean, and the mean
// color of what is below it (around.comp).
static const uint SKY_LIGHT_HARMONICS = 2u;
static const uint SKY_LIGHT_AROUND = 11u;
static const uint SKY_LIGHT_GROUND = 15u;
uint light_rows() { return light.local.x; }
float light_atlas() { return float(light.local.w); }
bool light_draws(uint bit) { return (light.quality.x & bit) != 0u; }
float3 sun_at_eye() { return sky_light_rows[0].rgb; }
float3 sky_open_air() { return sky_light_rows[1].rgb; }
// What the Sky gives a surface with that normal, as the white Lambert surface it lights.
float3 sky_gives(float3 n) {
    uint r = SKY_LIGHT_HARMONICS;
    return max(sky_light_rows[r].rgb + sky_light_rows[r + 1u].rgb * n.y + sky_light_rows[r + 2u].rgb * n.z + sky_light_rows[r + 3u].rgb * n.x
        + sky_light_rows[r + 4u].rgb * (n.x * n.y) + sky_light_rows[r + 5u].rgb * (n.y * n.z) + sky_light_rows[r + 6u].rgb * (3.0 * n.z * n.z - 1.0)
        + sky_light_rows[r + 7u].rgb * (n.x * n.z) + sky_light_rows[r + 8u].rgb * (n.x * n.x - n.y * n.y), float3(0.0));
}
// The mean light of the surfaces that surround the eye, about a direction: that of what hides the sky of a place.
float3 around_gives(float3 n) {
    if (!light_draws(QUALITY_BOUNCE)) return float3(0.0);
    float4 lean = float4(1.0, n);
    uint r = SKY_LIGHT_AROUND;
    return max(float3(dot(sky_light_rows[r], lean), dot(sky_light_rows[r + 1u], lean), dot(sky_light_rows[r + 2u], lean)), float3(0.0)) / max(dot(sky_light_rows[r + 3u], lean), 0.05);
}

// The light of the ground about a place of that normal, as much of it as is
// below: its color, under the sun and the sky that reach it. The share of the
// sky that reaches the place (open) stands for how open the ground about it is,
// and what of the sun does (reaches) for half of that of the ground.
float3 ground_gives(float3 n, float open, float reaches) {
    if (!light_draws(QUALITY_BOUNCE)) return float3(0.0);
    float3 sun = frame.sun_direction.w > 0.5 ? sun_at_eye() * (saturate(light.sun.y) * (0.5 + 0.5 * reaches) * frame.sun_shares.x) : float3(0.0);
    return sky_light_rows[SKY_LIGHT_GROUND].rgb * (sun + sky_gives(float3(0.0, 1.0, 0.0))) * (open * (0.5 - 0.5 * n.y));
}

// The metres across a pixel of the view at that depth along it.
float view_width(float depth) { return frame.footprint.x + frame.footprint.y * max(depth, 0.0); }

// ---------------------------------------------------------------- the sun

static const uint SUN_MEDIUM = 3u;                         // the finest level a medium reads
static const float SUN_MARGIN = 0.03;                      // of the side of a level, the room its filter needs inside it
static const float SUN_BAND = 0.5 * (0.5 - SUN_MARGIN);    // of that side, how far in from the margin a place goes over to the next level: from where the level before has gone over to it, so it never rests in one
static const float SUN_HEIGHT = 30.0;                      // metres above a place the search for what blocks the sun reaches
static const uint SUN_SEARCH = 8u;                         // gathers that look for what blocks it
static const uint SUN_FILTER = 12u;                        // gathers of the filter of its penumbra

// The taps of a filter of count about a point, by the golden angle, the same for every pixel and frame.
float2 filter_tap(uint i, uint count) {
    float radius = sqrt((float(i) + 0.5) / float(count));
    float angle = float(i) * 2.39996323;
    return radius * float2(cos(angle), sin(angle));
}

float sun_texel(uint k) { return light.sun_right.w * float(1u << k); }
// The four texels about a place of level k, in texels of its square.
float4 sun_gather(uint k, float2 texel) {
    float2 corner = float2(float(k & 3u), float(k >> 2u)) * light.sun_above.w;
    return map_atlas.Gather(linear_sampler, (corner + texel) * light.map_atlas.zw);
}

// Of the four texels about a place of level k, the share its depth is not behind.
float sun_lit(uint k, float2 texel, float z) {
    float4 lit = float4(sun_gather(k, texel) <= z);
    float2 f = frac(texel - 0.5);
    return lerp(lerp(lit.w, lit.z, f.x), lerp(lit.x, lit.y, f.x), f.y);
}

// What of the sun reaches a place of level k at texel, z its depth there (1
// nearest the sun): how far above it what blocks the sun about it stands sets
// the width of the filter, its penumbra (percentage closer soft shadows).
float sun_soft(uint k, float2 texel, float z) {
    float metres = sun_texel(k), depth = 2.0 * light.sun_toward.w, tangent = light.sun.w;
    float search = clamp(tangent * SUN_HEIGHT / metres, 1.5, 16.0);
    float sum = 0.0, count = 0.0;
    for (uint i = 0u; i < SUN_SEARCH; i++) {
        float4 d = sun_gather(k, texel + filter_tap(i, SUN_SEARCH) * search);
        float4 blocks = float4(d > z);
        sum += dot(d, blocks);
        count += dot(blocks, float4(1.0));
    }
    if (count == 0.0) return 1.0;
    float apart = (sum / count - z) * depth;
    float width = clamp(apart * tangent / metres, 1.0, 24.0);
    float lit = 0.0;
    for (uint i = 0u; i < SUN_FILTER; i++) lit += sun_lit(k, texel + filter_tap(i, SUN_FILTER) * width, z);
    return lit / float(SUN_FILTER);
}

// What of the sun level k lets reach a place, moved off its face (on the side
// of the sun) by a texel and a half, by one more the more it leans from it, and
// toward the sun by one: with its penumbra (soft), or of the four texels about it. held: how much the level
// holds the place, of the share of it it is asked for: all of it inside, going
// to 0 over SUN_BAND before its margin.
float sun_in(uint k, float3 world, float3 face, bool soft, float share, out float held) {
    float metres = sun_texel(k);
    float cosine = dot(face, light.sun.xyz);
    float3 p = world + face * ((1.5 + sqrt(saturate(1.0 - cosine * cosine))) * metres) + light.sun.xyz * metres;
    float side = light.sun_above.w;
    float2 plane = (float2(dot(p, light.sun_right.xyz), dot(p, light.sun_above.xyz)) - light.sun_levels[k].xy) / (metres * side);
    float2 uv = float2(0.5 + plane.x, 0.5 - plane.y);
    held = share * saturate((min(min(uv.x, uv.y), min(1.0 - uv.x, 1.0 - uv.y)) - SUN_MARGIN) / SUN_BAND);
    if (held <= 0.0) return 1.0;
    float z = 0.5 + (dot(p, light.sun_toward.xyz) - light.sun_levels[k].z) / (2.0 * light.sun_toward.w);
    if (soft && light_draws(QUALITY_SOFT)) return sun_soft(k, uv * side, z);
    return sun_lit(k, uv * side, z);
}

// What of the sun the maps let reach a place whose pixel spans `width` metres,
// all of it where no level holds it: from the level whose texel is that wide
// (the finest, where the pixel is narrower), less of it the nearer its width is
// to the next, each level as much as it holds the place and the next ones the
// rest.
float sun_reaches(float3 world, float3 face, float width, bool soft) {
    if (light.sun_right.w <= 0.0) return 1.0;
    float level = max(log2(max(width, 1e-6) / light.sun_right.w), 0.0);
    if (level >= float(light.quality.w)) return 1.0;
    uint k = uint(level);
    float share = 1.0 - (level - float(k));
    float result = 0.0, rest = 1.0;
    for (; k < light.quality.w && rest > 0.0; k++) {
        float held;
        float s = sun_in(k, world, face, soft, share, held);
        result += rest * held * s;
        rest *= 1.0 - held;
        share = 1.0;
    }
    return result + rest;
}

// What of the sun reaches a place of a medium, metres wide there.
float sun_reaches_medium(float3 world, float width) { return sun_reaches(world, float3(0.0), max(width, sun_texel(SUN_MEDIUM)), false); }

[[vk::binding(SLOT_SUN_TINT, 0)]] Texture2D<float4> sun_tint : register(MIRAI_REGISTER(t, SLOT_SUN_TINT), space0); // what the glass nearest the sun lets through of it, and how far along the sun that is
// What the glass between the sun and a place lets through of it.
float3 sun_tinted(float3 world) {
    if (!(light.tint_reach.x > 0.0)) return float3(1.0);
    float2 at = float2(dot(world, light.tint_right.xyz) - light.tint_right.w, dot(world, light.tint_above.xyz) - light.tint_above.w) / light.tint_reach.x;
    if (any(abs(at) >= 0.98)) return float3(1.0);
    float along = dot(world, light.sun.xyz);
    float2 corner = float2(at.x * 0.5 + 0.5, 0.5 - at.y * 0.5) * light.tint_reach.y - 0.5;
    float2 f = frac(corner);
    float3 sum = float3(0.0);
    for (uint i = 0u; i < 4u; i++) {
        float2 off = float2(float(i & 1u), float(i >> 1u));
        float4 t = sun_tint.Load(int3(int2(floor(corner) + off), 0));
        float weight = (off.x > 0.5 ? f.x : 1.0 - f.x) * (off.y > 0.5 ? f.y : 1.0 - f.y);
        sum += weight * (t.a > along + 0.02 ? t.rgb : float3(1.0));
    }
    return sum;
}

// The metres across a texel of the maps at a place: as much as they go over from each level to the next (sun_reaches).
float sun_texel_at(float3 world, float width) {
    float2 plane = float2(dot(world, light.sun_right.xyz), dot(world, light.sun_above.xyz)) - light.sun_levels[0].xy;
    float away = 0.5 * max(abs(plane.x), abs(plane.y)) / (light.sun_right.w * light.sun_above.w * SUN_BAND);
    return max(light.sun_right.w * max(away, 1.0), width);
}

// ---------------------------------------------------------------- the sky

static const float SKY_STOPS = 0.3;  // of the sky of a direction, the share a metre behind what blocks it stops
static const float SKY_NEARER = 0.5; // metres behind it where that begins: the maps draw coarse levels

// How much the maps of the sky hold a place at that distance from the eye.
float sky_near(float distance) { return light.sky_reach.w > 0.0 ? saturate((0.85 - distance / light.sky_reach.x) / 0.6) : 0.0; }

// What of the sky reaches a surface of that normal at a place, at that
// distance from the eye: what blocks a direction stops more of it the further
// behind it the place is, which darkens a crown toward its inside and a room
// toward its walls without an edge. All of it where the maps end.
float sky_open(float3 world, float3 n, float distance) {
    float near = sky_near(distance);
    if (near <= 0.0) return 1.0;
    float3 at = world + n * 0.4;
    float side = light.sky_reach.y, depth = 2.0 * light.sky_reach.z;
    float open = 0.0, all_of = 0.0;
    for (uint k = 0u; k < SKY_TURNS; k++) {
        float weight = max(dot(n, light.sky_toward[k].xyz), 0.0) + 0.05;
        all_of += weight;
        float2 plane = float2(dot(at, light.sky_right[k].xyz) - light.sky_right[k].w, dot(at, light.sky_above[k].xyz) - light.sky_above[k].w) / light.sky_reach.x;
        float z = 0.5 + (dot(at, light.sky_toward[k].xyz) - light.sky_toward[k].w) / depth;
        float2 texel = clamp((plane * float2(0.5, -0.5) + 0.5) * side, 3.0, side - 3.0) + float2(float(k) * side, 2.0 * light.sun_above.w);
        float through = 0.0;
        for (uint i = 0u; i < 4u; i++) {
            float2 t = texel + float2((i & 1u) != 0u ? 1.0 : -1.0, i > 1u ? 1.0 : -1.0) - 0.5;
            float2 f = frac(t);
            float4 d = map_atlas.Gather(linear_sampler, (floor(t) + 1.0) * light.map_atlas.zw);
            float4 e = exp(-SKY_STOPS * max((d - z) * depth - SKY_NEARER, float4(0.0)));
            through += lerp(lerp(e.w, e.z, f.x), lerp(e.x, e.y, f.x), f.y);
        }
        open += weight * through * 0.25;
    }
    return lerp(1.0, open / all_of, near);
}
#endif
