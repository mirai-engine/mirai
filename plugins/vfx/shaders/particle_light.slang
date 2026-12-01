// The light of what a particle draws over the lit image of a view, at a vertex
// of it (render.pass_light_bind).
#ifndef MIRAI_PARTICLE_LIGHT_SLANG
#define MIRAI_PARTICLE_LIGHT_SLANG
#include "media.slang"

static const float PARTICLE_SUN = 0.8;       // of the sun on a puff, what it sends toward the eye
static const uint PARTICLE_SHADOWS = 4u;     // local lights of its cluster that cast shadows on it

// What the color of a particle `across` metres wide is multiplied by at a place
// of it: the sun, the local lights and what is around, or of one that takes the
// sun by its normal (particle_shaded) the rest, and in w what of the sun reaches
// it; of an unlit one, a luminance in nits, or what the exposed image shows.
float4 particle_light(uint slot, float3 at, float across) {
    uint flags = particle_emitters[slot].range.w;
    if ((flags & PARTICLE_FLAG_LIT) == 0u) return float4(emission_render_units(float3(1.0), (flags & PARTICLE_FLAG_RELATIVE) != 0u), 0.0);
    float4 clip = view_clip(at);
    float depth = view_depth(at);
    float2 uv = saturate(clip.xy / max(clip.w, 1e-4) * float2(0.5, -0.5) + 0.5);
    Shading s = shading_diffuse(at, float3(0.0), float3(1.0));
    float3 sum = media_ambient(at) + local_lights_cluster(s, float3(0.0), light_cluster_of(uv, depth), PARTICLE_SHADOWS);
#ifdef MIRAI_HOOK_LIGHTS
    sum += extension_lights_send(s);
#endif
    float3 sun = float3(0.0);
    if (frame.sun_direction.w > 0.5) {
        float reaches = sun_reaches_medium(at, max(across, view_width(depth)));
        if (reaches > 0.0) sun = sun_tinted(at) * reaches;
    }
    if (particle_shaded(slot)) return float4(sum, luminance(sun));
    return float4(sum + sun_light(at) * sun * PARTICLE_SUN, 0.0);
}
#endif
