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

// The lobes of indirect_lobes a blended surface has light for, and with
// `shown` its specular ones.
uint glass_wants(Shading s, bool shown) {
    bool diffuse = max(s.diffuse.r, max(s.diffuse.g, s.diffuse.b)) > 0.0 || s.fuzz > 0.0;
    return (diffuse ? INDIRECT_DIFFUSE : 0u) | (shown ? INDIRECT_SPECULAR : 0u) | (s.coat > 0.0 && shown ? INDIRECT_COAT : 0u);
}

// The light of the probe volume the surface `s` sends to the viewer where it
// covers, before its cover. A surface that shows less than `faint` of what is
// around does not read the probes for its specular lobes; their share comes
// in between that and twice as much, so no edge shows where the reflectance
// of a pane crosses it.
float3 glass_indirect(Glass g, Shading s, float faint, float covered) {
    float3 specular = specular_albedo(s) * covered;
    float shown = faint > 0.0 ? smoothstep(faint, 2.0 * faint, max(specular.r, max(specular.g, specular.b))) : 1.0;
    Indirect light = indirect_lobes(g.position, g.normal, g.view, s, glass_wants(s, shown > 0.0), g.occlusion, false);
    light.radiance *= shown;
    light.coat_radiance *= shown;
    return indirect_compose(s, light);
}

// One traversal call site for the two sides of a thin material.
float3 glass_direct(Shading s, uint light_budget, uint which, bool front) {
    float bias = view_bias(eye_distance(s.position));
    uint sides = shading_transmits(s) && !front ? 2u : 1u;
    float3 color = 0.0;
    [loop]
    for (uint side = 0u; side < sides; side++) {
        color += direct_lighting(side == 0u ? s : shading_back(s), bias, light_budget, side == 0u ? which : (which | LIGHTS_THROUGH));
    }
    return color;
}

