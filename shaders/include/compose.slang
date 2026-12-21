// Opaque composition shared by the separate pass and the shade variant of
// direct_filter.comp. light_points.slang binds the two contact textures.
#ifndef MIRAI_COMPOSE_SLANG
#define MIRAI_COMPOSE_SLANG
#include "grid.slang"
#include "aerial.slang"
#include "probe_light.slang"
#include "light_points.slang"

float3 compose_background(int2 p, float2 uv) {
    float3 direction = view_direction(uv);
    uint view = pixel_view(p);
#ifdef MIRAI_NESTED_VIEWS
    if (view != 0u) direction = transform_vector(frame.nested[view - 1u].to_world, direction);
#endif
    // The editor's reference grid goes behind transparency.
    float3 sky = sky_shown(direction);
    return view == 0u ? ground_grid_background(sky, uv) : sky;
}

// Contact has every lobe. Without it read the probe volume once here, or the
// sky where there is no volume. The probe inspection asks for diffuse alone.
Indirect compose_indirect(int2 p, float depth, Gbuffer_Pixel g, Shading s, bool gathered, Indirect around, bool probes) {
    if (gathered) {
        around.occlusion = g.occlusion;
        if (s.coat <= 0.0) around.coat_radiance = float3(0.0);
        return around;
    }
    bool given = !probes && (frame.flags & (FRAME_FLAG_GI | FRAME_FLAG_GI_GIVEN)) == (FRAME_FLAG_GI | FRAME_FLAG_GI_GIVEN);
    uint wants = probes ? INDIRECT_DIFFUSE | INDIRECT_NO_BACK
        : (s.coat > 0.0 ? INDIRECT_COAT : 0u) | INDIRECT_SPECULAR | (given ? 0u : INDIRECT_DIFFUSE);
    Indirect light = indirect_lobes(s.position - pixel_rest(p, depth), s.normal, s.view, s, wants, g.occlusion);
    if (given) light.irradiance = indirect_input.Load(int3(p, 0)).rgb * frame.indirect;
    return light;
}

float3 compose_surface(float2 uv, Pixel pixel, Gbuffer_Pixel g, Shading s, float3 direct, Indirect light, out Air_Between air) {
    float3 color = finite_or_zero(direct + indirect_compose(s, light) + g.emission);
    air = air_between(uv, pixel.distance);
    return color * air.kept + air.sent;
}
#endif
