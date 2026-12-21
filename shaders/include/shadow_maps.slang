// The view holds the sun levels in its frame constants and their depths in the atlas.
#ifndef MIRAI_SHADOW_MAPS_SLANG
#define MIRAI_SHADOW_MAPS_SLANG
#include "scene.slang"

struct Shadow_Map {
    float3 origin;
    float near;
    float3 right;
    float far;
    float3 up;
    float3 forward;
    float4 span;   // low and high corners on the map axes, metres
    uint4 rect;    // first column and row in the atlas, side in texels (0 if absent), the width and height of the atlas in texels, 16 bits each
};

// A map from its SHADOW_MAP_ROWS rows.
Shadow_Map shadow_map_from(uint4 a, uint4 b, uint4 c, uint4 d, uint4 e, uint4 f) {
    Shadow_Map m;
    m.origin = asfloat(a.xyz);
    m.near = asfloat(a.w);
    m.right = asfloat(b.xyz);
    m.far = asfloat(b.w);
    m.up = asfloat(c.xyz);
    m.forward = asfloat(d.xyz);
    m.span = asfloat(e);
    m.rect = f;
    return m;
}

// A point of the world on the axes of a map: x right, y up, z along it.
float3 shadow_map_local(Shadow_Map m, float3 world) {
    float3 v = world - m.origin;
    return float3(dot(v, m.right), dot(v, m.up), dot(v, m.forward));
}

// Where a point on the axes of a map falls on its span, from -1 to 1.
float2 shadow_map_unit(Shadow_Map m, float3 local) {
    float2 at = local.xy;
    return (2.0 * at - (m.span.xy + m.span.zw)) / (m.span.zw - m.span.xy);
}

// The clip coordinates of a point on the axes of a map: reversed depth, 1 at
// near and 0 at far. One nearer the sun than a level of it holds lies at its
// nearest depth, flat, where it hides the points of the level as well.
float4 shadow_map_clip(Shadow_Map m, float3 local) {
    return float4(shadow_map_unit(m, local), min((m.far - local.z) / (m.far - m.near), 1.0), 1.0);
}

float shadow_map_distance(Shadow_Map m, float depth) { return m.far - depth * (m.far - m.near); }
float shadow_map_texel(Shadow_Map m) { return (m.span.z - m.span.x) / float(m.rect.z); }

// The filter spans the angle of the sun at SHADOW_SUN_SOFT metres.
#define SHADOW_TAPS 12u
#define SHADOW_SUN_SOFT 4.0
#define SHADOW_SOFT_MIN 1.5
#define SHADOW_SOFT_MAX 16.0
// A point stretched wider than that disc (ground seen at a grazing angle):
// its taps cover its ellipse, as far along its long axis as it reaches,
// texels, over the point and the jitter of the view around it
// (SHADOW_WIDE_COVER points).
#define SHADOW_WIDE_MAX 32.0
#define SHADOW_WIDE_COVER 1.5
// The part of the depths of a level of the sun its bias is at least: a few of
// the steps a depth of 32 bits has across them.
#define SHADOW_DEPTH_STEPS 4.8e-7
// How far off its surface a point is read, texels, so that it does not hide itself.
#define SHADOW_NORMAL_OFFSET 1.5
// The least cosine between a surface and the view the stretch of a point takes.
#define SHADOW_FACING_MIN 0.002
// The least cosine between a surface and the light the slope of its plane takes.
#define SHADOW_SLOPE_FACING 0.05
// The part of the half width of a level of the sun, from its border, its
// points leave to the taps around them and to the texel it is placed on; and
// the part of what it holds over which a point blends its level with the
// next, so that no line shows where they meet.
#define SHADOW_LEVEL_EDGE 0.03
#define SHADOW_LEVEL_BAND 0.2