// Forward overflow lights the whole surface.
float3 glass_light(Glass g, Shading s, float faint, uint light_budget) {
    float covered = saturate(g.alpha);
    if (!(covered > 0.0)) return float3(0.0);
    if ((s.layers & MATERIAL_LAYER_UNLIT) != 0u) return g.emission * covered;
    float3 color = glass_direct(s, light_budget, LIGHTS_SUN | LIGHTS_LOCAL | LIGHTS_EXTENSION, false);
    color += glass_indirect(g, s, faint, covered);
    return (color + g.emission) * covered;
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
float solid_top(uint instance, float top) { return top > SOLID_TOP_UNKNOWN ? top : instances[instance].bounds_max.y; }
// What a solid scatters of the light around: half of what the sky gives a
// surface facing up, once for all the stretches of a ray.
float3 solid_around() { return 0.5 * sky_irradiance(float3(0.0, 1.0, 0.0)); }
bool solid_scatters(Material m) { return any(materials[m.row].volume.scatter > 0.0) && m.attenuation_distance > 0.0; }
// around: solid_around; scatter, loss: 1/m of each colour; overhead: what the way down takes.
float3 solid_scattered(float3 around, float3 scatter, float3 loss, float3 overhead, float3 direction, float path) {
    float3 optical = loss * (path * (1.0 - clamp(direction.y, -1.0, 1.0)));
    return scatter * around * exp(-overhead) * path * mean_transmittance(optical);
}
float3 solid_loss(Material m) { return m.attenuation_distance > 0.0 ? -log(clamp(m.attenuation_color, 1e-4, 1.0)) / m.attenuation_distance : float3(0.0); }
float3 solid_scatter(Material m, uint instance, float3 around, float3 origin, float3 direction, float path, float top) {
    if (!solid_scatters(m) || !(path > 0.0)) return float3(0.0);
    float3 loss = solid_loss(m);
    return solid_scattered(around, materials[m.row].volume.scatter * loss, loss, loss * max(solid_top(instance, top) - origin.y, 0.0), direction, path);
}

// What the waters of the frame between two places along a ray send towards the first, as solid_way of
// their surface: what a surface that covers them has in front of it, or hides behind it.
float3 medium_scattered(float3 origin, float3 direction, float from, float to) {
    float3 sent = float3(0.0), through = float3(1.0);
    if (frame.media.counts.x == 0u) return sent;
    float3 around = solid_around();
    [loop]
    for (uint step = 0u; step <= MEDIA_STEPS && from < to; step++) {
        float end = to;
        bool left;
        int body = media_next(origin, direction, from, end, left);
        if (body >= 0) {
            float4 loss = frame.media.bodies[body].loss;
            Media_Water w = media_water(loss.rgb, loss.w);
            w.scatter = loss.rgb * frame.media.bodies[body].albedo.rgb;
            w = media_zoned(media_mapped_at(w, body, origin + direction * (0.5 * (from + end))), origin, direction, from, end);
            float depth = max(frame.media.bodies[body].surface.x - origin.y - direction.y * from, 0.0);
            sent += through * solid_scattered(around * w.light.y, w.scatter, w.loss, w.loss * depth, direction, end - from);
            through *= exp(-w.loss * (end - from));
        }
        from = end;
    }
    return sent;
}

// What `path` of a solid along a ray lets through of what lies behind it, and
// what it sends towards the eye. The sheet of a water takes its maps and the zones over it
// in a few stretches, each dimming what the ones past it send; a closed solid is of one matter. along: metres to where half of what it sends comes from.
struct Solid_Way { float3 through, sent; float along; };
// Halfway through the response of a path that loses `loss` (1/m, of what the eye weighs) on it and on the
// way down to it: it stays finite as the ray approaches the horizon.
float solid_along(float loss, float3 direction, float path) {
    float k = loss * max(1.0 - direction.y, 0.0);
    return k * path < 1e-3 ? 0.5 * path : -log(0.5 + 0.5 * exp(-k * path)) / max(k, 1e-12);
}
Solid_Way solid_way(Material m, uint instance, float3 origin, float3 direction, float path, float top) {
    Solid_Way way;
    bool varies = media_varies() && (meshes[instance_mesh(instances[instance])].flags & MESH_FLAG_CLOSED) == 0u;
    // The maps and the zones scatter in a water that by itself does not.
    float3 around = float3(0.0);
    if (path > 0.0 && (varies || solid_scatters(m))) around = solid_around();
    if (!varies) {
        way.through = material_absorption(m, path);
        way.sent = solid_scatter(m, instance, around, origin, direction, path, top);
        way.along = solid_along(-log(clamp(luminance(m.attenuation_color), 1e-4, 1.0)) / max(m.attenuation_distance, 1e-12), direction, path);
        return way;
    }
    way.through = float3(1.0);
    way.sent = float3(0.0);
    Media_Water own = media_water(solid_loss(m), 1.0);
    own.scatter = materials[m.row].volume.scatter * own.loss;
    top = solid_top(instance, top);
    // The body near the start: far along a ray to the sky or reflected into the deep, a lake has ended.
    int body = frame.media.band_texture.z != 0u ? media_body_at(origin + direction * min(0.5 * path, 1.0)) : MEDIA_AIR;
    // The stretches are as long as what the water takes there allows, whatever ends the path: what stands far
    // away shows the water the horizon beside it does. Between zones two are enough, each of the mean of its
    // water. The reads of a map follow the loss they find, from one at the start; in a clear one they span the map.
    bool mapped = media_mapped(body);
    float clearest = mapped ? 0.5 * float(MEDIA_MAP_READS * MEDIA_MAP_READS) * max(frame.media.bodies[body].map_place.z, frame.media.bodies[body].map_place.w) : 1e-6;
    float span = mapped ? 0.0 : 1.0 / max(luminance(own.loss), clearest);
    float weights = 0.0, start = 0.0;
    way.along = 0.0;
    uint last = mapped ? MEDIA_MAP_READS : 1u;
    [loop]
    for (uint k = 0u; k <= last && start < path; k++) {
        float next = min(start + span, path);
        Media_Water w = media_zoned(media_mapped_at(own, body, origin + direction * (0.5 * (start + next))), origin, direction, start, next);
        if (k == last) next = path;
        // As in an even water, the way down is through the water of here.
        float3 sent = way.through * solid_scattered(around * w.light.y, w.scatter, w.loss, w.loss * max(top - origin.y - direction.y * start, 0.0), direction, next - start);
        float loss = luminance(w.loss), weight = luminance(sent);
        way.sent += sent;
        way.along += weight * (start + solid_along(loss, direction, next - start));
        weights += weight;
        way.through *= exp(-w.loss * (next - start));
        start = next;
        span = mapped ? (float(k) + 0.5) / max(loss, clearest) : 2.0 * span;
    }
    way.along /= max(weights, 1e-12);
    return way;
}

#endif
