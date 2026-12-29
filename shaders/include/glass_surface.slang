// What layer.frag shows of a solid: the view that leaves it, the way of the
// view across a closed one, and the sun on its surface.
#ifndef MIRAI_GLASS_SURFACE_SLANG
#define MIRAI_GLASS_SURFACE_SLANG
#include "glass_pass.slang"
#include "direct_samples.slang"

// The view that leaves a solid through its inside face: `way` through the
// solid along the reflection, and the light `around` that comes back by it.
// Resolve the two sides of the critical angle over a pixel. Fresnel is
// continuous at the critical angle but its slope there is unbounded.
float3 glass_leave(int2 p, float2 uv, float depth, Glass g, Material m, Solid_Way way, float3 around) {
    float covered = saturate(g.alpha);
    float3 face = (1.0 - covered) * scene.Load(int3(p, 0)).rgb + covered * g.emission;
    if (!(covered > 0.0)) return face;
    float cosine = saturate(dot(g.view, g.normal));
    float eta = 1.0 / max(m.ior, 1e-3);
    float critical = sqrt(saturate(1.0 - eta * eta));
    float width = 0.5 * (frame.footprint.y + g.roughness * g.roughness);
    float reflection = fresnel_dielectric(cosine, eta);
    if (abs(cosine - critical) < width && critical > 0.0) {
        float share = saturate(0.5 + (cosine - critical) / (2.0 * width));
        cosine = min(1.0, 0.5 * (critical + cosine + width));
        reflection = lerp(1.0, fresnel_dielectric(cosine, eta), share);
    }
    if (reflection < 1.0) {
        float3 tangent = -g.view + dot(g.view, g.normal) * g.normal;
        float3 outside = tangent * m.ior - g.normal * sqrt(saturate(1.0 - m.ior * m.ior * (1.0 - cosine * cosine)));
        face += covered * scene_refracted(g.position, normalize(outside), depth, g.roughness, uv)
            * surface_exit(m, g.base_color, reflection);
    }
    float3 inside = around * way.through + way.sent;
    return face + covered * inside * reflection;
}

// The thickness of a solid that is a pane seen through one of its large
// faces, and the direction across it that leaves that face: its mesh lies on
// the two faces of its box across the axis that is thinner than a fifth of
// the others. 0 for any other solid.
float pane_thickness(uint instance, float3 normal, out float3 across) {
    Instance inst = instances[instance];
    Mesh mesh = meshes[instance_mesh(inst)];
    float3 half_size = 0.5 * (mesh.bounds_max.xyz - mesh.bounds_min.xyz);
    float thickness = FLT_MAX, sides = FLT_MAX;
    uint thin = 0u;
    across = 0.0;
    [ForceUnroll]
    for (uint i = 0u; i < 3u; i++) {
        float3 axis = float3(inst.world[0][i], inst.world[1][i], inst.world[2][i]);
        float scale = length(axis);
        float extent = 2.0 * half_size[i] * scale;
        sides = min(sides, max(thickness, extent));
        if (extent < thickness) {
            thickness = extent;
            thin = i;
            across = scale > 0.0 ? axis / scale : float3(0.0);
        }
    }
    if (dot(across, normal) < 0.0) across = -across;
    bool slab = ((mesh.slab_axes >> thin) & 1u) != 0u;
    return slab && thickness <= 0.2 * sides && dot(across, normal) >= 0.98 ? thickness : 0.0;
}

// The way of the view across a closed solid: a slab as thick as its pane, or
// else as its material says, under the face it entered, no farther than the
// box of the instance. It leaves by the parallel face, in its original
// direction; a face that would reflect it inside keeps the entry bend.
float solid_exit(Material m, Glass g, uint instance, inout float3 direction, out float3 exit) {
    float3 across;
    float pane = pane_thickness(instance, g.normal, across);
    if (!(pane > 0.0)) { pane = m.thickness; across = g.normal; }
    Instance inst = instances[instance];
    float path = min(pane / max(dot(direction, -across), 1e-3),
                     glass_box_exit(g.position, direction, inst.bounds_min.xyz, inst.bounds_max.xyz));
    exit = g.position + direction * path;
    float3 outside = refract(direction, across, m.ior);
    if (dot(outside, outside) > 0.0) direction = outside;
    return path;
}

// Keep the local light tree out of the pixel bindings. The atlas answers
// every mapped front. Thin backs can recover light across other thin faces.
float3 glass_sun(Shading s) {
    float3 light = 0.0;
    uint sides = !MIRAI_GLASS_LIGHT_FRONT && SHADOW_RAYS && shading_transmits(s) ? 2u : 1u;
    [loop]
    for (uint side = 0u; side < sides; side++) {
        bool thin = side != 0u;
        Shading face = thin ? shading_back(s) : s;
        float3 sun;
        if (!direct_sun(face, 1.0, true, sun)) continue;
        float mapped = sun_shadow_seen(face.position, face.normal, true);
        float3 visible = mapped;
#ifndef MIRAI_NO_SHADOW_RAYS
        if (mapped < (thin ? 1.0 : 0.0)) {
            float3 origin = offset_origin(face.position, face.normal, view_bias(eye_distance(face.position)));
            float3 dir = frame.sun_direction.xyz;
            uint crossed;
            visible = trace_shadow(origin, dir, sun_reach(origin, dir), true, thin, face.diffuse, crossed);
            if (mapped >= 0.0) visible = mapped + (1.0 - mapped) * (crossed != 0u ? visible : 0.0);
        }
#endif
        light += sun * visible;
    }
    return light;
}
#endif
