//! mirai surface Hair_Fiber
//! use opaque
//! parameter primary_roughness {"default":0.25,"min":0.08,"max":1}
//! parameter secondary_roughness {"default":0.42,"min":0.08,"max":1}
//! parameter lobe_shift {"default":0.12,"min":0,"max":0.4}
//! parameter secondary_weight {"default":0.45,"min":0,"max":1}
//! parameter backscatter {"default":0.35,"min":0,"max":1}
//! parameter root_darkening {"default":0.25,"min":0,"max":1}
//! parameter strand_detail {"default":0.30,"min":0,"max":1}
//! parameter along_u {"default":false}

// The fibers of what shows this program run from root to tip down v, the roots
// at the top of the image: most hair cards.
// along_u: along u instead, the roots at the left of the image.
// The mesh has the MikkTSpace frame of its uvs: u runs along its tangent and v
// against its bitangent, w * cross(vertex_normal, tangent), which points up the
// image. w follows a mirrored half of the uvs and a mirrored instance, so the
// lobes shift towards the root on both halves. The far side of a sheet turns
// its whole frame around.
// A masked material cuts its cards by its mask map: the program sets no alpha.

namespace Hair_Fiber {
struct Parameters {
    float primary_roughness;
    float secondary_roughness;
    float lobe_shift;
    float secondary_weight;
    float backscatter;
    float root_darkening;
    float strand_detail;
    bool along_u;
};

Mirai_Surface evaluate(Mirai_Surface_Context ctx, Parameters p) {
    Mirai_Surface s = mirai_surface_standard(ctx);
    s.coat_weight = 0.0;
    float3 t = -ctx.tangent.w * cross(ctx.vertex_normal, ctx.tangent.xyz);
    float along = ctx.uv0.y; // 0 at the root, 1 at the tip
    if (p.along_u) {
        t = ctx.tangent.xyz;
        along = ctx.uv0.x;
    }
    t -= s.normal * dot(t, s.normal);
    float t2 = dot(t, t);
    if (t2 < 1e-8) return s;
    t *= rsqrt(t2);

    // Lean the authored strand relative to the default cuticle shift.
    t = normalize(t + tan(p.lobe_shift - 0.12) * s.normal);
    s.hair = true;
    s.hair_tangent = t;
    s.hair_scatter = p.secondary_weight;
    s.hair_backlit = p.backscatter;
    s.roughness = lerp(p.primary_roughness, p.secondary_roughness, p.secondary_weight);
    s.metallic = 0.0;
    s.specular_factor *= 0.5;
    float tip = smoothstep(0.0, 1.0, along);
    float3 root = lerp(float3(1.0), float3(0.2, 0.1, 0.0), p.root_darkening);
    float ao = saturate(ctx.vertex_color.r);
    s.occlusion *= ao;
    s.base_color *= lerp(root, float3(1.0), tip) * lerp(0.55, 1.0, ao);
    // Sculpted locks carry baked shade below white. Cards have no shade stream.
    if (p.strand_detail > 0.0 && ao < 0.999 && all(ctx.normal == ctx.vertex_normal)) {
        Mirai_Dual2 uv = mirai_uv0(ctx);
        float across = p.along_u ? uv.value.y : uv.value.x;
        float2 footprint = p.along_u ? float2(uv.dx.y, uv.dy.y) : float2(uv.dx.x, uv.dy.x);
        float strength = p.strand_detail * (1.0 - smoothstep(0.15, 0.5, 16.0 * length(footprint)));
        float phase = 6.2831853 * 8.0 * across;
        float fine = 2.0 * phase + 0.55 * sin(phase);
        float slope = strength * (0.05 * sin(phase) + 0.03 * sin(fine));
        float groove = strength * (0.65 * cos(phase) + 0.35 * cos(fine));
        s.normal = normalize(s.normal + slope * cross(t, s.normal));
        s.base_color *= 1.0 + 0.085 * groove;
        s.roughness = saturate(s.roughness - 0.04 * groove);
    }
    s.specular_anisotropy = 0.8;
    s.specular_tangent = normalize(cross(s.normal, t));
    return s;
}
}
