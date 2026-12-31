// What of the light of the sun and of other light reaches a point through the
// bodies of media of the frame (render.frame_media, frame.media): water under
// its surface, and the dry rooms that take it out of where they are. One
// function for every surface, medium and particle the sun lights
// (sun_through), one for the rays of lamps and probes (medium_through).
// After scene.slang's frame and texture table.
#ifndef MIRAI_SUN_THROUGH_SLANG
#define MIRAI_SUN_THROUGH_SLANG
#include "volume.slang"
#include "solid_cuts.slang"

// m: under the surface of the water, the depth over which the sun goes
// from all of it to what the way down lets through.
static const float MEDIA_SURFACE_FADE = 0.25;

// Metres from the eye the bodies take and scatter nothing of what the view
// sees (render.frame_eye_medium): the ways of the view alone start past it,
// not those of the light.
float media_clear() { return frame.media.pattern_more.w; }

static const int MEDIA_AIR = -1; // media_next: in no body
static const int MEDIA_DRY = -2; // in a dry room

// The body a ray is in from `at` on, the highest-priority one there, and in
// end, which comes as the farthest it looks, where it leaves it or another
// takes over, in units of its direction; left: it ends by the ray leaving it.
// alone: whatever else is on the way. band: the body whose top is band_top in
// place of its still surface; -1 none. A plane is all that is under its top;
// a dry room, what is over the water that came back into it.
int media_next(float3 origin, float3 direction, float at, inout float end, out bool left, bool alone = false, int band = -1, float band_top = 0.0) {
    left = false;
    [loop]
    for (uint i = 0u; i < frame.media.band_texture.w; i++) {
        float4 room = frame.media.places[i].room;
        int body = int(room.z) - 1;
        if (body >= 0 && body == band) room.y = band_top;
        float2 span;
        if (room.x == MEDIA_PLANE) {
            span = float2(0.0, SHAPE_FAR);
            float t = (room.y - origin.y) / direction.y;
            if (abs(direction.y) < 1e-12) span.y = room.y > origin.y ? SHAPE_FAR : 0.0;
            else if (direction.y > 0.0) span.y = t;
            else span.x = t;
        } else {
            span = boxed_interval(room.x, frame.media.places[i].to_box, origin, direction);
            if (body < 0) span = interval_above(span, room.y, origin.y, direction.y);
        }
        if (alone ? !(span.x <= at && span.y > at) : span.y <= max(span.x, at) || span.x >= end) continue;
        if (span.x > at) {
            end = span.x;
            continue;
        }
        end = min(end, span.y);
        left = end == span.y;
        return body < 0 ? MEDIA_DRY : body;
    }
    return MEDIA_AIR;
}

// The water of a body at a point, with its maps (render.Media_Map) and the
// zones over it (render.Media_Zone).
struct Media_Water {
    float3 loss;    // 1/m it takes of each colour
    float share;    // of loss, what diffuse light coming down takes
    float3 scatter; // 1/m of each colour it scatters
    float pattern;  // how much of the sun pattern it keeps
    float2 light;   // what the light of the sun (x) and the light around of the sky (y) are times in it
};

// The zones a pass takes, a bit each. One that declares MIRAI_MEDIA_EVEN (no water of its view changes from
// place to place, media_even) shades what the camera sees: the zones that can meet it (render.media_zones_seen).
// The others, whose light lasts over frames, take all of the frame.
#ifdef MIRAI_MEDIA_EVEN
uint media_zones() { return MIRAI_MEDIA_EVEN ? 0u : frame.media.band_texture.y >> 16u; }
#else
#define MIRAI_MEDIA_EVEN false
uint media_zones() { return frame.media.band_texture.y & 0xffffu; }
#endif
bool media_varies() { return !MIRAI_MEDIA_EVEN && (media_zones() != 0u || frame.media.band_texture.z != 0u); }
bool media_mapped(int body) { return !MIRAI_MEDIA_EVEN && body >= 0 && any(frame.media.bodies[body].maps.xy != MEDIA_MAP_NONE); }

