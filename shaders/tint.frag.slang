#include "native.slang"
//! per surface program blend
// A fragment of glass as the sun sees it (render/blend.odin, pass_tint): what
// it lets through of the sun, and how far along the sun it is from the eye.
#include "raster.slang"
#include "brdf.slang"

struct Stage_Output { [[vk::location(0)]] float4 out_color : SV_Target0; };

[shader("fragment")]
Stage_Output main(Raster_Input input, bool front_facing : SV_IsFrontFace) {
    input = raster_facing(input, front_facing);
    Fragment f = fragment_evaluate(input, 0.0);
    Material m = f.material;
    if (m.transmission <= 0.0) discard;
    float3 toward = frame.sun_direction.xyz;
    float3 n = dot(f.normal, toward) < 0.0 ? -f.normal : f.normal;
    Shading s = shading_surface(input.in_world, n, toward, f.values.base_color, f.values.metallic, f.values.roughness, f.values.f0, f.values.f90);
    shading_layers(s, f.values.layers, f.values.metallic);
    float3 through = surface_through(m, f.values.base_color, environment_reflectance(s), shading_through(s));
    if (material_solid(m)) through *= material_absorption(m, m.thickness);
    Stage_Output output;
    output.out_color = float4(finite_or_zero(lerp(float3(1.0), through, saturate(f.values.alpha))), dot(input.in_world, toward));
    return output;
}
