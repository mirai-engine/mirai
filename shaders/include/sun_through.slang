// What of the light of the sun and of other light reaches a point through the
// bodies of media of the frame (render.frame_media, frame.media): water under
// its surface, and the dry rooms that take it out of where they are. One
// function for every surface, medium and particle the sun lights
// (sun_through), one for the rays of lamps and probes (medium_through).
// After scene.slang's frame and texture table.
#ifndef MIRAI_SUN_THROUGH_SLANG
#define MIRAI_SUN_THROUGH_SLANG
#include "volume.slang"

// m: under the surface of the water, the depth over which the sun goes
// from all of it to what the way down lets through.
static const float MEDIA_SURFACE_FADE = 0.25;

bool media_dry(Media_Body b) { return !(b.surface.w > 0.0); }

// The way of a ray inside a body, in units of its direction: under its top
// for a plane, which the box only bounds sideways; of a dry body, over the
// water that came back into it.
float2 media_span(Media_Body b, float top, float3 origin, float3 direction) {
    if (b.surface.y == MEDIA_PLANE) {
        float height = top - origin.y;
        if (abs(direction.y) < 1e-12) return float2(0.0, height > 0.0 ? 1e30 : 0.0);
        float t = height / direction.y;
        return direction.y > 0.0 ? float2(0.0, t) : float2(t, 1e30);
    }
    float2 span = boxed_interval(b.surface.y, b.to_box, origin, direction);
    return media_dry(b) ? interval_above(span, b.surface.x, origin.y, direction.y) : span;
}

// The water of a body at a point, with the zones over it (render.Media_Zone).
struct Media_Water {
    float3 loss;    // 1/m it takes of each colour
    float share;    // of loss, what diffuse light coming down takes
    float3 scatter; // 1/m of each colour it scatters
    float pattern;  // how much of the sun pattern it keeps
    float2 light;   // what the light of the sun (x) and the light around of the sky (y) are times in it
};

bool media_zones_any() { return frame.media.band_texture.y != 0u; }

// By the weight of each zone there: it replaces what is below, or adds what
// it takes and scatters to it and dims the light over it.
Media_Water media_zoned(Media_Water w, float3 position) {
    [loop]
    for (uint i = 0u; i < frame.media.band_texture.y; i++) {
        Media_Zone z = frame.media.zones[i];
        float weight = volume_weight(z.volume, position);
        if (!(weight > 0.0)) continue;
        if (z.volume.kind.y != 0u) {
            w.loss += z.loss.rgb * weight;
            w.scatter += z.scatter.rgb * weight;
            w.pattern += z.scatter.w * weight;
            w.light *= lerp(float2(1.0), z.light.xy, weight);
        } else {
            w.loss = lerp(w.loss, z.loss.rgb, weight);
            w.share = lerp(w.share, z.loss.w, weight);
            w.scatter = lerp(w.scatter, z.scatter.rgb, weight);
            w.pattern = lerp(w.pattern, z.scatter.w, weight);
            w.light = lerp(w.light, z.light.xy, weight);
        }
    }
    return w;
}

