// What a pixel gets from its points. direct_filter.comp uses the direct part,
// composite.comp the contact part, and the shade variant reconstructs both in
// one walk. The depth, side, surface, weight and nearest point are shared.
#ifndef MIRAI_LIGHT_POINTS_SLANG
#define MIRAI_LIGHT_POINTS_SLANG

struct Light_Points {
#ifdef MIRAI_FILTER_DIRECT
    float4 local;  // open light over reflectance, alpha the part that reached it
    float sun;     // visibility, negative where the map must tell
    bool changed;
#endif
#ifdef CONTACT_SLOT
    Indirect around;
#endif
};

#ifdef CONTACT_SLOT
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
#endif

// Points are at q * scale, not the middle of the pixels they stand for.
// Even the other neighbours of such a pixel can mark a change and supply a
// missing sun sample. At full resolution contact takes its own point whole.
Light_Points light_points(int2 p, float3 position, Gbuffer_Pixel g, float depth, int scale, bool gathered) {
    Light_Points light = (Light_Points)0;
#ifdef CONTACT_SLOT
    // The receiving pixel decides. A coated pixel uses the second pair
    // even at points without a coat. A view with neither lobe binds a dummy.
    bool layered = (g.layers.bits & (MATERIAL_LAYER_COAT | MATERIAL_LAYER_DIFFUSE_TRANSMISSION)) != 0u;
    bool interpolate = gathered && scale > 1;
#ifndef MIRAI_FILTER_DIRECT
    if (!interpolate) {
        if (gathered) light.around = contact_point(p, layered);
        return light;
    }
#endif
#endif
    int2 points = direct_points(scale);
    float4 normal = float4(g.normal, frame.footprint.x + frame.footprint.y * depth_distance(depth));
    float2 at = float2(p) / float(scale);
    int2 low = int2(floor(at));
    float2 f = at - float2(low);
    int2 nearest = int2(-1);
    float weight = 0.0, best = -1.0;
#ifdef MIRAI_FILTER_DIRECT
    float nearest_sun = -1.0, sun_weight = 0.0, best_sun = -1.0;
#endif
    [unroll]
    for (uint i = 0u; i < 4u; i++) {
        int2 o = int2(int(i & 1u), int(i >> 1u));
        int2 q = min(low + o, points - 1);
        int2 source = q * scale;
        float tap_depth = g_depth.Load(int3(source, 0)).r;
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
#ifdef MIRAI_FILTER_DIRECT
        float4 texel = points_in.Load(int3(q, 0));
        light.changed = light.changed || texel.a >= 1.5;
        if (texel.a >= 1.5) texel.a -= 2.0;
        float held = sun_points.Load(int3(q, 0)).r;
        if (held >= 0.0 && w > best_sun) {
            best_sun = w;
            nearest_sun = held;
        }
#endif
        Pixel tap = pixel_at(source, (float2(source) + 0.5) * frame.inv_resolution, tap_depth);
        if (!direct_surface(position, normal, tap.position, gbuffer_normal(source), float(scale))) continue;
        weight += w;
#ifdef MIRAI_FILTER_DIRECT
        light.local += texel * w;
        if (held >= 0.0) {
            light.sun += held * w;
            sun_weight += w;
        }
#endif
#ifdef CONTACT_SLOT
        if (interpolate) {
            Indirect point = contact_point(q, layered);
            light.around.irradiance += point.irradiance * w;
            light.around.radiance += point.radiance * w;
            light.around.back_irradiance += point.back_irradiance * w;
            light.around.coat_radiance += point.coat_radiance * w;
        }
#endif
    }
#ifdef MIRAI_FILTER_DIRECT
    if (weight > 0.0) light.local /= weight;
    else if (nearest.x >= 0) {
        light.local = points_in.Load(int3(nearest, 0));
        if (light.local.a >= 1.5) light.local.a -= 2.0;
    }
    light.sun = sun_weight > 0.0 ? light.sun / sun_weight
        : (sun_map_covers(depth_nested(depth)) ? -1.0 : nearest_sun);
#endif
#ifdef CONTACT_SLOT
    if (interpolate && weight > 0.0) {
        light.around.irradiance /= weight;
        light.around.radiance /= weight;
        light.around.back_irradiance /= weight;
        light.around.coat_radiance /= weight;
    } else if (gathered && (!interpolate || nearest.x >= 0)) {
        light.around = contact_point(interpolate ? nearest : p, layered);
    }
#endif
    return light;
}
#endif
