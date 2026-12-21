#include "native.slang"
// What one layer of glass lets through of the scene behind it, over the light
// of the layer that glass_light.comp left, once per pixel whatever the number
// of surfaces drawn there, using a screen-space scene read. A sheet shows the scene where it is,
// moved aside by its ripples (sheet_through); a solid bends the view where it
// enters, takes it across a slab of itself and shows the scene where the view
// that leaves it meets it on screen (glass_pass.slang). It reads the scene from a copy
// made by a first dispatch of this pass (params.snapshot) and writes over the
// pixels of the layer alone.
// A back face of the enclosing solid is an exit, even through another pane.
// The air between the eye and the layer (aerial.slang) keeps a share of the
// light of the layer and sends its own where the layer hides what is behind:
// the scene behind already holds the air in front of the layer.
#include "glass_pass.slang"
#include "aerial.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1
[[vk::binding(SLOT_GLASS_DEPTH, 0)]] Texture2D<float4> deeper_depth : register(MIRAI_REGISTER(t, SLOT_GLASS_DEPTH), space0);

// The thickness of a solid that is a pane seen through one of its large
// faces, and the direction across it that leaves that face: its mesh lies on
// the two faces of its box across the axis that is thinner than a fifth of
// the others. 0 for any other solid.
float pane_thickness(uint instance, float3 normal, out float3 across) {
    Instance inst = instances[instance];
    Mesh mesh = meshes[instance_mesh(inst)];
    float3 half_size = 0.5 * (mesh.bounds_max.xyz - mesh.bounds_min.xyz);
    float3 extent;
    float3 axes[3];
    for (int i = 0; i < 3; i++) {
        float3 axis = float3(inst.world[0][i], inst.world[1][i], inst.world[2][i]);
        float scale = length(axis);
        extent[i] = 2.0 * half_size[i] * scale;
        axes[i] = scale > 0.0 ? axis / scale : float3(0.0);
    }
    int thin = extent.x <= extent.y ? (extent.x <= extent.z ? 0 : 2) : (extent.y <= extent.z ? 1 : 2);
    float sides = min(extent[(thin + 1) % 3], extent[(thin + 2) % 3]);
    across = dot(axes[thin], normal) < 0.0 ? -axes[thin] : axes[thin];
    bool slab = ((mesh.slab_axes >> uint(thin)) & 1u) != 0u;
    return slab && extent[thin] <= 0.2 * sides && dot(across, normal) >= 0.98 ? extent[thin] : 0.0;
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

// Resolve the two sides of the critical angle over a pixel. Fresnel is
// continuous at the critical angle but its slope there is unbounded.
float3 glass_leave(int2 p, float2 uv, float depth, Glass g, Material m, uint instance) {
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
            * surface_through(m, g.base_color, float3(reflection));
    }
    float3 transmission = material_absorption(m, params.max_distance);
    float3 around = float3(0.0);
    if (any(transmission != 0.0)) {
        Shading s = glass_shading(m, g);
        around = indirect_lobes(g.position, g.normal, g.view, s, INDIRECT_SPECULAR, g.occlusion).radiance;
    }
    float3 back = reflect(-g.view, g.normal);
    float3 inside = around * transmission
        + solid_scatter(m, instance, g.position, back, params.max_distance, params.medium_top);
    return face + covered * inside * reflection;
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 dispatch_id : SV_DispatchThreadID) {
    int2 p = int2(dispatch_id.xy);
    if (any(p >= int2(frame.resolution))) return;
    float depth = layer_depth.Load(int3(p, 0)).r;
    float2 uv = (float2(p) + 0.5) * frame.inv_resolution;
    // Attenuate the scene behind a cabin window before the window bends it.
    // Alpha tells glass_levels.comp where the layer stands in front of it.
    if (params.snapshot != 0u) {
        // With effects behind a window, integrate the background in place
        // before they blend. Only the subsequent copy writes coverage.
        bool background = params.snapshot == 2u;
        float4 input = background ? out_color[p] : scene.Load(int3(p, 0));
        float3 color = input.rgb;
        float coverage = depth > 0.0 ? 1.0 : 0.0;
        if (background && depth <= 0.0) return;
        if (params.snapshot != 3u && depth > 0.0 && (params.wet_blend != 0u || params.medium != 0u)) {
            uint2 ids = layer_ids.Load(int3(p, 0));
            float4 surface = layer_normal.Load(int3(p, 0));
            uint bits = gbuffer_bits_unpack(surface);
            if (params.wet_blend != 0u && (bits & (GBUFFER_GLASS_SHEET | GBUFFER_GLASS_EXIT)) == GBUFFER_GLASS_SHEET) {
                if (background) {
                    Material m = material_row(ids.x, material_values_of(ids.y));
                    float behind = opaque_depth(uv);
                    float path = max(behind - depth, 0.0) * length(view_ray(uv));
                    color = sheet_filtered(m, surface.z, uv, behind, color, path, material_absorption(m, path));
                    wet_effect[p] = float4(finite_or_zero(color), 0.0);
                    coverage = 0.0;
                } else {
                    // Subtract exactly the filtered background seen by the blend unit.
                    // The raw scene stays in the copy for displaced samples.
                    float opacity = saturate(input.a);
                    float3 stored = wet_effect[p].rgb;
                    wet_effect[p] = float4(color - stored * (1.0 - opacity), opacity);
                    return;
                }
            } else if (!background && params.wet_blend != 0u) {
                // A tap on the same mesh can land on an exit or a thin texel.
                wet_effect[p] = 0.0;
            } else if (params.medium != 0u && ids.y + 1u != params.medium
                && (meshes[instance_mesh(instances[params.medium - 1u])].flags & MESH_FLAG_CLOSED) == 0u) {
                float to = params.deeper != 0u ? deeper_depth.Load(int3(p, 0)).r : 0.0;
                color = solid_segment(p, uv, color, depth, to, false);
            } else if (background) return;
        }
        out_color[p] = float4(finite_or_zero(color), coverage);
        return;
    }
    if (depth <= 0.0) return;
    float4 normal = layer_normal.Load(int3(p, 0));
    uint2 ids = layer_ids.Load(int3(p, 0));
    Material m = material_row(ids.x, material_values_of(ids.y));
    if (glass_composed_here(m)) return;
    Glass g = glass_of(p, uv, depth, layer_albedo.Load(int3(p, 0)), normal, layer_emission.Load(int3(p, 0)));
    if ((gbuffer_bits_unpack(normal) & GBUFFER_GLASS_EXIT) != 0u) {
        glass_coverage(p, saturate(g.alpha));
        out_color[p] = float4(finite_or_zero(glass_leave(p, uv, depth, g, m, ids.y)), 1.0);
        return;
    }
    Air_Between air = air_between(uv, length(g.position - frame.camera_position.xyz));
    // Where the layer does not cover, the scene behind shows as it is.
    float covered = saturate(g.alpha);
    float3 own = out_color[p].rgb;
    bool sheet = (gbuffer_bits_unpack(normal) & GBUFFER_GLASS_SHEET) != 0u;
    float3 behind = scene.Load(int3(p, 0)).rgb;
    if (sheet && params.wet_blend != 0u && covered < 1.0) {
        float4 effect = wet_effect[p];
        behind = max(0.0, behind * (1.0 - effect.a) + effect.rgb);
    }
    behind *= 1.0 - covered;
    if (!(covered > 0.0)) { out_color[p] = float4(finite_or_zero(own * air.kept + behind), 1.0); return; }
    float3 through = covered * glass_through(m, g, glass_shading(m, g));
    if (!material_solid(m)) {
        float3 passed = (1.0 - covered) + through;
        glass_coverage(p, 1.0 - luminance(saturate(passed)));
        float3 color = own * air.kept + behind + scene_through(uv, depth, m.transmission > 0.0 ? g.roughness : 0.0, scene.Load(int3(p, 0)).rgb, opaque_depth(uv)) * through + saturate(1.0 - passed) * air.sent;
        out_color[p] = float4(finite_or_zero(color), 1.0);
        return;
    }
    // What the solid absorbed of the scene on the way and scattered towards the eye on it.
    float3 direction = refract(-g.view, g.normal, 1.0 / m.ior);
    float3 radiance;
    float path;
    float3 absorbed;
    if (sheet) {
        Sheet_Seen seen = sheet_through(m, g, uv, ids.y, params.wet_blend != 0u);
        absorbed = seen.absorbed;
        radiance = seen.radiance;
        path = seen.travelled;
        direction = seen.direction;
    } else {
        float3 exit;
        float3 outside = direction;
        path = solid_exit(m, g, ids.y, outside, exit);
        absorbed = material_absorption(m, path);
        radiance = scene_refracted(exit, outside, depth, g.roughness, uv) * absorbed;
    }
    // Through a top that faces up the view entered at the height of the top.
    float3 scattered = solid_scatter(m, ids.y, g.position, direction, path, g.normal.y > 0.7 ? g.position.y : SOLID_TOP_UNKNOWN);
    float3 passed = (1.0 - covered) + absorbed * through;
    glass_coverage(p, 1.0 - luminance(saturate(passed)), sheet && covered >= 0.5);
    float3 color = (own + scattered * through) * air.kept + behind + radiance * through + saturate(1.0 - passed) * air.sent;
    out_color[p] = float4(finite_or_zero(color), 1.0);
}