// A receiver on a sun level, its surface slope and the footprint of its filter.
// grow scales texel-sized offsets as the view moves between levels (Sun_Pick.grow).
struct Shadow_Taps {
    float2 texel;
    float2 radii;  // of the ellipse its taps cover, texels, its first along axis (shadow_map_taps)
    float2 axis;
    float d, step, bias, skip, c, grow;
    float soft;    // the radius of the disc of its filter, metres
    float2 slope;
};
bool shadow_map_point(Shadow_Map m, float3 toward, float3 position, float3 n, float grow, out Shadow_Taps t) {
    t = (Shadow_Taps)0;
    t.grow = grow;
    t.c = dot(n, toward);
    if (!(t.c > 0.0) && any(n != 0.0)) return false;
    t.step = shadow_map_texel(m);
    // Off the surface along its normal, by its texel, so that it does not
    // hide itself however wide its filter.
    float3 local = shadow_map_local(m, position + n * (SHADOW_NORMAL_OFFSET * grow * t.step));
    t.d = local.z;
    float2 unit = shadow_map_unit(m, local);
    if (any(abs(unit) >= 1.0)) return false;
    t.texel = float2(unit.x * 0.5 + 0.5, 0.5 - unit.y * 0.5) * float(m.rect.z);
    // The plane of the surface on the axes of the map, along the ray of the
    // light through the point: how far its depth goes with a texel, in texels.
    float3 normal = float3(dot(n, m.right), dot(n, m.up), dot(n, m.forward));
    t.slope = float2(normal.x, -normal.y) / max(-normal.z, SHADOW_SLOPE_FACING);
    // Two texels, or the smallest bias the depth buffer can resolve.
    t.bias = max(2.0 * grow * t.step, (m.far - m.near) * SHADOW_DEPTH_STEPS);
    // What lies nearer the light than this is its body, not what it shines past.
    t.skip = m.near;
    return true;
}
// radius: the angle of the sun. across: width of the point across the view, metres.
bool shadow_map_taps(Shadow_Map m, float3 toward, float3 position, float3 n, float radius, float across, float grow, out Shadow_Taps t) {
    if (!shadow_map_point(m, toward, position, n, grow, t)) return false;
    float disc = clamp(radius * SHADOW_SUN_SOFT / t.step, SHADOW_SOFT_MIN * grow, SHADOW_SOFT_MAX * grow);
    t.soft = disc * t.step;
    // The ellipse of the point in texels: its long axis along the way the view goes over the surface.
    float3 eye = normalize(frame.camera_position.xyz - position);
    float facing = abs(dot(n, eye));
    float3 along = eye - n * dot(eye, n);
    t.axis = float2(dot(along, m.right), -dot(along, m.up));
    t.axis = dot(t.axis, t.axis) > 1e-8 ? normalize(t.axis) : float2(1.0, 0.0);
    float covered = min(SHADOW_WIDE_COVER * 0.5 * across / max(facing, SHADOW_FACING_MIN) / t.step, SHADOW_WIDE_MAX);
    t.radii = float2(max(disc, covered), max(disc, min(0.5 * across / t.step, SHADOW_SOFT_MAX * grow)));
    return true;
}

// The depth along the map of the surface of a point at an offset from its
// texel, texels, by its plane.
float shadow_surface(Shadow_Taps t, float2 off) { return t.d + dot(off, t.slope) * t.step; }

// Whether a blocker `b` along a map hides the surface of a point read at an
// offset from its texel: the depth the map holds of the surface at the middle
// of a texel is the plane there, nearer than where the offset falls by as
// much as the plane rises to it, which the bias takes twice.
bool shadow_blocks(Shadow_Taps t, float b, float2 off) {
    float2 middle = floor(t.texel + off) + 0.5 - t.texel;
    float rise = 2.0 * max(dot(off - middle, t.slope), 0.0) * t.step;
    return b > t.skip && b < shadow_surface(t, off) - rise - t.bias;
}

// Level k of the sun (Frame.sun_maps.x of them, the finest first).
Shadow_Map sun_level(uint k) {
    uint row = k * SHADOW_MAP_ROWS;
    return shadow_map_from(frame.sun_map_rows[row], frame.sun_map_rows[row + 1u], frame.sun_map_rows[row + 2u],
                           frame.sun_map_rows[row + 3u], frame.sun_map_rows[row + 4u], frame.sun_map_rows[row + 5u]);
}
uint sun_levels() { return min(frame.sun_maps.x, uint(SHADOW_SUN_MAPS)); }

// How far from the eye a point lies across the light of the sun, metres: the
// half width of the least square around the eye, on the axes of the levels,
// that holds it.
float sun_across(float3 position) {
    Shadow_Map first = sun_level(0u);
    float3 v = position - frame.camera_position.xyz;
    return max(abs(dot(v, first.right)), abs(dot(v, first.up)));
}

// The level of the sun a point takes: the finest whose square around the eye
// holds it, by how far from the eye it lies across the light alone
// (sun_across), so that neither a view that turns nor the texel a level is
// placed on changes it, and what lies wholly within the square of a level
// shades no point of a coarser one (sun_level_inner).
// Over the outer SHADOW_LEVEL_BAND of what the level holds the point blends
// into the next, by blend, and past the last into the light of the sun with
// nothing in its way; grow: how the texel-based constants of its level grow
// over it, from 1 where the level before ends to 2 where it ends itself, so
// that they meet those of the next there. False past the last level, or in a
// view that drew none.
struct Sun_Pick {
    uint level;
    float blend, grow;
};
bool sun_pick(float3 position, out Sun_Pick pick) {
    pick = (Sun_Pick)0;
    pick.grow = 1.0;
    uint count = sun_levels();
    if (count == 0u) return false;
    Shadow_Map first = sun_level(0u);
    float d = sun_across(position);
    float held = 0.5 * (first.span.z - first.span.x) * (1.0 - SHADOW_LEVEL_EDGE);
    uint k = uint(clamp(ceil(log2(max(d / held, 1e-9))), 0.0, float(count - 1u)));
    float within = d / (held * float(1u << k));
    if (within >= 1.0) return false;
    pick.level = k;
    pick.grow = max(2.0 * within, 1.0);
    pick.blend = saturate((within - (1.0 - SHADOW_LEVEL_BAND)) / SHADOW_LEVEL_BAND);
    return true;
}

