// What of the light of the sun and of other light reaches a point through the
// bodies of media of the frame (render.frame_media, frame.media): water under
// its surface, and the dry rooms that take it out of where they are. One
// function for every surface, medium and particle the sun lights
// (sun_through), one for the rays of lamps and probes (medium_through).
// After scene.slang's frame and texture table.
#ifndef MIRAI_SUN_THROUGH_SLANG
#define MIRAI_SUN_THROUGH_SLANG
#include "box_interval.slang"

// m: under the surface of the water, the depth over which the sun goes
// from all of it to what the way down lets through.
static const float MEDIA_SURFACE_FADE = 0.25;

bool media_dry(Media_Body b) { return !(b.surface.w > 0.0); }

// The way of a ray inside a body, in units of its direction: under its top
// for a plane, which the box only bounds sideways.
float2 media_span(Media_Body b, float top, float3 origin, float3 direction) {
    if (b.surface.y > 0.5) {
        float height = top - origin.y;
        if (abs(direction.y) < 1e-12) return float2(0.0, height > 0.0 ? 1e30 : 0.0);
        float t = height / direction.y;
        return direction.y > 0.0 ? float2(0.0, t) : float2(t, 1e30);
    }
    return box_interval(transform_point(b.to_box, origin), transform_vector(b.to_box, direction), float3(0.5));
}

// What of a segment from origin along direction, reach long, the media let
// through: each body by its loss, the highest-priority body applying at each
// point (frame.media.bodies are in priority order), dry bodies taking none;
// on a ray to the sky (reach FLT_MAX), what each surface it leaves lets in of
// diffuse light. Light rays see the mean surface, stable while a cached hit
// survives a wave. ambient: a local estimate of the light around in place of
// missing probes, of the body at origin alone: what comes down to it.
float3 medium_through(float3 origin, float3 direction, float reach = FLT_MAX, bool ambient = false) {
    uint count = frame.media.counts.x;
    if (count == 0u) return float3(1.0);
    if (ambient) {
        for (uint i = 0u; i < count; i++) {
            Media_Body b = frame.media.bodies[i];
            float2 span = media_span(b, b.surface.x, origin, direction);
            if (span.x <= 0.0 && span.y > 0.0) return b.surface.z * exp(-b.loss.rgb * (b.loss.w * span.y));
        }
        return float3(1.0);
    }
    float3 optical = 0.0;
    float at = 0.0;
    float entering = 1.0;
    for (uint step = 0u; step <= count * 2u && at < reach; step++) {
        float end = reach;
        for (uint i = 0u; i < count; i++) {
            Media_Body b = frame.media.bodies[i];
            float2 span = media_span(b, b.surface.x, origin, direction);
            if (span.y <= max(span.x, at) || span.x >= end) continue;
            if (span.x > at) {
                end = span.x;
                continue;
            }
            end = min(end, span.y);
            if (reach == FLT_MAX && end == span.y) entering *= b.surface.z;
            optical += b.loss.rgb * (end - at);
            break;
        }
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
// Its strength scales what it changes.
float media_pattern(float2 crossed, float under) {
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
    return 1.0 + (g - 1.0) * frame.media.pattern_map.w;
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
// patterned: with the pattern. surface: of a surface, not of a medium.
// beam: with the beam; without it, only what comes down, so the pattern goes
// unread and a point in a dry room walks no way to the sun.
Sun_Through sun_through(float3 position, bool patterned = true, bool surface = true, bool beam = true) {
    Sun_Through r;
    float3 sun = frame.sun_direction.xyz;
    r.beam = float3(1.0);
    r.down = float3(0.0);
    r.toward = sun;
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
            optical += b.loss.rgb * (end - at);
            diffuse += b.loss.rgb * (b.loss.w * (end - at));
            if (end == span.y && !media_dry(b)) {
                float3 normal = int(i) == band ? band_normal : float3(0.0, 1.0, 0.0);
                entering *= 1.0 - fresnel_dielectric(dot(sun, normal), b.surface.w);
                left = int(i);
            }
            break;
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
    if (patterned && left >= 0 && left == patterned_body) {
        float under = (left == band ? crossing_top : frame.media.bodies[left].surface.x) - position.y;
        r.beam *= media_pattern(position.xz + toward.xz * (under / rise), under);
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
