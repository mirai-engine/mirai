#include "native.slang"
//! variant hw MIRAI_HW_RT=1
// front: while no glass in sight may transmit diffusely (Translucent.transmits), the back of none is lit.
//! constant front MIRAI_GLASS_LIGHT_FRONT
// The light of each pixel of a layer of glass itself, before glass.comp adds
// over it what the layer lets through. Its lights take their shadows from the
// maps of the view where these hold the point (MIRAI_LIGHT_MAPS of
// lighting.slang), and trace them where they do not.
#define GLASS_LIGHT
#define MIRAI_LIGHT_MAPS
#define SUN_SHADOW_SLOT SLOT_PASS5
#include "glass_pass.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 dispatch_id : SV_DispatchThreadID) {
    int2 p = int2(dispatch_id.xy);
    if (any(p >= int2(frame.resolution))) return;
    float depth = layer_depth.Load(int3(p, 0)).r;
    if (depth <= 0.0) return;
    float4 normal = layer_normal.Load(int3(p, 0));
    // The back faces of the solid the camera is in are lit by glass_leave.
    if ((gbuffer_bits_unpack(normal) & GBUFFER_GLASS_EXIT) != 0u) return;
    float2 uv = (float2(p) + 0.5) * frame.inv_resolution;
    uint2 ids = layer_ids.Load(int3(p, 0));
    Material m = material_row(ids.x, material_values_of(ids.y));
    Glass g = glass_of(p, uv, depth, layer_albedo.Load(int3(p, 0)), normal, layer_emission.Load(int3(p, 0)));
    // An index-matched boundary only transmits the light composed in glass.comp.
    if (m.transmission == 1.0 && g.f90 == 0.0 && all(g.f0 == 0.0) && g.layers.bits == 0u) {
        out_color[p] = float4(finite_or_zero(g.emission * saturate(g.alpha)), 1.0);
        return;
    }
    bool exterior = (gbuffer_bits_unpack(normal) & GBUFFER_GLASS_SHEET) != 0u;
    float3 light = glass_light(g, glass_shading(m, g), 0.0, params.light_budget, MIRAI_GLASS_LIGHT_FRONT, exterior);
    out_color[p] = float4(finite_or_zero(light), 1.0);
}
