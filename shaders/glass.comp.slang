#include "native.slang"
// even: no water the view can meet changes from place to place.
//! constant even MIRAI_MEDIA_EVEN
// Integrate the eye path after front Lit, or prepare the scene behind a
// layer before refraction. Alpha on a snapshot gives glass_levels coverage.
#include "glass_pass.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1
[[vk::binding(SLOT_PASS7, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> out_color : register(MIRAI_REGISTER(u, SLOT_PASS7), space0);

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 dispatch_id : SV_DispatchThreadID) {
    int2 p = int2(dispatch_id.xy);
    if (any(p >= int2(frame.resolution))) return;
    float depth = params.layered != 0u ? layer_depth.Load(int3(p, 0)).r : 0.0;
    float2 uv = (float2(p) + 0.5) * frame.inv_resolution;
    if (params.snapshot == 0u) {
        bool leaving = depth > 0.0 && layer_exits(depth);
        if (depth > 0.0 && !leaving && layer_ids(depth).y + 1u == params.medium) return;
        float3 seen = solid_segment(p, uv, out_color[p].rgb, 0.0, depth, leaving);
        out_color[p] = float4(finite_or_zero(seen), 1.0);
        return;
    }
    // With effects behind a window, integrate the background in place
    // before they blend. Only the subsequent copy writes coverage.
    bool background = params.snapshot == 2u;
    float4 input = background ? out_color[p] : scene.Load(int3(p, 0));
    float3 color = input.rgb;
    float coverage = depth > 0.0 ? 1.0 : 0.0;
    if (background && depth <= 0.0) return;
    if (params.snapshot != 3u && depth > 0.0 && (params.wet_blend != 0u || params.medium != 0u)) {
        uint2 ids = layer_ids(depth);
        if (params.wet_blend != 0u && !layer_exits(depth) && ids.y != INVALID && solid_open(ids.y)) {
            if (background) {
                Material m = material_row(ids.x, material_values_of(ids.y));
                float behind = opaque_depth(uv);
                float path = wet_path(ids.y, position_from_depth(uv, depth), view_direction(uv), max(behind - depth, 0.0) * length(view_ray(uv)));
                float3 through = solid_way(m, ids.y, position_from_depth(uv, depth), view_direction(uv), path, SOLID_TOP_UNKNOWN).through;
                color = sheet_filtered(m, m.roughness, uv, behind, color, path, through);
                wet_effect[p] = float4(finite_or_zero(color), 0.0);
                coverage = 0.0;
            } else {
                // Subtract exactly the filtered background seen by the blend unit.
                // The raw scene stays in the copy for displaced samples.
                float opacity = saturate(input.a);
                float3 stored = wet_effect[p].rgb;
                wet_effect[p] = float4(color - stored * (1.0 - opacity), opacity);
                return;
            }
        } else if (!background && params.wet_blend != 0u) {
            // A tap on the same mesh can land on an exit or a thin texel.
            wet_effect[p] = 0.0;
        } else if (params.medium != 0u && ids.y + 1u != params.medium && solid_open(params.medium - 1u)) {
            color = solid_segment(p, uv, color, depth, water_behind(p), false);
        } else if (background) return;
    }
    out_color[p] = float4(finite_or_zero(color), coverage);
}
