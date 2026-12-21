// Blended surfaces, as the forward pass and the per-pixel glass pass light
// them. Alpha is how much of what is behind it the surface covers: where it
// covers nothing there is no surface, and everything it sends by itself and
// what it changes of the light from behind are weighted by it. Transmission
// turns what covers from a coat that hides what is behind it into glass: it
// diffuses nothing, reflects the evaluated surface's Fresnel and filters the
// rest. Its material's fixed IOR refracts the volume. The layers of its
// material lie over it as over an opaque base.
#ifndef MIRAI_GLASS_SLANG
#define MIRAI_GLASS_SLANG
#include "lighting.slang"

struct Glass {
    float3 position;
    float3 normal;     // shading normal, facing the viewer
    float3 view;       // towards the viewer
    float3 base_color;
    float alpha;
    float metallic;
    float roughness;
    float3 emission;
    float occlusion;
    float3 f0;
    float f90;
    Material_Layers layers;
};

// The surface where it covers, as the lights see it, with its layers: it
// diffuses, and lets through diffusely, what its transmission leaves. Its
// footprint is the pixel of the view there, so the maps of the shadows read
// it at the level or mip the opaque surfaces beside it read and draw.
Shading glass_shading(Material m, Glass g) {
    float diffused = 1.0 - m.transmission;
    Shading s = shading_make(g.position, g.normal, g.view, diffuse_reflectance(g.base_color, g.metallic) * diffused, g.f0, float3(g.f90), g.roughness);
    // Glass, a dielectric seen from outside, reflects as Fresnel says (Tessendorf eq. 61-62) for the index
    // its F0 is of. material_specular made F0 = color * ((n - 1) / (n + 1))^2 * factor and f90 = factor from
    // the index the surface evaluated (a program's specular IOR, relative to the coat where one covers), so
    // F0 / f90 of its largest channel gives that index back, n = (1 + r) / (1 - r) with r = sqrt(F0 / f90),
    // with the factor out of it (taken from F0 itself, it would reflect as a weaker glass, and grazing whole
    // whatever the factor). shading_fresnel scales R by F0 over the F0 of that index: by the factor and
    // color, so it grazes to f90 as Schlick does. Set before the layers: the diffuse transmission they let
    // through is what this reflectance leaves.
    float f0 = max(g.f0.r, max(g.f0.g, g.f0.b)) / max(g.f90, 1e-6);
    if (m.transmission > 0.0 && g.metallic <= 0.0 && g.f90 > 1e-6 && f0 > 1e-6 && f0 < 0.5) {
        float r = sqrt(f0);
        s.eta = (1.0 + r) / (1.0 - r);
    }
    shading_layers(s, g.layers, g.metallic);
    s.footprint = frame.footprint.x + frame.footprint.y * max(view_depth(g.position), 0.0);
    s.transmit *= mhalf(diffused);
    return s;
}

// What the surface lets through of the light that reaches it from behind
// where it covers: what its base does not reflect, by its color, under what
// its layers leave of it.
float3 glass_through(Material m, Glass g, Shading s) {
    return surface_through(m, g.base_color, environment_reflectance(s), shading_through(s));
}

// What the whole surface leaves of the light from behind, a solid as deep as
// its material says.
float3 glass_filter(Material m, Glass g) {
    float3 through = glass_through(m, g, glass_shading(m, g));
    return lerp(float3(1.0), material_solid(m) ? through * material_absorption(m, m.thickness) : through, saturate(g.alpha));
}

#ifdef MIRAI_RASTER_SLANG
Glass fragment_glass(Fragment f, float3 position) {
    Glass g;
    g.position = position;
    g.normal = f.normal;
    g.view = f.to_camera;
    g.base_color = clamp(f.values.base_color, 0.0, 1.0);
    g.alpha = f.values.alpha;
    g.metallic = f.values.metallic;
    g.roughness = f.values.roughness;
    g.emission = f.values.emission;
    g.occlusion = f.values.occlusion;
    g.f0 = f.values.f0;
    g.f90 = f.values.f90;
    g.layers = f.values.layers;
    return g;
}
#endif

// The parts of the light of a surface glass_light gives: the sun and the
// emission (GLASS_LIGHT_SUN), the local lights and those of extensions
// (GLASS_LIGHT_POINT), and the probe volume (GLASS_LIGHT_PROBES).
#define GLASS_LIGHT_SUN 1u
#define GLASS_LIGHT_POINT 2u
#define GLASS_LIGHT_PROBES 4u
#define GLASS_LIGHT_ALL 7u

