//! mirai surface Translucent_Skin
//! use blend
//! parameter tint {"default":[0.09,0.54,1],"min":0,"max":1,"color":true}
//! parameter intensity {"default":85,"min":0,"max":1000}

namespace Translucent_Skin {
struct Parameters { float3 tint; float intensity; };

Mirai_Surface evaluate(Mirai_Surface_Context ctx, Parameters p) {
    Mirai_Surface s = mirai_surface_default(ctx);
    float facing = dot(ctx.vertex_normal, ctx.view_direction);
    float rim = 1.0 - saturate(facing);
    float fresnel = rim * rim * rim * rim * rim;
    s.unlit = true;
    s.base_color = float3(0.0);
    s.emission = p.tint * p.intensity;
    // Constant radiance makes overlapping layers independent of blend order.
    s.alpha = smoothstep(0.0, 0.055, facing) * (0.045 + 0.61 * fresnel);
    return s;
}
}
