//! mirai surface BioForge_Eye_Occlusion
//! use blend preview
//! parameter shadow_multiply {"default":0.25,"min":0,"max":1}

namespace BioForge_Eye_Occlusion {
struct Parameters { float shadow_multiply; };

Mirai_Surface evaluate(Mirai_Surface_Context ctx, Parameters p) {
    Mirai_Surface s = mirai_surface_standard(ctx);
    // The occlusion shell only attenuates light near the lids.
    s.alpha = saturate(s.base_color.r * p.shadow_multiply);
    s.base_color = 0.0;
    s.unlit = true;
    return s;
}
}
