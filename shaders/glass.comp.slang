#include "native.slang"
// even: no water the view can meet changes from place to place.
//! constant even MIRAI_MEDIA_EVEN
// Integrate the eye path after front Lit, or prepare the scene behind a
// layer before refraction. Alpha on a snapshot gives glass_levels coverage.
#include "glass_pass.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1
[[vk::binding(SLOT_GLASS_DEPTH, 0)]] Texture2D<float4> deeper_depth : register(MIRAI_REGISTER(t, SLOT_GLASS_DEPTH), space0);
[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float4> water_layer : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);

// What is next behind the layer: the glass behind the water, or the water behind the glass; 0 none.
float deeper_at(int2 p) {
    bool some = params.water_pass != 0u ? params.layered != 0u : params.side != 0u;
    return some ? deeper_depth.Load(int3(p, 0)).r : 0.0;
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 dispatch_id : SV_DispatchThreadID) {
    int2 p = int2(dispatch_id.xy);
    if (any(p >= int2(frame.resolution))) return;
    bool water = params.water_pass != 0u;
    float depth = params.layered != 0u || water ? layer_depth.Load(int3(p, 0)).r : 0.0;
    float2 uv = (float2(p) + 0.5) * frame.inv_resolution;
    if (params.snapshot == 0u) {
        bool leaving = false;
        float surface = params.waters != 0u ? water_layer.Load(int3(p, 0)).r : 0.0;
        if (surface > 0.0 && !(depth > 0.0 && depth <= surface)) {
            depth = surface;
            if (water_ids(surface).y + 1u == params.medium) {
                leaving = water_exits(surface);
                if (!leaving) return;
            }
        } else if (depth > 0.0 && layer_meta.Load(int3(p, 0)).y + 1u == params.medium) {
            leaving = (glass_bits(layer_surface.Load(int3(p, 0))) & GBUFFER_GLASS_EXIT) != 0u;
            if (!leaving) return;
        }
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
    if (params.snapshot != 3u && depth > 0.0 && (params.wet_blend != 0u || layer_in_medium())) {
        uint4 surface = water ? uint4(0u) : layer_surface.Load(int3(p, 0));
        uint bits = !water ? glass_bits(surface) : water_exits(depth) ? GBUFFER_GLASS_EXIT : GBUFFER_GLASS_SHEET;
        uint2 ids = water ? water_ids(depth) : layer_meta.Load(int3(p, 0)).xy;
        // A layer behind the surface of a water the view enters by lies in that water.
        float over = params.side == WATER_SIDE_UNDER ? water_layer.Load(int3(p, 0)).r : 0.0;
        bool sunk = over > 0.0 && !water_exits(over);
        if (params.wet_blend != 0u && (bits & (GBUFFER_GLASS_SHEET | GBUFFER_GLASS_EXIT)) == GBUFFER_GLASS_SHEET) {
            if (background) {
                Material m = material_row(ids.x, material_values_of(ids.y));
                float behind = opaque_depth(uv);
                float pane = deeper_at(p);
                if (water && pane > 0.0) behind = min(behind, pane);
                float path = wet_path(ids.y, position_from_depth(uv, depth), view_direction(uv), max(behind - depth, 0.0) * length(view_ray(uv)));
                float3 through = solid_way(m, ids.y, position_from_depth(uv, depth), view_direction(uv), path, SOLID_TOP_UNKNOWN).through;
                color = sheet_filtered(m, water ? m.roughness : glass_roughness(surface), uv, behind, color, path, through);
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
        } else if (sunk) {
            uint2 in_water = water_ids(over);
            color = solid_segment(p, uv, color, depth, deeper_at(p), false, in_water, position_from_depth(uv, over).y, true);
        } else if (params.medium != 0u && ids.y + 1u != params.medium
            && (meshes[instance_mesh(instances[params.medium - 1u])].flags & MESH_FLAG_CLOSED) == 0u) {
            color = solid_segment(p, uv, color, depth, deeper_at(p), false);
        } else if (background) return;
    }
    out_color[p] = float4(finite_or_zero(color), coverage);
}