float4 media_map(int body, uint which, float3 position) {
    float4 place = frame.media.bodies[body].map_place;
    float4 texel = material_textures[mirai_nonuniform(frame.media.bodies[body].maps[which])].SampleLevel(linear_sampler, saturate((position.xz - place.xy) * place.zw), 0.0);
    return clamp(texel, 0.0, 1e3);
}

// The body whose water a point near its surface is of, a wave over it or a
// trough under it, whatever dry rooms are there; MEDIA_AIR: none. For what
// knows a water by where it is: the glass of its surface and its fog.
int media_body_at(float3 position) {
    [loop]
    for (uint i = 0u; i < frame.media.band_texture.w; i++) {
        float4 room = frame.media.places[i].room;
        int body = int(room.z) - 1;
        if (body < 0 || position.y > room.y + frame.media.bodies[body].surface.y) continue;
        float3 under = float3(position.x, min(position.y, room.y - 1e-3), position.z);
        if (room.x == MEDIA_PLANE || boxed_holds(room.x, frame.media.places[i].to_box, under)) return body;
    }
    return MEDIA_AIR;
}

// By the maps of the body alone.
Media_Water media_mapped_at(Media_Water w, int body, float3 position) {
    if (!media_mapped(body)) return w;
    if (frame.media.bodies[body].maps.x != MEDIA_MAP_NONE) {
        float4 texel = media_map(body, 0u, position);
        w.loss = texel.rgb;
        w.scatter = texel.rgb * frame.media.bodies[body].albedo.rgb;
        w.pattern *= texel.a;
    }
    if (frame.media.bodies[body].maps.y != MEDIA_MAP_NONE) {
        float4 texel = media_map(body, 1u, position);
        w.scatter = min(texel.rgb, w.loss);
        w.light.x *= texel.a;
    }
    return w;
}

// Metres of a stretch of a ray (direction of length 1) in a zone, each by its weight there: exact where the
// weight is one ramp or the ray crosses the border square on, and without a jump as the ray comes to touch the zone.
float media_zone_metres(Gpu_Volume v, float3 origin, float3 direction, float from, float to) {
    float3 o = volume_local(v, origin), d = transform_vector(v.to_local, direction);
    float2 span = clamp(shape_interval(v.kind.x, o, d, v.shape.xyz), from, to);
    float part = 0.5 * (span.y - span.x);
    if (!(part > 0.0)) return 0.0;
    float middle = volume_fade(v, shape_depth(v.kind.x, o + d * (span.x + part), v.shape.xyz));
    float2 ramp = middle - float2(volume_fade(v, shape_depth(v.kind.x, o + d * span.x, v.shape.xyz)),
                                  volume_fade(v, shape_depth(v.kind.x, o + d * span.y, v.shape.xyz)));
    return 2.0 * part * middle - 0.5 * dot(ramp, min(abs(ramp) * v.shape.w, part));
}

// The water of w with the zones over it, by the weight of each: that at origin or, of a stretch from `from`
// to `to`, its mean. A zone replaces what is below, or adds what it takes and scatters to it and dims the
// light over it. For sunlight, weight the pattern and light at the receiver
// while integrating the loss and scatter over the whole wet stretch.
Media_Water media_zoned(Media_Water w, float3 origin, float3 direction = float3(0.0),
                        float from = 0.0, float to = 0.0, bool point_light = false) {
    [loop]
    for (uint left = media_zones(); left != 0u; left &= left - 1u) {
        Media_Zone z = frame.media.zones[firstbitlow(left)];
        float weight = to > from ? media_zone_metres(z.volume, origin, direction, from, to) / (to - from) : volume_weight(z.volume, origin);
        float influence = point_light ? volume_weight(z.volume, origin) : weight;
        if (!(weight > 0.0 || influence > 0.0)) continue;
        if (z.volume.kind.y != 0u) {
            w.loss += z.loss.rgb * weight;
            w.scatter += z.scatter.rgb * weight;
            w.pattern += z.scatter.w * influence;
            w.light *= lerp(float2(1.0), z.light.xy, influence);
        } else {
            w.loss = lerp(w.loss, z.loss.rgb, weight);
            w.share = lerp(w.share, z.loss.w, weight);
            w.scatter = lerp(w.scatter, z.scatter.rgb, weight);
            w.pattern = lerp(w.pattern, z.scatter.w, influence);
            w.light = lerp(w.light, z.light.xy, influence);
        }
    }
    return w;
}
Media_Water media_water_at(Media_Water w, int body, float3 position) { return media_zoned(media_mapped_at(w, body, position), position); }

