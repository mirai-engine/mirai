#include "native.slang"
// Sun CSM direct-light pass (direct_samples.slang) while the view drew sun
// levels (Frame.sun_maps.x): evaluates only the Sun CSM, marks points that
// need RT sampling (local lights, portal lights, or nested-view sun), and
// lists the indirect-dispatch tiles for the passes after.
#define GBUFFER_NORMAL SLOT_PASS0
#define SUN_SHADOW_SLOT SLOT_PASS8
#include "lighting.slang"
#include "gbuffer.slang"
#include <extension_hooks.slang>
#include "pixel.slang"
#include "direct_samples.slang"
#define MIRAI_GROUP_X DIRECT_TILE
#define MIRAI_GROUP_Y DIRECT_TILE
#define MIRAI_GROUP_Z 1

// every: list every tile of rays and block (render.Renderer.direct_every).
// skip_rays: 1 under HWRT where direct_rays.comp is not dispatched.
struct Params_Block { uint every; uint samples; float sun_radius; uint scale; uint hard; uint skip_rays; uint rays; uint pad3; uint traced; uint pad4; uint pad5; uint pad6; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> out_points : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS5, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> out_depth : register(MIRAI_REGISTER(u, SLOT_PASS5), space0);
[[vk::binding(SLOT_PASS6, 0)]] StructuredBuffer<uint4> light_grid : register(MIRAI_REGISTER(t, SLOT_PASS6), space0);
[[vk::binding(SLOT_PASS7, 0)]] [[vk::image_format("r16f")]] RWTexture2D<float> out_sun : register(MIRAI_REGISTER(u, SLOT_PASS7), space0);
[[vk::binding(SLOT_PASS9, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> out_samples : register(MIRAI_REGISTER(u, SLOT_PASS9), space0);
[[vk::binding(SLOT_PASS4, 0)]] RWStructuredBuffer<uint> out_tiles : register(MIRAI_REGISTER(u, SLOT_PASS4), space0);
#include "shadow_maps.slang"
#include "direct_grid.slang"

#define POINT_SAMPLED 1u
#define POINT_SPREAD 2u

uint maps_point(int2 p) {
    int scale = int(max(params.scale, 1u));
    int2 size = direct_points(scale);
    if (any(p >= size)) return 0u;
    int2 source = p * scale;
    float depth = g_depth.Load(int3(source, 0)).r;
    if (depth_empty(depth)) {
        out_depth[p] = float4(0.0);
        out_points[p] = float4(0.0, 0.0, 0.0, -1.0);
        out_samples[p] = float4(0.0, 0.0, 0.0, -1.0);
        out_sun[p] = -1.0;
        return 0u;
    }
    float2 uv = (float2(source) + 0.5) * frame.inv_resolution;
    Pixel pixel = pixel_at(source, uv, depth);
    float4 texel = gbuffer_normal_texel(source);
    float3 normal = gbuffer_normal_unpack(texel);
    // What a thin surface that lets light through takes from its other side asks for samples too.
    bool thin = direct_thin(gbuffer_bits_unpack(texel));
    float3 weighed = thin ? float3(0.0) : normal;
    float3 swayed = pixel_rest(source, depth);
    float3 origin = offset_origin(pixel.position - swayed, normal, view_bias(pixel.distance));
    float across = float(scale) * (frame.footprint.x + frame.footprint.y * depth_distance(depth));
    bool changes = frame.moved.x > 0u;
    float spin = shadow_spin(p);
    bool marked = false;
    bool rest = false;
    float sun = direct_sun_weight(pixel.position, normal);
    float sun_part = -1.0, sun_wide = 0.0;
    Sun_Pick pick;
    bool covers = sun_map_covers(depth_nested(depth));
    if (direct_sun_sampled(covers, thin, params.traced) && direct_sun_weight(pixel.position, weighed) > 0.0) {
        rest = true;
    } else if (covers && sun > 0.0) {
        sun_part = 1.0;
        if (sun_pick(pixel.position, pick)) {
            Shadow_Map m = sun_level(pick.level);
            Shadow_Taps t;
            if (shadow_map_taps(m, frame.sun_direction.xyz, pixel.position, normal, params.sun_radius, across, pick.grow, t)) {
                sun_part = shadow_map_seen(m, t, spin, sun_wide);
            }
            if (pick.blend > 0.0) {
                float part = 1.0, next_wide = 0.0;
                if (pick.level + 1u < sun_levels()) {
                    m = sun_level(pick.level + 1u);
                    if (shadow_map_taps(m, frame.sun_direction.xyz, pixel.position, normal, params.sun_radius, across, 1.0, t)) {
                        part = shadow_map_seen(m, t, spin, next_wide);
                    }
                }
                sun_part = lerp(sun_part, part, pick.blend);
                sun_wide = lerp(sun_wide, next_wide, pick.blend);
            }
            if (changes) marked = occluder_changed_in_cone(origin, frame.sun_direction.xyz, 1e5, params.sun_radius);
        }
    }
    // Check if any local shadowed light in the cell reaches this point.
    if (!rest) {
        uint4 row = direct_cell(pixel.position);
        uint count = direct_items(row);
        for (uint i = 0u; i < count; i++) {
            if (direct_item_weight(row, direct_item(row, i), pixel.position, weighed) > 0.0) {
                rest = true;
                break;
            }
        }
    }
#ifdef MIRAI_HOOK_LIGHTS
    // Check if any extension/portal light reaches this point.
    if (!rest) {
        uint ext_count = mirai_extension_light_count();
        for (uint ei = 0u; ei < ext_count; ei++) {
            Extension_Light ext;
            if (mirai_extension_light(ei, origin, normal, float2(-1.0, 0.0), ext)) {
                rest = true;
                break;
            }
        }
    }
#endif
    out_sun[p] = isfinite(sun_part) ? sun_part : 1.0;
    float sun_radius = sun_part >= 0.0 && sun_wide > 0.0 ? min(DIRECT_SPREAD_REACH * sun_wide / across + 0.5, float(DIRECT_SPREAD_MAX)) : 0.0;
    sun_radius = isfinite(sun_radius) ? sun_radius : 0.0;
    if (rest) {
        out_depth[p] = float4(depth_distance(depth), sun_radius, marked ? -2.0 : -1.0, 0.0);
        return POINT_SAMPLED;
    }
    float4 plain = float4(0.0, 0.0, 0.0, marked ? 3.0 : 1.0);
    out_points[p] = plain;
    out_samples[p] = plain;
    out_depth[p] = float4(depth_distance(depth), sun_radius, 0.0, 0.0);
    return sun_radius > 0.999 ? POINT_SPREAD : 0u;
}

void tiles_add(uint listed, uint list, uint args, int2 at, int width, int scale) {
    uint flag = direct_tiles_region(listed, scale) + uint(at.y * width + at.x);
    if (out_tiles[flag] != 0u) return;
    uint was;
    InterlockedExchange(out_tiles[flag], 1u, was);
    if (was != 0u) return;
    uint entry;
    InterlockedAdd(out_tiles[args], 1u, entry);
    out_tiles[direct_tiles_region(list, scale) + entry] = uint(at.x) | (uint(at.y) << 16u);
}

void direct_tiles_list(int2 tile, uint asks, uint part) {
    int scale = int(max(params.scale, 1u));
    int2 across = direct_tiles_across(scale);
    bool sampled = (asks & POINT_SAMPLED) != 0u;
    if (part == 0u && sampled) {
        uint entry;
        InterlockedAdd(out_tiles[DIRECT_TILES_SAMPLES], 1u, entry);
        out_tiles[direct_tiles_region(DIRECT_TILES_SAMPLES_LIST, scale) + entry] = uint(tile.x) | (uint(tile.y) << 16u);
    } else if (part >= 1u && part <= 4u && params.skip_rays == 0u && (sampled || params.every != 0u)) {
        int2 low = max(tile - 1, int2(0)) / 2, high = min(tile + 1, across - 1) / 2;
        int2 at = low + int2(int((part - 1u) & 1u), int((part - 1u) >> 1u));
        if (all(at <= high)) tiles_add(DIRECT_TILES_RAYS_LISTED, DIRECT_TILES_RAYS_LIST, DIRECT_TILES_RAYS, at, (across.x + 1) / 2, scale);
    } else if (part >= 5u && part <= 9u) {
        int run = DIRECT_SPREAD_RUN / DIRECT_TILE;
        int2 blocks = (across + run - 1) / run;
        int2 block = tile / run, within = (tile % run) * DIRECT_TILE;
        int2 before = max(block - int2(within.x < DIRECT_SPREAD_MAX ? 1 : 0, within.y < DIRECT_SPREAD_MAX ? 1 : 0), int2(0));
        int2 after = min(block + int2(within.x + DIRECT_TILE > DIRECT_SPREAD_RUN - DIRECT_SPREAD_MAX ? 1 : 0, within.y + DIRECT_TILE > DIRECT_SPREAD_RUN - DIRECT_SPREAD_MAX ? 1 : 0), blocks - 1);
        int2 reached[5] = {block, int2(before.x, block.y), int2(after.x, block.y), int2(block.x, before.y), int2(block.x, after.y)};
        int2 at = reached[part - 5u];
        if (part == 5u || any(at != block)) tiles_add(DIRECT_TILES_SPREAD_LISTED, DIRECT_TILES_SPREAD_LIST, DIRECT_TILES_SPREAD, at, blocks.x, scale);
    }
}

groupshared uint group_asks;

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 local : SV_GroupThreadID, uint index : SV_GroupIndex) {
    if (index == 0u) group_asks = 0u;
    GroupMemoryBarrierWithGroupSync();
    uint asks = WaveActiveBitOr(maps_point(int2(group.xy * uint(DIRECT_TILE) + local.xy)));
    if (WaveIsFirstLane() && asks != 0u) InterlockedOr(group_asks, asks);
    GroupMemoryBarrierWithGroupSync();
    if (group_asks != 0u || params.every != 0u) direct_tiles_list(int2(group.xy), group_asks, index);
}
