// Reconstruct direct samples and probe radiance in one walk of the lighting grid.
// Both use the same depth, side, receiving plane and nearest point.
#ifndef MIRAI_LIGHT_POINTS_SLANG
#define MIRAI_LIGHT_POINTS_SLANG

struct Light_Points {
    float2 local;  // open luminance and the part that reached it
    float sun;     // visibility, negative where the map must tell
    bool changed;
    Indirect around;
};

// The packed pairs of contact.comp, or in indirect_input the diffuse light
// of a custom pass with FRAME_FLAG_GI_GIVEN.
[[vk::binding(CONTACT_SLOT, 0)]] Texture2D<float4> indirect_input : register(MIRAI_REGISTER(t, CONTACT_SLOT), space0);
[[vk::binding(CONTACT_BACK_SLOT, 0)]] Texture2D<float4> back_input : register(MIRAI_REGISTER(t, CONTACT_BACK_SLOT), space0);

Indirect contact_point(int2 q, bool layered) {
    float2 around = indirect_input.Load(int3(q, 0)).xy;
    Indirect light = indirect_make(light_unpack(around.x), light_unpack(around.y), 0.0);
    light.coat_radiance = float3(0.0);
    if (layered) {
        float2 behind = back_input.Load(int3(q, 0)).xy;
        light.back_irradiance = light_unpack(behind.x);
        light.coat_radiance = light_unpack(behind.y);
    }
    return light;
}

// Points are at q * scale, not the middle of the pixels they stand for.
// Even the other neighbours of such a pixel can mark a change and supply a
// missing sun sample. At full resolution contact takes its own point whole.
// plane: the normal of the triangle. That of the mesh or of its bumps leaves
// out the points beside the pixel along the surface.
Light_Points light_points(int2 p, float3 position, Gbuffer_Pixel g, float3 plane, float depth, int scale, bool gathered) {
    Light_Points light = (Light_Points)0;
    bool sampled_local = !MIRAI_VIS_UNSAMPLED && params.sampled != 0u;
    // A mapped bin can skip sun samples while a neighbouring thin sheet still
    // contributes a moving occluder's temporal mark.
    bool marks = params.sampled != 0u && params.marks != 0u && frame.moved.x != 0u;
    bool mapped = sun_mapped();
    bool sample_sun = params.sampled != 0u && (!mapped || direct_thin(g.layers.bits)) &&
        frame.sun_direction.w > 0.5 && frame.sun_direction.w < SUN_UNSHADOWED;
    bool read_points = sampled_local || sample_sun || marks;
    if (!sample_sun) light.sun = -1.0;
    // The receiving pixel decides. A coated pixel uses the second pair
    // even at points without a coat. A view with neither lobe binds a dummy.
    bool layered = (g.layers.bits & (MATERIAL_LAYER_COAT | MATERIAL_LAYER_DIFFUSE_TRANSMISSION)) != 0u;
    bool interpolate = gathered && scale > 1;
    if (!read_points && !interpolate) {
        if (gathered) light.around = contact_point(p, layered);
        return light;
    }
    int2 points = direct_points(scale);
    float4 normal = float4(plane, frame.footprint.x + frame.footprint.y * depth_distance(depth));
    float2 at = float2(p) / float(scale);
    int2 low = int2(floor(at));
    float2 f = at - float2(low);
    int2 nearest = int2(-1);
    float weight = 0.0, best = -1.0;
    float nearest_sun = -1.0, sun_weight = 0.0, best_sun = -1.0;
    [loop]
    for (uint i = 0u; i < 4u; i++) {
        int2 o = int2(int(i & 1u), int(i >> 1u));
        int2 q = min(low + o, points - 1);
        int2 source = q * scale;
        float tap_depth = opaque_depth_at(g_depth, source);
        if (depth_empty(tap_depth)) continue;
        // Across a nested opening only when there is no point on this side.
        if (!depth_same_side(tap_depth, depth)) {
            if (best < 0.0) nearest = q;
            continue;
        }
        float w = (o.x != 0 ? f.x : 1.0 - f.x) * (o.y != 0 ? f.y : 1.0 - f.y) + 1e-4;
        if (w > best) {
            best = w;
            nearest = q;
        }
        float2 local = float2(0.0);
        float held = -1.0;
        if (read_points) {
            float4 texel = points_in.Load(int3(q, 0));
            light.changed = light.changed || texel.z > 0.0;
            if (sampled_local) local = texel.xw;
            if (sample_sun) held = texel.y;
        }
        if (sample_sun) {
            if (held >= 0.0 && w > best_sun) {
                best_sun = w;
                nearest_sun = held;
            }
        }
        float2 uv = (float2(source) + 0.5) * frame.inv_resolution;
        // Direct shading binds the camera that owns this bin.
        float3 tap = position_from_depth(uv, depth_distance(tap_depth));
        // The receiving plane rejects unrelated depths without another surface resolve.
        if (!direct_plane(position, normal, tap, float(scale))) continue;
        weight += w;
        light.local += local * w;
        if (held >= 0.0) {
            light.sun += held * w;
            sun_weight += w;
        }
        if (interpolate) {
            Indirect point = contact_point(q, layered);
            light.around.irradiance += point.irradiance * w;
            light.around.radiance += point.radiance * w;
            light.around.back_irradiance += point.back_irradiance * w;
            light.around.coat_radiance += point.coat_radiance * w;
        }
    }
    if (sampled_local) {
        if (weight > 0.0) light.local /= weight;
        else if (nearest.x >= 0) {
            light.local = points_in.Load(int3(nearest, 0)).xw;
        }
    }
    if (sample_sun) {
        light.sun = sun_weight > 0.0 ? light.sun / sun_weight
            : (mapped ? -1.0 : nearest_sun);
    }
    if (interpolate && weight > 0.0) {
        light.around.irradiance /= weight;
        light.around.radiance /= weight;
        light.around.back_irradiance /= weight;
        light.around.coat_radiance /= weight;
    } else if (gathered && (!interpolate || nearest.x >= 0)) {
        light.around = contact_point(interpolate ? nearest : p, layered);
    }
    return light;
}
#endif