// For short lamp and probe paths sample the middle first. The distance to
// the boundary changes by at most the distance travelled. Only a path that
// can touch a blend needs the other four midpoints, two on each side.
float media_path_weight(Gpu_Volume v, float3 middle, float3 direction, float radius) {
    float3 p = volume_local(v, middle);
    float3 step = transform_vector(v.to_local, direction) * (0.4 * radius);
    float sum = 0.0;
    [loop]
    for (int i = 0; i < 5; i++) {
        // Centre, then pairs at +/- one and two steps.
        int offset = (i & 1) == 0 ? i / 2 : -(i + 1) / 2;
        float depth = shape_depth(v.kind.x, p + step * float(offset), v.shape.xyz);
        float w = volume_fade(v, depth);
        if (i == 0 && (radius == 0.0 || v.shape.w == 0.0 || depth <= -radius || depth >= v.shape.w + radius))
            return w;
        sum += w;
    }
    return sum * 0.2;
}

// Loss of a beam, or for ambient the diffuse loss and sky factor at the point.
// A lamp can stand past what the view sees: its beam takes every zone.
float4 media_loss_at(int body, float3 position, bool ambient, float3 direction = float3(0.0), float radius = 0.0) {
    float4 loss = frame.media.bodies[body].loss;
    if (frame.media.bodies[body].maps.x != MEDIA_MAP_NONE) loss.rgb = media_map(body, 0u, position).rgb;
    float around = 1.0;
    [loop]
    for (uint left = ambient ? media_zones() : frame.media.band_texture.y & 0xffffu; left != 0u; left &= left - 1u) {
        uint i = firstbitlow(left);
        float weight = media_path_weight(frame.media.zones[i].volume, position, direction, radius);
        float4 by = frame.media.zones[i].loss;
        bool add = frame.media.zones[i].volume.kind.y != 0u;
        loss += (add ? float4(by.rgb, 0.0) : by - loss) * weight;
        if (ambient) around = lerp(around, frame.media.zones[i].light.y * (add ? around : 1.0), weight);
    }
    return float4(loss.rgb * (ambient ? loss.w : 1.0), around);
}

Media_Water media_water(float3 loss, float share) {
    Media_Water w;
    w.loss = loss;
    w.share = share;
    w.scatter = float3(0.0);
    w.pattern = 1.0;
    w.light = float2(1.0);
    return w;
}

#define MEDIA_MAP_READS 4u // of the maps of a water along a way: no end of theirs stops it, as that of a zone does

// What a water takes of the light along a ray from `from` to `to`, in units
// of a direction of length 1, with the maps of its body (MEDIA_AIR: none known)
// and the zones on the way: of a beam, and of diffuse light coming down.
struct Media_Taken { float3 beam, diffuse, scatter; };
Media_Taken media_taken(Media_Water own, int body, float3 origin, float3 direction, float from, float to) {
    Media_Taken taken = (Media_Taken)0;
    // The parts of a map grow: what is near is of the water that is near.
    uint parts = media_mapped(body) ? MEDIA_MAP_READS : 1u;
    float start = from;
    [loop]
    for (uint k = 1u; k <= parts; k++) {
        float end = k == parts ? to : lerp(from, to, float(k * k) / float(parts * parts));
        Media_Water w = own;
        if (media_varies()) w = media_zoned(media_mapped_at(own, body, origin + direction * (0.5 * (start + end))), origin, direction, start, end);
        taken.beam += w.loss * (end - start);
        taken.diffuse += w.loss * (w.share * (end - start));
        taken.scatter += w.scatter * (end - start);
        start = end;
    }
    return taken;
}

// The most stretches of a ray: it enters and leaves each body and each room once.
#define MEDIA_STEPS (2u * (MEDIA_BODIES + MEDIA_CUTS))

