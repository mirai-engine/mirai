//! mirai surface BioForge_Eye
//! use opaque preview
//! parameter iris_uv {"default":[0.5,0.5,0.163]}
//! parameter iris_depth {"default":0.18,"min":0,"max":0.5}
//! parameter iris_gain {"default":[1,1,1],"min":0,"max":4}

namespace BioForge_Eye {
struct Parameters {
    float3 iris_uv; // center and radius on the albedo atlas
    float iris_depth; // depth below the cornea in iris radii
    float3 iris_gain;
};

Mirai_Surface evaluate(Mirai_Surface_Context ctx, Parameters p) {
    float radius = max(p.iris_uv.z, 1e-5);
    float2 q = (ctx.uv0 - p.iris_uv.xy) / radius;
    float r2 = dot(q, q);
    float iris = 1.0 - smoothstep(0.85, 1.0, r2);
    float3 n = ctx.vertex_normal;
    float3 t = ctx.tangent.xyz;
    float3 b = ctx.tangent.w * cross(n, t);
    // Follow the refracted ray to the iris plane. The coat stays on the outer cap.
    float3 ray = refract(-ctx.view_direction, n, 1.0 / 1.376);
    float2 slope = float2(dot(ray, t), dot(ray, b)) / max(0.25, -dot(ray, n));
    ctx.uv0 += slope * (p.iris_depth * radius * saturate(1.0 - r2));
    Mirai_Surface s = mirai_surface_standard(ctx);
    s.base_color = saturate(s.base_color * ctx.vertex_color.rgb * lerp(1.0, p.iris_gain, iris));
    s.coat_normal = n;
    s.coat_ior = 1.376;
    s.coat_roughness = 0.18;
    s.coat_weight = 1.0;
    // The iris receives light on a shallow concave surface under a convex cornea.
    s.normal = normalize(s.normal - (q.x * t + q.y * b) * (0.74 * iris));
    s.roughness = 0.58;
    s.specular_factor = 0.08;
    return s;
}
}
