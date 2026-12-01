// The lights extensions add to the places of a view (`//! mirai hook lights`), without shadow.
#ifndef MIRAI_EXTENSION_LIGHTS_SLANG
#define MIRAI_EXTENSION_LIGHTS_SLANG
#ifdef MIRAI_HOOK_LIGHTS
#include "local_light.slang"

// A light as a place sees it, in render units; with a range of 0 a sun, the
// direction towards it in place of its position and its irradiance as its
// intensity. share: what of it the extension lets reach the place.
struct Extension_Light {
    Light light;
    float share;
};
#include <extension_hooks.slang>

float3 extension_lights_send(Shading s) {
    float3 sum = float3(0.0);
    uint count = mirai_extension_light_count();
    for (uint i = 0u; i < count; i++) {
        Extension_Light e;
        if (!mirai_extension_light(i, s.position, s.normal, e)) continue;
        if (e.light.position_range.w <= 0.0) {
            float3 direction = e.light.position_range.xyz;
            sum += shading_response(s, direction) * e.light.color_intensity.rgb * (e.light.color_intensity.w * (s.medium ? 1.0 : saturate(dot(s.normal, direction))) * e.share);
        } else {
            float3 diffuse, specular;
            light_lobes(e.light, s, diffuse, specular);
            sum += (diffuse + specular) * e.share;
        }
    }
    return sum;
}
#endif
#endif