// What of a segment from origin along direction, reach long, the media let
// through: each body by its loss, the highest-priority body applying at each
// point (frame.media.bodies are in priority order), dry bodies taking none;
// with extra samples for paths that can touch a blend (media_loss_at);
// on a ray to the sky (reach FLT_MAX), what each surface it leaves lets in of
// diffuse light. Light rays see the mean surface, stable while a cached hit
// survives a wave. ambient: a local estimate of the light around in place of
// missing probes, of the body at origin alone, as the water is there: what
// comes down to it, times what its zones make of it. Both in one walk: every
// stage that lights a point holds this code several times.
float3 medium_through(float3 origin, float3 direction, float reach = FLT_MAX, bool ambient = false) {
#ifdef MIRAI_DRY_VIEW
    if (MIRAI_DRY_VIEW) return float3(1.0);
#endif
    uint count = frame.media.counts.x;
    if (count == 0u) return float3(1.0);
    float3 optical = 0.0;
    float at = 0.0;
    float entering = 1.0;
    [loop]
    for (uint step = 0u; step <= MEDIA_STEPS && at < reach; step++) {
        float end = reach;
        bool left;
        int body = media_next(origin, direction, at, end, left, ambient);
        if (body >= 0) {
            if (reach == FLT_MAX && left) entering *= frame.media.bodies[body].surface.z;
            float middle = ambient ? 0.0 : min(0.5 * (at + end), 1e6);
            float radius = ambient ? 0.0 : min(0.5 * (end - at), 1e6);
            float4 water = media_loss_at(body, origin + direction * middle, ambient, direction, radius);
            optical += water.rgb * (end - at);
            if (ambient) entering *= water.w;
        }
        if (ambient) break;
        at = end;
    }
    return entering * exp(-optical);
}

// The band of the waves of a body (frame.media.band, the displaced surface
// its plugin wrote over a square around the camera): the height of the surface
// over xz and its normal. False out of the square or without one.
bool media_band_at(float2 xz, out float height, out float3 normal) {
    float4 band = frame.media.band;
    height = 0.0;
    normal = float3(0.0, 1.0, 0.0);
    if (!(band.z > 0.0)) return false;
    float2 uv = (xz - band.xy) / band.z;
    if (any(uv < 0.0) || any(uv > 1.0)) return false;
    float4 texel = material_textures[frame.media.band_texture.x].SampleLevel(linear_sampler, uv, 0.0);
    Media_Body b = frame.media.bodies[frame.media.counts.z - 1u];
    height = b.surface.x + texel.r;
    normal = normalize(float3(texel.g, max(1.0 - dot(texel.gb, texel.gb), 0.0) + 1e-4, texel.b));
    return true;
}

#ifdef MIRAI_FROXEL_PATTERN
static bool media_pattern_sampled = false;
static float4 media_pattern_cell = float4(0.0); // xyz visible segment, w transverse width (m)
static float2 media_pattern_span = float2(0.0);
#endif

// xy spans the projected depth slice, z its transverse width, in texture repeats.
float4 media_plane_sample(uint texture, float2 uv, float3 footprint) {
#ifdef MIRAI_FROXEL_PATTERN
    float span = length(footprint.xy);
    float2 axis = span > footprint.z ? footprint.xy / span : float2(1.0, 0.0);
    return material_textures[texture].SampleGrad(material_sampler, uv,
        axis * max(span, footprint.z), float2(-axis.y, axis.x) * footprint.z);
#else
    return material_textures[texture].SampleLevel(material_sampler, uv, 0.0);
#endif
}

// The planes of a texture of the sun pattern at uv: 0 to 3, then 4 when deep.
void media_planes(uint2 textures, float2 uv, float3 footprint, bool deep, inout float planes[MEDIA_PATTERN_PLANES]) {
    float4 a = media_plane_sample(textures.x, uv, footprint);
    planes[0] = a.r;
    planes[1] = a.g;
    planes[2] = a.b;
    planes[3] = a.a;
    planes[4] = deep ? media_plane_sample(textures.y, uv, footprint).r : 1.0;
}

float media_pattern_depth(uint plane) { return plane < 4u ? frame.media.pattern_depths[plane] : frame.media.pattern_more.x; }

