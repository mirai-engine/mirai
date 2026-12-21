#include "native.slang"
//! software rays
// Software-RT blocker pre-pass for direct_samples.comp: one thread per 2x2
// points traces one ray through the scene BVH and records the hitting instance
// so direct_samples.comp tests only nearby blockers in shared memory.
#define GBUFFER_NORMAL SLOT_PASS0
#define DIRECT_TILES_SLOT SLOT_PASS4
#include "lighting.slang"
#include "gbuffer.slang"
#include "pixel.slang"
#include "direct_samples.slang"
#include "shadow_maps.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

struct Params_Block { uint pad0; uint samples; float sun_radius; uint scale; uint hard; uint skip_rays; uint rays; uint pad3; uint traced; uint pad4; uint pad5; uint pad6; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] [[vk::image_format("r32ui")]] RWTexture2D<uint> out_blockers : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS6, 0)]] StructuredBuffer<uint4> light_grid : register(MIRAI_REGISTER(t, SLOT_PASS6), space0);
#include "direct_grid.slang"

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 local : SV_GroupThreadID) {
    int scale = int(max(params.scale, 1u));
    int2 p = int2((direct_tile(DIRECT_TILES_RAYS_LIST, group.x, group.xy, scale) * 8u + local.xy) * 2u);
    int2 source = p * scale;
    int2 size = direct_points(scale);
    if (any(p >= size)) return;
    for (uint other = 1u; other < 4u; other++) {
        int2 q = p + int2(int(other & 1u), int(other >> 1u));
        if (all(q < size)) out_blockers[q] = DIRECT_NONE;
    }
    float depth = g_depth.Load(int3(source, 0)).r;
    if (depth_empty(depth)) {
        out_blockers[p] = DIRECT_NONE;
        return;
    }
    Pixel pixel = pixel_at(source, (float2(source) + 0.5) * frame.inv_resolution, depth);
    float4 texel = gbuffer_normal_texel(source);
    float3 normal = gbuffer_normal_unpack(texel);
    // Weighed and traced as direct_samples.comp does.
    bool thin = direct_thin(gbuffer_bits_unpack(texel));
    float3 weighed = thin ? float3(0.0) : normal;
    float3 swayed = pixel_rest(source, depth);
    float3 rest = pixel.position - swayed;
    uint4 row = direct_cell(pixel.position);
    uint count = direct_items(row);
    float sun = direct_sun_sampled(sun_map_covers(depth_nested(depth)), thin, params.traced) ? direct_sun_weight(pixel.position, weighed) : 0.0;
    float total = sun;
    for (uint i = 0u; i < count; i++) {
        total += direct_item_weight(row, direct_item(row, i), pixel.position, weighed);
    }
    uint m = max(params.samples, 1u);
    if (!(total > 0.0)) {
        out_blockers[p] = DIRECT_NONE;
        return;
    }
    uint traced = direct_traced(p, m);
    uint place = direct_place(p);
    float step = total / float(m);
    float next = direct_start(place) * step;
    float upto = 0.0;
    uint k = 0u;
    uint item = INVALID;
    uint first = 0u;
    bool found = false;
    for (uint i = 0u; i <= count && k < m; i++) {
        float w = i < count ? direct_item_weight(row, direct_item(row, i), pixel.position, weighed) : sun;
        upto += w;
        first = k;
        while (k < m && next < upto) {
            k++;
            next += step;
        }
        if (traced >= first && traced < k) {
            item = i < count ? direct_item(row, i) : INVALID;
            found = w > 0.0;
            break;
        }
    }
    if (!found) {
        out_blockers[p] = DIRECT_NONE;
        return;
    }
    uint light = item;
    float pt;
    if (item == DIRECT_CELL_TABLE) {
        float chance;
        light = direct_table_draw(row, (float(traced - first) + direct_start(place)) / float(k - first), chance);
        pt = direct_point(place, m, traced);
    } else {
        uint run = k - first;
        uint rays = min(run, params.rays);
        uint j = ((traced - first) * rays) / run;
        pt = direct_point(place, rays, j);
    }
    float3 origin = offset_origin(rest, normal, view_bias(pixel.distance));
    float3 direction;
    float reach;
    direct_ray(light, origin, pt, direct_spin(p), params.sun_radius, direction, reach);
    if (thin && !(dot(direction, normal) > 0.0)) origin = offset_origin(rest, -normal, view_bias(pixel.distance));
    Hit hit = trace_ray_impl(origin, direction, 0.0, reach, true, BLEND_PASSES, RAY_SHADOWS);
    bool changed = occluder_changed(origin, direction, reach, hit.instance, hit.instance == INVALID ? reach : hit.t) || (light != INVALID && light_moved(light));
    out_blockers[p] = (hit.instance == INVALID ? DIRECT_NONE : min(hit.instance, DIRECT_NONE - 1u)) | (changed ? DIRECT_CHANGED : 0u);
}
