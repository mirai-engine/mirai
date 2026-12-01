// The light of a medium at a point, for the passes that light one (the fog
// plugin, the particles of vfx): of the sun through its maps and its glass, of
// the local lights of its cluster and of what is around. A medium takes light
// from every side: its phase function, not the cosine of a surface, says how
// much of it goes toward the eye. Of each light it takes the share media scatter
// (light_shares, frame.sun_shares). A pass binds what it reads with
// render.pass_light_bind.
#ifndef MIRAI_MEDIA_SLANG
#define MIRAI_MEDIA_SLANG
#include "light.slang"
#include "local_lights.slang"
#include "extension_lights.slang"

static const uint MEDIA_SHADOWS = 8u; // local lights of its cluster that cast shadows on a point

// Of the sun, what reaches a point of a medium `width` metres wide and goes on along eye_ray back to the eye.
float3 media_sun(float3 position, float3 eye_ray, float g, float width) {
    if (frame.sun_direction.w <= 0.5 || frame.sun_shares.y <= 0.0) return float3(0.0);
    float reaches = sun_reaches_medium(position, width);
    if (!(reaches > 0.0)) return float3(0.0);
    return sun_light(position) * sun_tinted(position) * (media_phase(dot(light.sun.xyz, eye_ray), g) * reaches * frame.sun_shares.y);
}
// Of the light around a point: of the sky, as much as the scene lets it through to it, and what surrounds the eye gives back of the rest.
float3 media_ambient(float3 position) {
    float open = sky_open(position, float3(0.0, 1.0, 0.0), length(position - frame.camera_position.xyz));
    return (sky_open_air() * open + around_gives(float3(0.0)) * (1.0 - open)) * frame.indirect;
}
// Of the local lights, and those of extensions. uv and depth: where the point is in the view.
float3 media_local(float3 position, float3 eye_ray, float g, float width, float2 uv, float depth) {
    Shading s = shading_medium(position, -eye_ray, g, width);
    float3 sum = local_lights_cluster(s, float3(0.0), light_cluster_of(uv, depth), MEDIA_SHADOWS);
#ifdef MIRAI_HOOK_LIGHTS
    sum += extension_lights_send(s);
#endif
    return sum;
}
#endif