// A pattern keeps its repeats from lining up by a second reading turned by
// the angle of a 3-4-5 triangle, which shares its grid every 5 repeats: the
// texel of that reading, of a texel of the first.
float2 sun_pattern_turn(float2 texel) { return float2(0.6 * texel.x - 0.8 * texel.y, 0.8 * texel.x + 0.6 * texel.y); }
// The share of the second reading at a place, in turns of the period of the patches (x and z).
float sun_pattern_choice(float2 turns) {
    float2 far = turns * 6.2831853;
    return smoothstep(-0.6, 0.6, sin(21.0 * far.x + 9.0 * far.y) + sin(-8.0 * far.x + 20.0 * far.y));
}

// What the sun pattern of the frame (the caustics of a surface, Tessendorf
// §7.2.2) makes of the light of the sun at a depth under the surface, where
// it crossed it: between the planes around the depth by its logarithm, over
// the first from 1 at the surface, under the last the last; a second reading
// turned by the angle of a 3-4-5 triangle chosen against the first in patches
// (sun_pattern_turn), and what scales it over a square (the focus of ripples).
// strength: of what it changes, pattern_map.w but in a zone. Over 1 it gathers
// more light where the pattern is bright and leaves its shade as it is: the
// pattern is never under 0, and neither is the light.
float media_pattern(float2 crossed, float under, float strength) {
    if (!(under > 0.0)) return 1.0;
    float texels = frame.media.pattern_more.z;
    float3 footprint = float3(0.0);
#ifdef MIRAI_FROXEL_PATTERN
    footprint = float3(media_pattern_span, media_pattern_cell.w) * (frame.media.pattern_map.x / texels);
#endif
    bool deep = under > media_pattern_depth(3u);
    float planes[MEDIA_PATTERN_PLANES];
    float patches = frame.media.pattern_more.y;
    if (!(patches > 0.0)) {
        media_planes(frame.media.pattern_textures.xy, (crossed * frame.media.pattern_map.x + frame.media.pattern_map.yz) / texels, footprint, deep, planes);
    } else {
        float2 texel = crossed * frame.media.pattern_map.x + frame.media.pattern_varied.xy;
        float choice = sun_pattern_choice(crossed / patches + frame.media.pattern_varied.zw);
        float first[MEDIA_PATTERN_PLANES], second[MEDIA_PATTERN_PLANES];
        [unroll] for (uint k = 0u; k < MEDIA_PATTERN_PLANES; k++) first[k] = second[k] = 0.0;
        if (choice < 1.0) media_planes(frame.media.pattern_textures.xy, texel / texels, footprint, deep, first);
        if (choice > 0.0) media_planes(frame.media.pattern_textures.xy, sun_pattern_turn(texel) / texels, float3(sun_pattern_turn(footprint.xy), footprint.z), deep, second);
        [unroll] for (uint k = 0u; k < MEDIA_PATTERN_PLANES; k++) planes[k] = lerp(first[k], second[k], choice);
    }
    if (frame.media.pattern_local.z > 0.0) {
        float2 at = (crossed - frame.media.pattern_local.xy) / frame.media.pattern_local.z;
        if (all(at >= 0.0) && all(at <= 1.0)) {
            float focus[MEDIA_PATTERN_PLANES];
            float3 local = float3(0.0);
#ifdef MIRAI_FROXEL_PATTERN
            local = float3(media_pattern_span, media_pattern_cell.w) / frame.media.pattern_local.z;
#endif
            media_planes(frame.media.pattern_textures.zw, at, local, deep, focus);
            [unroll] for (uint k = 0u; k < MEDIA_PATTERN_PLANES; k++) planes[k] *= focus[k];
        }
    }
    float g;
    float top = media_pattern_depth(0u);
    if (under <= top) {
        g = lerp(1.0, planes[0], saturate(under / top));
    } else {
        uint low = 0u;
        [unroll] for (uint k = 1u; k + 1u < MEDIA_PATTERN_PLANES; k++) if (under >= media_pattern_depth(k)) low = k;
        float a = media_pattern_depth(low), b = media_pattern_depth(low + 1u);
        float t = saturate(log(under / a) / log(b / a));
        float pa = 0.0, pb = 0.0;
        [unroll] for (uint k = 0u; k < MEDIA_PATTERN_PLANES; k++) {
            if (k == low) pa = planes[k];
            if (k == low + 1u) pb = planes[k];
        }
        g = lerp(pa, pb, t);
    }
#ifdef MIRAI_FROXEL_PATTERN
    // Scattering fills shadows and spreads the bright foci. Bound the change
    // about unit irradiance even when the floor boosts peaks above unity.
    float contrast = g - 1.0;
    return 1.0 + 0.4 * saturate(strength) * contrast * rsqrt(1.0 + contrast * contrast);
#else
    return 1.0 + (g - 1.0) * (g > 1.0 ? strength : min(strength, 1.0));
#endif
}

