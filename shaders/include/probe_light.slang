// The light of the probe volume around a point, through the probe gates of
// the extensions. A source that reads it includes this, so only its stages
// change with a probe hook.
#ifndef MIRAI_PROBE_LIGHT_SLANG
#define MIRAI_PROBE_LIGHT_SLANG
#include "scene.slang"
#ifdef MIRAI_HOOK_PROBES
#include <extension_probes.slang>
#endif

// Irradiance (in Lambert-normalized radiance units) arriving around each
// direction a surface point wants, from the probe volume, or zero when no
// cache exists (callers add their own ambient floor) or no probe holds light
// yet; beyond the cascades, the sky's, which the last one blends into. w is
// the share of it that comes from the sky. The normal places the lookup and weights the probes; the
// directions are what the irradiance is read for.
// `view_dir` points towards the eye or the origin of the ray that found the
// point, `viewer_distance` away; below 0, the eye of the view.
// The share of it that comes through a gate of an extension is that of the
// place beyond the gate, so the light of a point at a gate is the same on both
// of its sides.
void probe_volume_light(float3 position, float3 normal, float3 view_dir, float viewer_distance, Probe_Directions directions, bool surface, out float4 light[PROBE_READS]) {
    float pending = probe_volume_read(position, normal, view_dir, viewer_distance, directions, surface, light);
    float beyond = pending >= 0.0 ? probe_volume_beyond(position) : 1.0;
    float sky = lerp(pending, 1.0, beyond);
    if (sky <= 0.0) return;
    [ForceUnroll]
    for (int d = 0; d < PROBE_READS; d++) {
        if (!probe_wants(directions, d)) continue;
        // Keep the same lobe beyond the last probe. A hemisphere in place of
        // the reflected sky makes a band across a smooth surface at that edge.
        float gloss = d == PROBE_DIFFUSE ? 0.0 : probe_gloss_share(directions.rough[d]);
        float3 outside = gloss < 1.0 ? sky_irradiance(directions.at[d]) : float3(0.0);
        if (gloss > 0.0) outside = lerp(outside, sky_radiance(directions.at[d], directions.rough[d]), gloss);
        outside *= medium_through(position, d == PROBE_DIFFUSE ? float3(0, 1, 0) : directions.at[d], FLT_MAX, true);
        light[d] = light[d] * (1.0 - beyond) + float4(outside, 1.0) * sky;
    }
}

// `surface` false: a point that is not on a surface (a particle of the vfx plugin), whose
// normal is only a direction to read around. w: the share of each light that
// comes from the sky (probe_specular).
void sample_probes_around(float3 position, float3 normal, float3 view_dir, Probe_Directions directions, out float4 light[PROBE_READS], float viewer_distance = -1.0, bool surface = true) {
    [ForceUnroll]
    for (int d = 0; d < PROBE_READS; d++) light[d] = float4(0.0);
    if (frame.volume_atlas.w == 0u || directions.wants == 0u) return;
    if (viewer_distance < 0.0) viewer_distance = eye_distance(position);
    probe_volume_light(position, normal, view_dir, viewer_distance, directions, surface, light);
#ifdef MIRAI_HOOK_PROBES
    // Each direction looks through the gate that gives it the most, one after
    // another (picked by value, not by index, to keep the light in registers).
    [loop]
    for (uint d = 0u; d < uint(PROBE_READS); d++) {
        if ((directions.wants & (1u << d)) == 0u) continue;
        float3 direction = d == 0u ? directions.at[0] : (d == 1u ? directions.at[1] : directions.at[2]);
        float3 beyond, front;
        float4 through[3];
        float share = mirai_probe_gate(position, direction, beyond, front, through);
        if (share <= 0.0) continue;
        float4 there[PROBE_READS];
        probe_volume_light(beyond, normalize(transform_vector(through, normal)), front, viewer_distance, probe_directions(normalize(transform_vector(through, direction))), surface, there);
        float4 here = d == 0u ? light[0] : (d == 1u ? light[1] : light[2]);
        float4 mixed = lerp(here, there[0], share);
        light[0] = d == 0u ? mixed : light[0];
        light[1] = d == 1u ? mixed : light[1];
        light[2] = d == 2u ? mixed : light[2];
    }
#endif
}
float3 sample_probes_towards(float3 position, float3 normal, float3 view_dir, float3 direction, float viewer_distance = -1.0, bool surface = true) {
    float4 light[PROBE_READS];
    sample_probes_around(position, normal, view_dir, probe_directions(direction), light, viewer_distance, surface);
    return light[0].rgb;
}
float3 sample_probes(float3 position, float3 normal, float3 view_dir, float viewer_distance = -1.0) {
    return sample_probes_towards(position, normal, view_dir, normal, viewer_distance);
}

// Whether the probe volume holds the light around: GI is on and its probes traced.
bool indirect_cached() { return (frame.flags & FRAME_FLAG_GI) != 0u && frame.volume_atlas.w != 0u; }

// The irradiance around the normal of a point that the view gets from what
// holds the light around: the probe volume, or without it the sky, which
// nothing then shadows but the ambient occlusion of the material; either by
// frame.indirect.
float3 indirect_irradiance(float3 position, float3 normal, float3 view_dir, bool surface = true) {
    if (!indirect_cached()) return sky_irradiance(normal) * frame.indirect * medium_through(position, float3(0, 1, 0), FLT_MAX, true);
    return sample_probes_towards(position, normal, view_dir, normal, -1.0, surface) * frame.indirect;
}