// Whether the sun shadow maps cover a point: the sun levels cull casters
// against the primary camera's frustum (shadow_unseen_by_view), so a nested
// view (portal or mirror) cannot rely on them and traces the sun in
// direct_samples.comp instead, leaving primary pixels on the maps at zero cost.
bool sun_map_covers(bool nested) {
    return !nested && sun_levels() != 0u;
}

// At most two normal offsets, the widest tap and half a texel on both axes.
float shadow_filter_reach(Shadow_Map m) {
    return (2.0 * SHADOW_NORMAL_OFFSET + SHADOW_WIDE_MAX + 1.0) * shadow_map_texel(m);
}

// The half width of the square around the eye, across the light, within
// which no point takes level m of the sun or reads a texel of it: the points
// there take the finer levels, up to where they blend into this one
// (sun_pick), less how far the taps of a point of this one reach
// (SHADOW_WIDE_MAX). 0 for the finest level.
float sun_level_inner(Shadow_Map m) {
    Shadow_Map first = sun_level(0u);
    float radius = 0.5 * (m.span.z - m.span.x), finest = 0.5 * (first.span.z - first.span.x);
    if (radius < 1.5 * finest) return 0.0;
    return 0.5 * radius * (1.0 - SHADOW_LEVEL_EDGE) * (1.0 - SHADOW_LEVEL_BAND) - shadow_filter_reach(m);
}

// The squares of a level (SHADOW_RECEIVER_TILES across, the first at the
// low corner of its span) a box on its axes covers, from its low to its high
// corner, first to last; false when it lies off the level.
bool shadow_receiver_tiles(Shadow_Map m, float2 low, float2 high, out int2 first, out int2 last) {
    float2 scale = float(SHADOW_RECEIVER_TILES) / (m.span.zw - m.span.xy);
    float2 a = (low - m.span.xy) * scale, b = (high - m.span.xy) * scale;
    first = int2(0, 0);
    last = int2(-1, -1);
    if (any(b < 0.0) || any(a >= float(SHADOW_RECEIVER_TILES))) return false;
    first = int2(clamp(floor(a), 0.0, float(SHADOW_RECEIVER_TILES - 1u)));
    last = int2(clamp(floor(b), 0.0, float(SHADOW_RECEIVER_TILES - 1u)));
    return true;
}
// The word of row y of the squares of a level, and the bits there of its squares first.x to last.x.
uint shadow_receiver_word(uint level, int y) { return level * SHADOW_RECEIVER_LEVEL + uint(y) / 2u; }
uint shadow_receiver_row(int2 first, int2 last, int y) {
    return ((2u << uint(last.x)) - (1u << uint(first.x))) << (uint(y & 1) * SHADOW_RECEIVER_TILES);
}

#ifdef SUN_SHADOW_SLOT
// Sun levels of the view (render.Render_Resource.Shadow_Atlas).
[[vk::binding(SUN_SHADOW_SLOT, 0)]] Texture2D<float4> view_shadow_atlas : register(MIRAI_REGISTER(t, SUN_SHADOW_SLOT), space0);

// How far along map m the blocker a texel of it holds lies; false past its
// square, where the texel tells nothing.
bool shadow_blocker(Shadow_Map m, int2 texel, out float b) {
    b = 0.0;
    if (any(texel < 0) || any(texel >= int(m.rect.z))) {
        return false;
    }
    b = shadow_map_distance(m, view_shadow_atlas.Load(int3(int2(m.rect.xy) + texel, 0)).r);
    return true;
}

// Tap i of count over an ellipse of radii texels around a point, its first
// radius along axis: a spiral of even density, turned by spin.
float2 shadow_tap(uint i, uint count, float spin, float2 radii, float2 axis) {
    float a = float(i) * 2.39996323 + spin;
    float2 disc = float2(cos(a), sin(a)) * sqrt((float(i) + 0.5) / float(count)) * radii;
    return axis * disc.x + float2(-axis.y, axis.x) * disc.y;
}

// How the taps of a point are turned: a fixed pattern of the screen whose
// neighbours differ most, so that the spread over a penumbra evens them out.
float shadow_spin(int2 p) {
    return 2.0 * PI * frac(52.9829189 * frac(0.06711056 * float(p.x) + 0.00583715 * float(p.y)));
}