// What of the sun reaches a point through the bodies of media.
struct Sun_Through {
    float3 beam;   // of the light of the sun with nothing else in the way, the share that reaches it
    float3 down;   // of it, what the water scatters ahead that comes down around a surface facing up there, past the beam: no shadow takes it
    float3 toward; // where that light comes from: towards the sun, bent by the surface it crossed
};

// The sun at a point through the bodies of media: in none, all of it; in a
// wet body or a dry room (a cabin under the sea), along the way back to the
// sun bent by the surface over it (Snell, Tessendorf eq. 56-60), what each
// body it crosses takes (the highest-priority one at each point), the share
// the surface it leaves lets in (Fresnel, eq. 61-62) and the sun pattern
// where it crossed the surface of the body the pattern is of. Under the wave
// band use the mean surface. In the band use the displaced surface of
// frame.media.band. Past the square of that map but within the
// reach of its waves, a surface (the sheet of the water far away, what floats
// there) is where its surface is, and a point of a medium under the mean
// surface.
// Where maps or zones change the water (Media_Water) the way takes what that
// water does, and the pattern and the light of the sun are of the point.
// patterned: with the pattern. surface: of a surface, not of a medium.
// beam: with the beam; without it, only what comes down, so the pattern goes
// unread and a point in a dry room walks no way to the sun.
// receiver_up: Y of the surface normal, or 1 for light sampled without a surface.
Sun_Through sun_through(float3 position, bool patterned = true, bool surface = true,
                        bool beam = true, float receiver_up = 1.0) {
    Sun_Through r;
    float3 sun = frame.sun_direction.xyz;
    r.beam = float3(1.0);
    r.down = float3(0.0);
    r.toward = sun;
#ifdef MIRAI_DRY_VIEW
    if (MIRAI_DRY_VIEW) return r;
#endif
    // The light on the outside of the only water of the frame crosses none.
#ifdef MIRAI_SUN_OPEN
    if (MIRAI_SUN_OPEN) return r;
#endif
    uint count = frame.media.counts.x;
    if (count == 0u) return r;
    // The body that holds the point: the first in priority order.
    int band = int(frame.media.counts.z) - 1;
    float band_top = 0.0;
    float3 band_normal = float3(0.0, 1.0, 0.0);
    bool reached = band >= 0 && abs(position.y - frame.media.bodies[band].surface.x) <= frame.media.band.w;
    bool banded = reached && media_band_at(position.xz, band_top, band_normal);
    if (!banded && band >= 0) band_top = reached && surface ? position.y : frame.media.bodies[band].surface.x;
    float depth = FLT_MAX; // of the point under the top of that body
    bool left;
    int held = media_next(position, float3(0.0, 1.0, 0.0), 0.0, depth, left, true, band, band_top);
    bool wet = held >= 0;
    if (held == MEDIA_AIR || (!beam && !wet)) return r;
    patterned = patterned && beam;
    if (!(sun.y > 0.0)) {
        r.beam = float3(wet ? 0.0 : 1.0);
        return r;
    }
    // Bent by the top of the body, or of the first body over a dry room.
    float ior = frame.media.bodies[max(held, 0)].surface.w;
    float3 toward = -refract(-sun, float3(0.0, 1.0, 0.0), 1.0 / ior);
    float rise = max(toward.y, 0.2);
    // Refine the crossing only within reach of the waves.
    if (banded) {
        float under = band_top - position.y;
        float3 normal;
        float height;
        if (media_band_at(position.xz + toward.xz * (under / rise), height, normal)) {
            band_top = height;
            band_normal = normal;
        }
    }
    float3 optical = 0.0, diffuse = 0.0, forward = 0.0;
    float entering = 1.0;
    float strength = frame.media.pattern_map.w;
    float sunlight = 1.0;
    Media_Water column = (Media_Water)0;
    bool sampled = false;
    float at = 0.0;
    int last = -1; // the last body the way leaves
    [loop]
    for (uint step = 0u; step <= MEDIA_STEPS; step++) {
        float end = FLT_MAX;
        int through = media_next(position, toward, at, end, left, false, band, band_top); // the body the way crosses from at to end
        if (through >= 0) {
            if (left) {
                float3 normal = through == band ? band_normal : float3(0.0, 1.0, 0.0);
                entering *= 1.0 - fresnel_dielectric(dot(sun, normal), frame.media.bodies[through].surface.w);
                last = through;
            }
            float4 loss = frame.media.bodies[through].loss;
            float4 albedo = frame.media.bodies[through].albedo;
            // One sample of each map at the receiver, shared across dry
            // cuts. Another body on the way has its own maps.
            Media_Water w = media_water(loss.rgb, loss.w);
            w.scatter = loss.rgb * albedo.rgb;
            if (media_varies()) {
                if (through == held && sampled) w = column;
                else {
                    w.pattern = frame.media.pattern_map.w;
                    float3 place = through == held ? position : position + toward * (0.5 * (at + end));
                    w = media_mapped_at(w, through, place);
                    if (through == held) { column = w; sampled = true; }
                }
                w = media_zoned(w, position, toward, at, end, true);
                if (through == held) {
                    strength = w.pattern;
                    sunlight = w.light.x;
                }
            }
            float metres = end - at;
            forward += w.scatter * (metres * albedo.w);
            optical += w.loss * metres;
            diffuse += w.loss * (w.share * metres);
        }
        if (!(end < FLT_MAX)) break;
        at = end;
    }
    float3 kept = exp(-optical);
    r.toward = toward;
    r.beam = entering * kept;
    // With the mean coefficients along the path, integrate forward scattering
    // from the beam at fraction u, attenuated as diffuse light the rest of
    // the way: integral of exp(-optical*u - d*(1-u)) over 0..1. Near equal
    // depths use the limiting mean to avoid cancellation. Absorption alone
    // never sends light into a shadow, even at grazing incidence.
    if (wet) {
        float3 d = diffuse * toward.y;
        float3 around = exp(-d);
        float3 gap = abs(optical - d);
        float3 mean = select(gap < 1e-3, 0.5 * (around + kept),
                             abs(around - kept) / max(gap, 1e-3));
        r.down = entering * min(forward, optical) * mean;
    }
    int patterned_body = int(frame.media.counts.y) - 1;
    r.beam *= sunlight;
    r.down *= sunlight;
    if (patterned && receiver_up > 0.0 && last >= 0 && last == patterned_body) {
        float under = (last == band ? band_top : frame.media.bodies[last].surface.x) - position.y;
        // The horizontal projection stretches on steep faces. Fade both the bright
        // and dark parts back to the unpatterned beam, even at strengths above one.
#ifdef MIRAI_FROXEL_PATTERN
        // Project the segment along the refracted sun onto the mean surface.
        media_pattern_span = media_pattern_cell.xz - toward.xz * (media_pattern_cell.y / rise);
        media_pattern_sampled = under > 0.0 && strength > 0.0;
#endif
        float pattern = media_pattern(position.xz + toward.xz * (under / rise), under, strength);
        r.beam *= lerp(1.0, pattern, smoothstep(0.0, 1.0, receiver_up));
    }
    // From the surface down MEDIA_SURFACE_FADE, from all of it to what the
    // way lets through: the sheet of the water, a little off the surface the
    // light sees, and what crosses the surface stay steady.
    if (wet) {
        float fade = saturate(depth / MEDIA_SURFACE_FADE);
        r.beam = lerp(float3(1.0), r.beam, fade);
        r.down *= fade;
    }
    return r;
}
#endif