// What a specular lobe of that roughness gathers around `direction` from what
// the probes hold there (`around`, w the share of it from the sky): their
// gloss, which holds the sky as blurred as their rays read it. Where the frame
// shows a background, a smoother lobe sees more of that share as the
// background (sky_reflected).
float3 probe_specular(float4 around, float3 direction, float roughness, bool exterior) {
    // The nearest probes can straddle a water surface. Their sky visibility
    // still describes occlusion, but the reflected ray starts on the air side.
    if (exterior && around.w > 0.0)
        around.rgb = lerp(around.rgb, sky_radiance(direction, roughness),
                          around.w * probe_gloss_share(roughness));
    if (frame.background_map.y < 0.5) return around.rgb;
    return lerp(around.rgb, background_look(direction, roughness), around.w * (1.0 - roughness));
}

// What indirect_lobes reads: the light around the normal, and around the
// dominant directions of the specular lobe and of the coat.
#define INDIRECT_DIFFUSE (1u << PROBE_DIFFUSE)
#define INDIRECT_SPECULAR (1u << PROBE_SPECULAR)
#define INDIRECT_COAT (1u << PROBE_COAT)
// Skip sampling back-side transmission irradiance when the caller supplies it (contact.comp).
#define INDIRECT_NO_BACK (1u << 3u)

// The light around a point of shading `s` for the lobes in `wants`, from one
// read of the probe volume, or without it from the sky, by frame.indirect;
// zero for the others. A point that lets light through also gets the
// irradiance around its other side unless INDIRECT_NO_BACK is set. Both sides
// read in one call in the source: a second would be a second copy of the read
// in every stage, whatever `wants` asks at run time.
Indirect indirect_lobes(float3 position, float3 normal, float3 view_dir, Shading s, uint wants, float occlusion, bool exterior = false) {
    Indirect light = indirect_make(float3(0.0), float3(0.0), occlusion);
    light.coat_radiance = float3(0.0);
    bool back = (wants & INDIRECT_NO_BACK) == 0u && shading_transmits(s);
    wants &= ~INDIRECT_NO_BACK;
    [loop]
    for (uint side = 0u; side < 2u; side++) {
        uint asked = side == 0u ? wants : (back ? INDIRECT_DIFFUSE : 0u);
        if (asked == 0u) continue;
        float3 n = side == 0u ? normal : -normal;
        Probe_Directions directions;
        directions.at[PROBE_DIFFUSE] = n;
        directions.at[PROBE_SPECULAR] = (asked & INDIRECT_SPECULAR) != 0u ? dominant_direction(s) : n;
        directions.at[PROBE_COAT] = (asked & INDIRECT_COAT) != 0u ? coat_dominant_direction(s) : n;
        directions.rough[PROBE_DIFFUSE] = 1.0;
        directions.rough[PROBE_SPECULAR] = s.roughness;
        directions.rough[PROBE_COAT] = s.coat_roughness;
        directions.wants = asked;
        float3 irradiance = float3(0.0), radiance = float3(0.0), coat = float3(0.0);
        if (!indirect_cached()) {
            if ((asked & INDIRECT_DIFFUSE) != 0u) irradiance = sky_irradiance(n) * frame.indirect * medium_through(position, float3(0, 1, 0), FLT_MAX, true);
            if ((asked & INDIRECT_SPECULAR) != 0u) radiance = sky_reflected(directions.at[PROBE_SPECULAR], s.roughness) * frame.indirect * (exterior ? float3(1.0) : medium_through(position, directions.at[PROBE_SPECULAR], FLT_MAX, true));
            if ((asked & INDIRECT_COAT) != 0u) coat = sky_reflected(directions.at[PROBE_COAT], s.coat_roughness) * frame.indirect * (exterior ? float3(1.0) : medium_through(position, directions.at[PROBE_COAT], FLT_MAX, true));
        } else {
            float4 around[PROBE_READS];
            sample_probes_around(position, n, view_dir, directions, around);
            irradiance = around[PROBE_DIFFUSE].rgb * frame.indirect;
            radiance = probe_specular(around[PROBE_SPECULAR], directions.at[PROBE_SPECULAR], s.roughness, exterior) * frame.indirect;
            coat = probe_specular(around[PROBE_COAT], directions.at[PROBE_COAT], s.coat_roughness, exterior) * frame.indirect;
        }
        if (side != 0u) {
            light.back_irradiance = irradiance;
            continue;
        }
        light.irradiance = irradiance;
        light.radiance = radiance;
        light.coat_radiance = coat;
    }
    return light;
}

// A light in the bits of one float: 8 bits of each channel under an exponent
// they share, of 5 bits over the range of a half float, and bit 29 set with
// bit 30 clear, so that the float is a normal one, which a texture keeps as it
// is (contact.comp takes two to the composition in one texel).
float light_pack(float3 light) {
    light = clamp(finite_or_zero(light), 0.0, 65000.0);
    float most = max(light.r, max(light.g, light.b));
    int e = clamp(int(floor(log2(max(most, 1e-30)))) + 1, -15, 16);
    uint3 q = min(uint3(light * exp2(float(8 - e)) + 0.5), uint3(255u));
    return asfloat((1u << 29) | (uint(e + 15) << 24) | (q.r << 16) | (q.g << 8) | q.b);
}
float3 light_unpack(float packed) {
    uint bits = asuint(packed);
    float3 q = float3(float((bits >> 16) & 255u), float((bits >> 8) & 255u), float(bits & 255u));
    return q * exp2(float(int((bits >> 24) & 31u) - 23));
}
#endif
