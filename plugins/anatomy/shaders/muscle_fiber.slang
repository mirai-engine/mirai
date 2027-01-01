//! mirai surface Muscle_Fiber
//! use opaque
//! parameter activation {"default":0,"min":0,"max":1}
//! parameter tendon_origin {"default":0.10,"min":0,"max":0.4}
//! parameter tendon_insertion {"default":0.18,"min":0,"max":0.4}
//! parameter striation_freq {"default":34,"min":1,"max":128}
//! parameter striation_strength {"default":0.86,"min":0,"max":1}
//! parameter belly_color {"default":[0.3490,0.0291,0.012],"min":0,"max":1,"color":true}
//! parameter active_color {"default":[0.86,0.045,0.018],"min":0,"max":1,"color":true}
//! parameter tendon_color {"default":[0.5036,0.4658,0.4129],"min":0,"max":1,"color":true}
//! parameter emissive_boost {"default":0.06,"min":0,"max":4}
//! parameter heatmap_mode {"default":1,"min":0,"max":1}
//! parameter fitness_mode {"default":0,"min":0,"max":1}

//! parameter tendon_mask {"kind":"texture"}
//! parameter fiber_bc {"kind":"texture"}
//! parameter fiber_normal {"kind":"texture"}

namespace Muscle_Fiber {
struct Parameters {
    float activation, tendon_origin, tendon_insertion, striation_freq;
    float striation_strength;
    float3 belly_color, active_color, tendon_color;
    float emissive_boost, heatmap_mode, fitness_mode;
    uint tendon_mask, fiber_bc, fiber_normal;
};

Mirai_Surface evaluate(Mirai_Surface_Context ctx, Parameters p) {
    Mirai_Surface s = mirai_surface_standard(ctx);
    Mirai_Dual2 uv = mirai_uv0(ctx);
    // Emil upper body (r~0.5) uses Epic's 4K tendon mask + tiled T_Emil_Fiber_BC/N;
    // Emil lower body (r~0.28) uses longitudinal tendon alpha in vertex_color.a + T_Emil_Fiber_BC/N;
    // procedural strands use r~1.0 or legacy r<0.20.
    bool emil_upper = ctx.vertex_color.r > 0.45 && ctx.vertex_color.r < 0.55;
    bool emil_lower = ctx.vertex_color.r > 0.20 && ctx.vertex_color.r < 0.35;
    float v = saturate(ctx.uv0.y);
    float belly = smoothstep(-0.032, 0.032, v - p.tendon_origin)
                * smoothstep(-0.032, 0.032, 1.0 - v - p.tendon_insertion);
    if (emil_upper) {
        // vertex_color.a modulates the Epic tendon mask (1.0 in anatomical mode; narrow spine V in Fitness mode).
        float tmask = saturate(mirai_sample_texture(ctx, p.tendon_mask, uv).r) * saturate(ctx.vertex_color.a);
        belly = 1.0 - tmask;
        p.activation = max(p.activation, saturate(ctx.vertex_color.b));
    } else if (emil_lower) {
        belly = saturate(ctx.vertex_color.a);
        p.activation = max(p.activation, saturate(ctx.vertex_color.b));
    } else if (ctx.vertex_color.r < 0.20) {
        belly = saturate(ctx.vertex_color.a);
        if (ctx.vertex_color.g < 0.5) p.activation = ctx.vertex_color.b;
    }

    float3 resting = float3(0.24, 0.028, 0.024);
    float3 amber = float3(0.72, 0.14, 0.022);
    float3 thermal = lerp(resting, amber, smoothstep(0.18, 0.52, p.activation));
    thermal = lerp(thermal, p.active_color, smoothstep(0.64, 0.90, p.activation));
    float3 color = lerp(lerp(p.belly_color, p.active_color, p.activation), thermal, p.heatmap_mode);

    // Modern Fitness mode: sculptural light gray resting muscles -> vivid coral-orange/red active muscles.
    float fit = saturate(p.fitness_mode);
    float fit_act = smoothstep(0.20, 0.50, p.activation);
    float3 fit_rest = float3(0.45, 0.47, 0.50);
    float3 fit_coral = float3(0.84, 0.24, 0.060);
    float3 fit_peak = float3(0.92, 0.11, 0.032);
    float3 fit_color = lerp(fit_rest, lerp(fit_coral, fit_peak, smoothstep(0.56, 0.95, p.activation)), fit_act);
    color = lerp(color, fit_color, fit);
    float3 tendon_col = lerp(p.tendon_color, float3(0.60, 0.62, 0.65), fit);

    float3 fiber = -ctx.tangent.w * cross(ctx.vertex_normal, ctx.tangent.xyz);
    bool has_frame = dot(fiber, fiber) > 1e-8;
    float3 fiber_dir = has_frame ? normalize(fiber) : float3(0, 1, 0);
    float3 tan_dir = normalize(ctx.tangent.xyz);

    float fiber_shade = 1.0;
    float groove_rough = 0.0;
    if ((emil_upper || emil_lower) && p.fiber_bc != 0) {
        // Exact Epic M_Emil_MSS_Msl_Top tiling in anatomical mode (21.5x10), bolder 1.5x bundles in Fitness mode.
        float2 tile_upper = lerp(float2(21.5, 10.0), float2(13.5, 6.8), fit);
        float2 tile_lower = lerp(float2(1.6, 1.4), float2(1.15, 1.05), fit);
        float2 tile = emil_upper ? tile_upper : tile_lower;
        Mirai_Dual2 fuv;
        fuv.value = uv.value * tile;
        fuv.dx = uv.dx * tile;
        fuv.dy = uv.dy * tile;
        float3 fbc = mirai_sample_texture(ctx, p.fiber_bc, fuv).rgb;
        float f_ridge = saturate(fbc.r);
        // Deep crevices between fusiform fascicles on muscle belly, subtle fibrous sheen on fascia.
        float groove_lo = lerp(0.28, 0.18, fit);
        float ridge_hi = lerp(1.15, 1.24, fit);
        fiber_shade = lerp(lerp(0.84, 1.06, f_ridge), lerp(groove_lo, ridge_hi, f_ridge), belly);
        groove_rough = (1.0 - f_ridge) * 0.26;
        if (p.fiber_normal != 0 && has_frame) {
            float3 fn = mirai_sample_texture(ctx, p.fiber_normal, fuv).xyz * 2.0 - 1.0;
            float n_str = lerp(0.30, lerp(0.92, 1.35, fit), belly);
            s.normal = normalize(s.normal + (tan_dir * fn.x - fiber_dir * fn.y) * n_str);
        }
    } else {
        float frequency = p.striation_freq * (emil_upper ? 5.2 : (emil_lower ? 0.5 : 1.0 / 32.0));
        float phase = 6.2831853 * ctx.uv0.x * frequency;
        float fine = phase * 2.5;
        float cycles = length(float2(uv.dx.x, uv.dy.x)) * frequency;
        float bundles = 1.0 - smoothstep(0.25, 0.5, cycles);
        float threads = 1.0 - smoothstep(0.25, 0.5, cycles * 2.5);
        float major = pow(saturate(0.5 + 0.5 * cos(phase)), 3.5);
        float minor = pow(saturate(0.5 + 0.5 * cos(fine)), 2.5);
        float groove = p.striation_strength * (0.82 * lerp(0.28, major, bundles)
                                           + 0.26 * lerp(0.32, minor, threads));
        fiber_shade = 1.0 - groove * lerp(0.14, 0.36, belly);
        if (has_frame) {
            s.normal = normalize(s.normal + tan_dir * (p.striation_strength * belly *
                (0.18 * bundles * sin(phase) + 0.08 * threads * sin(fine))));
        }
    }

    s.base_color = lerp(tendon_col, color, belly) * fiber_shade;
    float emit_gate = lerp(p.activation, fit_act, fit);
    float heat = emit_gate * p.activation * belly * p.emissive_boost;
    s.emission = color * (heat * fiber_shade * fiber_shade);
    s.metallic = 0.0;
    // Exact Epic M_Emil_MSS_Msl_Top roughnesses (0.261 / 0.549), cleaner satin-matte in Fitness mode.
    float base_rough = lerp(lerp(0.261, 0.549, belly), lerp(0.44, 0.56, belly), fit);
    s.roughness = saturate(base_rough + groove_rough);
    s.coat_weight = lerp(lerp(0.22, 0.08, belly), 0.05, fit);
    s.coat_roughness = 0.26;
    s.coat_ior = 1.44;
    if (has_frame) {
        float3 across = cross(s.normal, fiber_dir);
        if (dot(across, across) > 1e-8) {
            s.specular_tangent = normalize(across);
            s.specular_anisotropy = 0.45;
        }
    }
    return s;
}
}
