//! mirai hook vertex foliage_lean foliage_sway
// How a vertex of an instance of a batch of foliage moves (params.y 1; the
// batches of anything else are left alone): bent about the place of its
// instance by the lean of the whole plant, by the red of its vertex color,
// stirring on its own by as much as its plant leans, and its leaves
// fluttering on top, by the red and the green. The lean is that of the wind
// where it stands in the waves of its gusts, by the sway of its type
// (params.x: Batch_Desc.vertex), and that of the field of trampled foliage,
// which leans every batch of foliage away from where bodies passed
// (foliage.Foliage_Trample); the flutter, that of the wind by the flutter of
// its type (params.z). What the whole plant does is the part of each
// instance; each vertex only places itself by it. What the wind does fades
// out with the distance from the eye (foliage_wind_fade).
// The maps of the shadows near the eye place a swaying caster through it too;
// no ray meets it swaying.
#include "foliage_sway.slang"

// A trampled plant can still lean beyond the wind, even in another view.
// Else the chord of its bend is at most height times angle, plus the
// turbulence and flutter in params.w (hook_vertex). Keep the full wind
// through its fade and leave slack at both boundaries for float rounding.
#define MIRAI_BATCH_REACH foliage_reach
float foliage_reach(float3 pivot, float4 params, float top, float full) {
    if (!(params.y > 0.0)) return full;
    float4 field = frame.foliage_wind.trample;
    if (frame.foliage_wind.textures.x != 0xffffffffu &&
        all(abs(pivot.xz - field.xy) <= 0.501 * field.w)) return full;
    float3 offset = pivot - frame.camera_position.xyz;
    float distance = frame.cut.z * 1.001;
    if (!(distance > 0.0) || dot(offset, offset) > distance * distance) return 0.0;
    return (max(top - pivot.y, 0.0) * (WIND_SPEED_MAX * params.x) + params.w) * 1.001;
}

// The lean the field keeps at a plant standing at pivot, radians along x and
// z of the world: none outside the field, fading at its edge, nor where what
// leaned it passed far above or below the plant. The call for the motion
// vectors (time of the frame before) reads the field of the frame before.
float2 foliage_trampled(float3 pivot, float time) {
    uint texture = time != frame.time.x ? frame.foliage_wind.textures.y : frame.foliage_wind.textures.x;
    if (texture == 0xffffffffu) return float2(0.0);
    float4 field = frame.foliage_wind.trample;
    float2 from = abs(pivot.xz - field.xy) / (0.5 * field.w);
    float edge = 1.0 - smoothstep(0.8, 1.0, max(from.x, from.y));
    if (!(edge > 0.0)) return float2(0.0);
    // Texel i of the world is kept at i modulo the side, which the repeating sampler wraps.
    float2 wrap = origin_wrap(frame.origin.xyz, float3(field.w, 1.0, field.w)).xz;
    float4 v = mirai_sample_texture_level(texture, (pivot.xz + wrap) / field.w, 0.0);
    if (!(v.w > 1e-3)) return float2(0.0);
    float above = pivot.y - (field.z + v.z / v.w);
    float near = 1.0 - smoothstep(0.5, 1.0, max(-above, 2.0 * above) / FOLIAGE_BEND_RADIUS_MAX);
    return v.xy * (edge * near);
}

// The lean of a plant at time, radians along x and z of the world, in xy;
// the metres its leaves flutter in z (foliage_wind_flutter), and in w the
// beat its leaves and blades stir at (foliage_beat), which runs wherever a
// wind moves something of it. All zero: it rests.
float4 foliage_lean(float3 pivot, float4 params, float time) {
    if (!(params.y > 0.0)) return float4(0.0);
    float2 lean = foliage_trampled(pivot, time);
    float2 flutter = float2(0.0);
    bool sways = params.x > 0.0 || params.z > 0.0;
    float fade = sways ? foliage_wind_fade(pivot) : 0.0;
    // What is trampled past the reach of the wind stirs on as it did within it.
    if (fade > 0.0 || (sways && any(lean != 0.0))) {
        float4 wind = wind_at(frame.foliage_wind.wind, pivot);
        if (dot(wind.xz, wind.xz) > 0.0) {
            Foliage_Wave wave = foliage_wave(pivot, frame.origin.xyz);
            float2 gust = foliage_gust(wind.w, wave, time);
            lean += foliage_wind_lean(wind.xyz, gust, fade, params.x);
            flutter = float2(foliage_wind_flutter(wind.xyz, gust, params.z) * fade, foliage_beat(wave, time));
        }
    }
    return float4(lean, flutter);
}

float3 foliage_sway(float3 world, float3 pivot, float4 color, float4 lean) {
    float3 rest = world - pivot;
    float2 bent = lean.xy * color.r;
    float3 p = pivot + foliage_bend(rest, bent) + foliage_turbulence(rest, bent, lean.w);
    if (lean.z > 0.0) p += foliage_flutter(rest, lean.xy, float2(lean.z * color.r * color.g, lean.w));
    return p;
}
