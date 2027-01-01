//! mirai surface MetaHuman_Hair_Cards
//! use opaque mask preview
//! parameter attribute_map {"kind":"texture"}
//! parameter tangent_map {"kind":"texture"}
//! parameter root_uv_seed {"kind":"texture"}
//! parameter depth_ao {"kind":"texture"}
//! parameter melanin {"default":0.281905,"min":0,"max":1}
//! parameter redness {"default":0.25,"min":0,"max":1}
//! parameter root_darkening {"default":0.24,"min":0,"max":1}
//! parameter variation {"default":0.18,"min":0,"max":1}
//! parameter shadow_strength {"default":0.5,"min":0,"max":1}
//! parameter coverage_scale {"default":1.0,"min":0,"max":8}
//! parameter coverage_power {"default":1.0,"min":0.01,"max":4}

// Use linear maps. Layout 2 takes CardsAtlas_Attribute and CardsAtlas_Tangent.
// For layout 3 leave attribute_map empty and bind TangentCoordU (or TangentStrandU),
// RootUVSeedCoverage and ColorXYDepthGroupID. Each layout has its own atlas UVs.
namespace MetaHuman_Hair_Cards {
struct Parameters {
    uint attribute_map, tangent_map, root_uv_seed, depth_ao;
    float melanin, redness, root_darkening, variation, shadow_strength;
    float coverage_scale, coverage_power;
};

Mirai_Surface evaluate(Mirai_Surface_Context ctx, Parameters p) {
    Mirai_Surface s = mirai_surface_standard(ctx);
    s.coat_weight = 0.0;
    Mirai_Dual2 uv = mirai_uv0(ctx);
    float2 jitter = 0.0;
#if !defined(MIRAI_MATERIAL_REFLECTION) && !defined(MIRAI_RASTER_SHADOW)
    jitter = frame.jitter.xy;
#endif
    Mirai_Dual2 tangent_uv = uv;
    Mirai_Dual2 sheet = uv;
    bool temporal = any(jitter != 0.0);
    if (temporal) {
        sheet.dx *= 0.25;
        sheet.dy *= 0.25;
        tangent_uv.dx *= 0.5;
        tangent_uv.dy *= 0.5;
    }
    float coverage, depth, seed;
    float root_v = 0.5;
    if (p.attribute_map != 0xffffffffu) {
        float3 attr = mirai_sample_texture(ctx, p.attribute_map, sheet).rgb;
        coverage = attr.r;
        depth = attr.g;
        seed = attr.b;
    } else {
        if (p.root_uv_seed == 0xffffffffu || p.depth_ao == 0xffffffffu) return s;
        float4 roots = mirai_sample_texture(ctx, p.root_uv_seed, sheet);
        coverage = roots.a;
        root_v = roots.g;
        seed = roots.b;
        depth = mirai_sample_texture(ctx, p.depth_ao, uv).b;
    }
    // The bank remaps coverage before filtering. Keep the sampled mask linear by default.
    float opacity = pow(saturate(p.coverage_scale * coverage), p.coverage_power);
    s.alpha = opacity;
    if (temporal) {
        // Rotate the threshold by the same Halton sequence as the temporal resolve.
        float2 pixel = floor(ctx.screen * ctx.screen_size);
        float threshold = frac(52.9829189 * frac(dot(pixel, float2(0.06711056, 0.00583715)))
                               + seed + jitter.x);
        s.alpha = opacity > threshold ? 1.0 : 0.0;
    }
    if (p.tangent_map == 0xffffffffu) return s;
    float4 strand = mirai_sample_texture(ctx, p.tangent_map, tangent_uv);
    // CoordU runs along a strand. Root V describes where the strand grows.
    float root = (1.0 - smoothstep(0.0, 0.85, strand.a)) * (0.75 + 0.5 * root_v);
    float noise = p.variation * (2.0 * seed - 1.0);
    // UE HairShadingCommon, undyed hair. The absorption fit uses beta = 0.3.
    float pigment = saturate(p.melanin * (1.0 + noise) + p.root_darkening * root);
    float3 extinction = lerp(float3(0.506, 0.841, 1.653),
                             float3(0.343, 0.733, 1.924), saturate(p.redness));
    float3 absorption = -log(max(0.0001, 1.0 - pigment)) * extinction;
    const float beta = 0.3;
    const float scale = 5.969 + beta * (-0.215 + beta * (2.532 + beta *
                        (-10.73 + beta * (5.574 + beta * 0.245))));
    s.base_color *= exp(-sqrt(absorption) * scale);
    // The vertex channel stores accessibility to the whole haircut, independently
    // of the atlas depth within this lock. Neither contains directional light.
    float access = saturate(ctx.vertex_color.r);
    float shadow = lerp(1.0, access, p.shadow_strength);
    s.occlusion *= shadow * (1.0 - p.shadow_strength * depth);
    s.base_color *= lerp(1.0, access, p.shadow_strength * 0.75) * (1.0 - 0.35 * p.shadow_strength * depth);
    s.metallic = 0.0;
    s.roughness = 0.36 + 0.16 * noise;
    s.specular_factor = 0.90 * shadow;
    float3 local = strand.rgb * 2.0 - 1.0;
    float3 bitangent = -ctx.tangent.w * cross(ctx.vertex_normal, ctx.tangent.xyz);
    float3 along = local.x * ctx.tangent.xyz + local.y * bitangent;
    float3 projected = along - s.normal * dot(along, s.normal);
    float len2 = dot(projected, projected);
    if (len2 > 1e-8) {
        float3 fiber = projected * rsqrt(len2);
        s.hair = true;
        s.hair_tangent = fiber;
        s.hair_scatter = 0.26;
        s.hair_backlit = 0.85;
        // GGX stretches across the strand. The hair BRDF takes the longitudinal axis.
        s.specular_anisotropy = 0.8;
        s.specular_tangent = normalize(cross(s.normal, fiber));
    }
    return s;
}
}