// What a wet body takes of a beam at a point, with the zones there, or if
// ambient of diffuse light coming down, and in w what they make of the light
// around, else 1: media_zoned for the light every stage traces many times
// over, as little code as that takes.
float4 media_loss_at(Media_Body b, float3 position, bool ambient) {
    float4 loss = b.loss;
    float around = 1.0;
    [loop]
    for (uint i = 0u; i < frame.media.band_texture.y; i++) {
        float weight = volume_weight(frame.media.zones[i].volume, position);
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

// Where the stretch of a ray that starts at `at` ends, `to` at most: where the
// ray enters or leaves a zone next, so that in a stretch the same ones hold it.
// zoned: some zone holds it. Without arrays nor unrolled loops: every stage
// that lights a point carries this code, and only one with zones runs it.
float media_walk_end(float3 origin, float3 direction, float at, float to, out bool zoned) {
    zoned = false;
    [loop]
    for (uint i = 0u; i < frame.media.band_texture.y; i++) {
        float2 span = volume_interval(frame.media.zones[i].volume, origin, direction);
        if (span.y <= max(span.x, at) || span.x >= to) continue;
        if (span.x > at) {
            to = span.x;
        } else {
            to = min(to, span.y);
            zoned = true;
        }
    }
    return to;
}
// The most stretches between two places of a ray, and the places of one the
// weights of its zones are taken at: they change over it.
#define MEDIA_WALK_STEPS (2u * MEDIA_ZONES + 1u)
#define MEDIA_ZONE_POINTS 4u

// What a water takes of the light along a ray from `from` to `to`, in units
// of a direction of length 1, with the zones on the way: of a beam, and of
// diffuse light coming down.
struct Media_Taken { float3 beam, diffuse; };
Media_Taken media_taken(Media_Water own, float3 origin, float3 direction, float from, float to) {
    Media_Taken taken;
    taken.beam = own.loss * (to - from);
    taken.diffuse = taken.beam * own.share;
    if (!media_zones_any()) return taken;
    taken.beam = taken.diffuse = float3(0.0);
    [loop]
    for (uint i = 0u; i < MEDIA_WALK_STEPS && from < to; i++) {
        bool zoned;
        float end = media_walk_end(origin, direction, from, to, zoned);
        uint points = zoned ? MEDIA_ZONE_POINTS : 1u;
        float part = (end - from) / float(points);
        [loop]
        for (uint k = 0u; k < points; k++) {
            Media_Water w = own;
            if (zoned) w = media_zoned(own, origin + direction * (from + (float(k) + 0.5) * part));
            taken.beam += w.loss * part;
            taken.diffuse += w.loss * (w.share * part);
        }
        from = end;
    }
    return taken;
}

// What of a segment from origin along direction, reach long, the media let
// through: each body by its loss, the highest-priority body applying at each
// point (frame.media.bodies are in priority order), dry bodies taking none;
// with the zones of the water in the middle of each stretch (media_loss_at);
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
    for (uint step = 0u; step <= count * 2u && at < reach; step++) {
        float end = reach;
        for (uint i = 0u; i < count; i++) {
            Media_Body b = frame.media.bodies[i];
            float2 span = media_span(b, b.surface.x, origin, direction);
            if (ambient ? !(span.x <= 0.0 && span.y > 0.0) : span.y <= max(span.x, at) || span.x >= end) continue;
            if (span.x > at) {
                end = span.x;
                continue;
            }
            end = min(end, span.y);
            bool dry = media_dry(b);
            if (reach == FLT_MAX && end == span.y && !(ambient && dry)) entering *= b.surface.z;
            // The way of a lamp or of a probe ray is short beside a zone: it
            // takes the water of the middle of the stretch.
            float middle = ambient ? 0.0 : min(0.5 * (at + end), 1e6);
            if (!dry) {
                float4 water = media_loss_at(b, origin + direction * middle, ambient);
                optical += water.rgb * (end - at);
                if (ambient) entering *= water.w;
            }
            break;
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

// The planes of a texture of the sun pattern at uv: 0 to 3, then 4 when deep.
void media_planes(uint2 textures, float2 uv, bool deep, inout float planes[MEDIA_PATTERN_PLANES]) {
    float4 a = material_textures[textures.x].SampleLevel(material_sampler, uv, 0.0);
    planes[0] = a.r;
    planes[1] = a.g;
    planes[2] = a.b;
    planes[3] = a.a;
    planes[4] = deep ? material_textures[textures.y].SampleLevel(material_sampler, uv, 0.0).r : 1.0;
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
// strength: of what it changes, pattern_map.w but in a zone.
float media_pattern(float2 crossed, float under, float strength) {
    if (!(under > 0.0)) return 1.0;
    float texels = frame.media.pattern_more.z;
    bool deep = under > media_pattern_depth(3u);
    float planes[MEDIA_PATTERN_PLANES];
    float patches = frame.media.pattern_more.y;
    if (!(patches > 0.0)) {
        media_planes(frame.media.pattern_textures.xy, (crossed * frame.media.pattern_map.x + frame.media.pattern_map.yz) / texels, deep, planes);
    } else {
        float2 texel = crossed * frame.media.pattern_map.x + frame.media.pattern_varied.xy;
        float choice = sun_pattern_choice(crossed / patches + frame.media.pattern_varied.zw);
        float first[MEDIA_PATTERN_PLANES], second[MEDIA_PATTERN_PLANES];
        [unroll] for (uint k = 0u; k < MEDIA_PATTERN_PLANES; k++) first[k] = second[k] = 0.0;
        if (choice < 1.0) media_planes(frame.media.pattern_textures.xy, texel / texels, deep, first);
        if (choice > 0.0) media_planes(frame.media.pattern_textures.xy, sun_pattern_turn(texel) / texels, deep, second);
        [unroll] for (uint k = 0u; k < MEDIA_PATTERN_PLANES; k++) planes[k] = lerp(first[k], second[k], choice);
    }
    if (frame.media.pattern_local.z > 0.0) {
        float2 at = (crossed - frame.media.pattern_local.xy) / frame.media.pattern_local.z;
        if (all(at >= 0.0) && all(at <= 1.0)) {
            float focus[MEDIA_PATTERN_PLANES];
            media_planes(frame.media.pattern_textures.zw, at, deep, focus);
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
    return 1.0 + (g - 1.0) * strength;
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
// where it crossed the surface of the body the pattern is of. Under the band
// of the waves a body reaches, the mean surface, the displaced surface of
// frame.media.band placing the crossing (its pattern and Fresnel); in the
// band, that displaced surface; past the square of that map but within the
// reach of its waves, a surface (the sheet of the water far away, what floats
// there) is where its surface is, and a point of a medium under the mean
// surface.
// In a zone of the water (render.Media_Zone) the way takes what that water
// does, and the pattern and the light of the sun are of the zones the point
// is in, by their weight there.
// patterned: with the pattern. surface: of a surface, not of a medium.
// beam: with the beam; without it, only what comes down, so the pattern goes
// unread and a point in a dry room walks no way to the sun.
Sun_Through sun_through(float3 position, bool patterned = true, bool surface = true, bool beam = true) {
    Sun_Through r;
    float3 sun = frame.sun_direction.xyz;
    r.beam = float3(1.0);
    r.down = float3(0.0);
    r.toward = sun;
#ifdef MIRAI_DRY_VIEW
    if (MIRAI_DRY_VIEW) return r;
#endif
    uint count = frame.media.counts.x;
    if (count == 0u) return r;
    // The body that holds the point: the first in priority order.
    int held = -1;
    float depth = 0.0; // of the point under the top of that body
    int band = int(frame.media.counts.z) - 1;
    float band_top = 0.0;
    float3 band_normal = float3(0.0, 1.0, 0.0);
    bool reached = band >= 0 && abs(position.y - frame.media.bodies[band].surface.x) <= frame.media.band.w;
    bool banded = reached && media_band_at(position.xz, band_top, band_normal);
    if (!banded && band >= 0) band_top = reached && surface ? position.y : frame.media.bodies[band].surface.x;
    for (uint i = 0u; i < count; i++) {
        Media_Body b = frame.media.bodies[i];
        float top = int(i) == band ? band_top : b.surface.x;
        float2 span = media_span(b, top, position, float3(0.0, 1.0, 0.0));
        if (span.x <= 0.0 && span.y > 0.0) {
            held = int(i);
            depth = span.y;
            break;
        }
    }
    if (held < 0 || (!beam && media_dry(frame.media.bodies[held]))) return r;
    patterned = patterned && beam;
    // Bent by the top of the body, or of the first wet body over a dry room.
    float ior = frame.media.bodies[held].surface.w;
    for (uint i = 0u; i < count && !(ior > 0.0); i++) ior = frame.media.bodies[i].surface.w;
    if (!(sun.y > 0.0) || !(ior > 0.0)) {
        r.beam = float3(media_dry(frame.media.bodies[held]) ? 1.0 : 0.0);
        return r;
    }
    float3 toward = -refract(-sun, float3(0.0, 1.0, 0.0), 1.0 / ior);
    float rise = max(toward.y, 0.2);
    // Over the map of the band, the surface where the way back crosses it:
    // in the band the top the way leaves; under it, where the pattern and the
    // Fresnel of the crossing are read, the way keeping the mean surface.
    float crossing_top = band_top;
    if (band >= 0 && (banded || held == band)) {
        float under = band_top - position.y;
        float3 normal;
        float height;
        if (media_band_at(position.xz + toward.xz * (under / rise), height, normal)) {
            crossing_top = height;
            band_normal = normal;
            if (banded) band_top = height;
        }
    }
    // The way through each body, once; the walk below reads them.
    float2 spans[MEDIA_BODIES];
    [unroll] for (uint i = 0u; i < MEDIA_BODIES; i++) {
        spans[i] = float2(0.0);
        if (i < count) spans[i] = media_span(frame.media.bodies[i], int(i) == band ? band_top : frame.media.bodies[i].surface.x, position, toward);
    }
    float3 optical = 0.0, diffuse = 0.0;
    float entering = 1.0;
    float at = 0.0;
    int left = -1; // the last wet body the way leaves
    for (uint step = 0u; step <= count * 2u; step++) {
        float end = FLT_MAX;
        int through = -1; // the body the way crosses from at to end
        [unroll] for (uint i = 0u; i < MEDIA_BODIES; i++) {
            if (i >= count) break;
            Media_Body b = frame.media.bodies[i];
            float2 span = spans[i];
            if (span.y <= max(span.x, at) || span.x >= end) continue;
            if (span.x > at) {
                end = span.x;
                continue;
            }
            end = min(end, span.y);
            through = int(i);
            if (end == span.y && !media_dry(b)) {
                float3 normal = int(i) == band ? band_normal : float3(0.0, 1.0, 0.0);
                entering *= 1.0 - fresnel_dielectric(dot(sun, normal), b.surface.w);
                left = int(i);
            }
            break;
        }
        if (through >= 0 && !media_dry(frame.media.bodies[through])) {
            float4 loss = frame.media.bodies[through].loss;
            Media_Taken taken = media_taken(media_water(loss.rgb, loss.w), position, toward, at, end);
            optical += taken.beam;
            diffuse += taken.diffuse;
        }
        if (!(end < FLT_MAX)) break;
        at = end;
    }
    float3 kept = exp(-optical);
    r.toward = toward;
    r.beam = entering * kept;
    // What comes down around: only where the point is in the water, which
    // scatters it there; a dry room keeps what its walls and windows let in.
    if (!media_dry(frame.media.bodies[held])) r.down = entering * max(exp(-diffuse * toward.y) - kept, 0.0);
    int patterned_body = int(frame.media.counts.y) - 1;
    float strength = frame.media.pattern_map.w;
    if (media_zones_any() && !media_dry(frame.media.bodies[held])) {
        Media_Water w = media_water(float3(0.0), 0.0);
        w.pattern = strength;
        w = media_zoned(w, position);
        strength = w.pattern;
        r.beam *= w.light.x;
        r.down *= w.light.x;
    }
    if (patterned && left >= 0 && left == patterned_body) {
        float under = (left == band ? crossing_top : frame.media.bodies[left].surface.x) - position.y;
        r.beam *= media_pattern(position.xz + toward.xz * (under / rise), under, strength);
    }
    // From the surface down MEDIA_SURFACE_FADE, from all of it to what the
    // way lets through: the sheet of the water, a little off the surface the
    // light sees, and what crosses the surface stay steady.
    if (!media_dry(frame.media.bodies[held])) {
        float fade = saturate(depth / MEDIA_SURFACE_FADE);
        r.beam = lerp(float3(1.0), r.beam, fade);
        r.down *= fade;
    }
    return r;
}
#endif