// What map m of a light says of a point: the share of the taps of its disc
// (shadow_map_taps) that see past what the map holds, the same for the sun
// and for a local light. A point stretched on its surface (ground seen at a
// grazing angle far away) takes them over its ellipse, which the jitter of
// the view does not move as it moves a hard border. spread: where the taps
// disagree, at the border of a shadow, the width in metres direct_spread.comp
// evens them out over, that of the disc across.
float shadow_map_seen(Shadow_Map m, Shadow_Taps t, float spin, out float spread) {
    spread = 0.0;
    uint taps = 0u, lit = 0u;
    for (uint i = 0u; i < SHADOW_TAPS; i++) {
        float2 off = shadow_tap(i, SHADOW_TAPS, spin, t.radii, t.axis);
        // A tap past the square tells nothing.
        float b;
        if (!shadow_blocker(m, int2(floor(t.texel + off)), b)) continue;
        taps++;
        if (!shadow_blocks(t, b, off)) lit++;
    }
    if (taps == 0u || lit == taps) return 1.0;
    spread = 2.0 * t.soft;
    return float(lit) / float(taps);
}
// A 2x2 comparison, widening to a bilinearly placed 3x3 box where
// transparent surfaces magnify shadow texels. A gather returns the lower
// row left to right, then the upper row right to left.
float shadow_hard_seen(Shadow_Map m, Shadow_Taps t, float wide = 0.0) {
    uint width, height;
    view_shadow_atlas.GetDimensions(width, height);
    float2 scale = 1.0 / float2(width, height);
    float2 first = floor(t.texel - 0.5);
    float seen = 0.0, total = 0.0;
    for (uint i = 0u; i < (wide > 0.0 ? 4u : 1u); i++) {
        float2 low = first;
        if (wide > 0.0) low += 2.0 * float2(i & 1u, i >> 1u) - 1.0;
        float2 uv = (float2(m.rect.xy) + low + 1.0) * scale;
        float4 depths = view_shadow_atlas.GatherRed(point_sampler, uv);
        [unroll]
        for (uint j = 0u; j < 4u; j++) {
            float2 at = low + float2(j == 1u || j == 2u ? 1.0 : 0.0, j < 2u ? 1.0 : 0.0);
            if (any(at < 0.0) || any(at >= float(m.rect.z))) continue;
            float2 off = at + 0.5 - t.texel;
            float2 w = lerp(saturate(1.0 - abs(off)), saturate(2.0 - abs(off)) / 3.0, wide);
            float weight = w.x * w.y;
            float b = shadow_map_distance(m, depths[j]);
            seen += shadow_blocks(t, b, off) ? 0.0 : weight;
            total += weight;
        }
    }
    return total > 0.0 ? seen / total : 1.0;
}

// Whether the center of the light sees a point past what the texel it falls
// in holds (shadow_map_point).
float shadow_texel_seen(Shadow_Map m, Shadow_Taps t) {
    float b;
    return shadow_blocker(m, int2(floor(t.texel)), b) && shadow_blocks(t, b, float2(0.0)) ? 0.0 : 1.0;
}

// How much of the sun reaches a point past what level k holds, the
// texel-based constants grown by grow.
float sun_level_seen(uint k, float grow, float3 position, float3 n, bool blended) {
    Shadow_Map m = sun_level(k);
    Shadow_Taps t;
    if (!shadow_map_point(m, frame.sun_direction.xyz, position, n, grow, t)) return 1.0;
#ifdef MIRAI_FORWARD_BLEND
    // A close transparent receiver magnifies the stair steps of a narrow
    // opening. It has no lighting resolve to filter the shadow afterwards.
    float z = dot(position - frame.camera_position.xyz, frame.camera_forward.xyz);
    float across = frame.footprint.x + frame.footprint.y * z;
    return shadow_hard_seen(m, t, saturate(1.5 - across / t.step));
#else
    return blended ? shadow_hard_seen(m, t) : shadow_texel_seen(m, t);
#endif
}

// How much of the sun reaches a point past what the maps of the view hold;
// -1 in a view that drew no level of the sun: a ray tells. Past the last
// level the sun reaches it whole, which its outer band blends into. n: the
// normal of its surface, zero for a point of a medium. blended: between the
// texels around the point; else by the texel it falls in alone.
float sun_shadow_seen(float3 position, float3 n, bool blended = true) {
    if (sun_levels() == 0u) return -1.0;
    Sun_Pick pick;
    if (!sun_pick(position, pick)) return 1.0;
    float seen = sun_level_seen(pick.level, pick.grow, position, n, blended);
    if (pick.blend > 0.0) seen = lerp(seen, pick.level + 1u < sun_levels() ? sun_level_seen(pick.level + 1u, 1.0, position, n, blended) : 1.0, pick.blend);
    return seen;
}

#endif

#endif