// The light of the probe volume the surface `s` sends to the viewer where it
// covers, before its cover. A surface that shows less than `faint` of what is
// around does not read the probes for its specular lobes; their share comes
// in between that and twice as much, so no edge shows where the reflectance
// of a pane crosses it.
float3 glass_indirect(Glass g, Shading s, float faint, float covered, bool exterior) {
    float3 specular = specular_albedo(s) * covered;
    float shown = faint > 0.0 ? smoothstep(faint, 2.0 * faint, max(specular.r, max(specular.g, specular.b))) : 1.0;
    bool diffuse = max(s.diffuse.r, max(s.diffuse.g, s.diffuse.b)) > 0.0 || s.fuzz > 0.0;
    uint wants = (diffuse ? INDIRECT_DIFFUSE : 0u) | (shown > 0.0 ? INDIRECT_SPECULAR : 0u) | (s.coat > 0.0 && shown > 0.0 ? INDIRECT_COAT : 0u);
    Indirect light = indirect_lobes(g.position, g.normal, g.view, s, wants, g.occlusion, exterior);
    light.radiance *= shown;
    light.coat_radiance *= shown;
    return indirect_compose(s, light);
}

// Light the surface `s` (glass_shading) sends to the viewer by itself, where
// it covers: those of `parts` of its direct light, the probe volume for the
// indirect part (glass_indirect, with `faint`) and its emission.
// front: a surface is lit on its front alone, as one that does not transmit is. A pass that knows no surface
// of its glass transmits (glass_light.comp, MIRAI_GLASS_LIGHT_FRONT) compiles without the back: the same light,
// in fewer registers.
float3 glass_light(Glass g, Shading s, float faint, uint light_budget, bool front = false, bool exterior = false, uint parts = GLASS_LIGHT_ALL) {
    float covered = saturate(g.alpha);
    if (!(covered > 0.0)) return float3(0.0);
    uint which = ((parts & GLASS_LIGHT_SUN) != 0u ? LIGHTS_SUN : 0u) | ((parts & GLASS_LIGHT_POINT) != 0u ? LIGHTS_LOCAL | LIGHTS_EXTENSION : 0u);
    float3 emission = (parts & GLASS_LIGHT_SUN) != 0u ? g.emission : float3(0.0);
    if ((s.layers & MATERIAL_LAYER_UNLIT) != 0u) return emission * covered;
#ifdef MIRAI_GLASS_MAPPED
    // This pass lights only the front with the sun. The atlas always answers
    // it. Keep the four-tap filter even without a compiled shadow ray.
    float3 sun;
    if (direct_sun(s, 1.0, true, sun)) emission += sun * sun_shadow_seen(s.position, s.normal, true);
    return emission * covered;
#else
    float bias = view_bias(eye_distance(g.position));
    float3 color = float3(0.0);
    uint sides = shading_transmits(s) && !front ? 2u : 1u;
    // One direct_lighting call site in the loop so Slang does not inline it twice.
    [loop]
    for (uint side = 0u; side < sides; side++) {
        color += direct_lighting(side == 0u ? s : shading_back(s), bias, light_budget, side == 0u ? which : (which | LIGHTS_THROUGH));
    }
    if ((parts & GLASS_LIGHT_PROBES) != 0u) color += glass_indirect(g, s, faint, covered, exterior);
    return (color + emission) * covered;
#endif
}

// What a solid with a scatter color sends towards the eye from `path` of it
// along direction from origin, on top of what it lets through of what lies
// behind: the light around that reaches it inside, dimmed by the way through
// the solid down from its top, times the share it scatters of what it stops
// on that path. Each metre along the ray adds one metre of extinction to
// the eye and removes direction.y metres from the overhead path. The fog
// integrates direct light with shadows separately.
// top: the height of the top over the point when the caller knows it, as a
// flat top it entered through or found over the camera; below SOLID_TOP_UNKNOWN,
// the top of the box of the solid.
#define SOLID_TOP_UNKNOWN -1e29
float3 solid_scatter(Material m, uint instance, float3 origin, float3 direction, float path, float top) {
    float3 scatter = materials[m.row].volume.scatter;
    if (!any(scatter > 0.0) || !(path > 0.0 && m.attenuation_distance > 0.0)) return float3(0.0);
    if (!(top > SOLID_TOP_UNKNOWN)) top = instances[instance].bounds_max.y;
    float under = max(top - origin.y, 0.0);
    float3 loss = -log(clamp(m.attenuation_color, 1e-4, 1.0)) / m.attenuation_distance;
    float3 depth = loss * path;
    float3 optical = depth * (1.0 - clamp(direction.y, -1.0, 1.0));
    return scatter * (0.5 * sky_irradiance(float3(0.0, 1.0, 0.0))) * exp(-loss * under) * depth * mean_transmittance(optical);
}

#endif
