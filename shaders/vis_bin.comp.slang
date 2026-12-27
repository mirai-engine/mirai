#include "native.slang"
// A complete 8x8 tile of one bin takes one entry. A mixed tile packs
// individual pixels into dense groups. Even at a seam the bound is one
// coordinate per pixel, and helper lanes never evaluate a material.
//
// The first pass keeps the bin of each tile (tiles), so the scatter writes the
// complete ones without reading a pixel and takes only the mixed ones again.
//
// With shadowed local lights in view each bin comes once for each of
// render.Visibility_Lights, and a tile goes whole to the least that serves all
// of its pixels: no local light, each light that reaches them by itself, or
// the walk of the tree, where a cell of the grid holds more than DIRECT_FEW.
#define MIRAI_NO_SHADOW_RAYS
#include "visibility.slang"
#include "pixel.slang"
#include "light_lists.slang"
#include "direct_samples.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1
struct Params_Block {
    uint4 ready[VERTEX_PROGRAM_TABLE / 2]; // One bit per Surface program.
    // bins: of a class of lights; programs: those of every class together.
    uint detailed, programs, mode, capacity, view, rows, check_ready, bins;
    // scatter: lit bins leave the diffusion target to the clear here;
    // sampled: direct_points holds shadowed local lights for this view.
    uint classes, scale, scatter, sampled;
};
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
// The visible clusters (cull_bins.comp).
[[vk::binding(SLOT_PASS0, 0)]] StructuredBuffer<Visible_Cluster> visible : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<uint> visibility : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
// The detail of each Surface program by its id, metres; 0: none (render.program_details).
[[vk::binding(SLOT_PASS2, 0)]] StructuredBuffer<float> program_details : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
// The reversed depth the raster of the visibility target left.
[[vk::binding(SLOT_PASS3, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);

#include "vis_key.slang"
[[vk::binding(SLOT_PASS4, 0)]] RWStructuredBuffer<uint> entries : register(MIRAI_REGISTER(u, SLOT_PASS4), space0);
[[vk::binding(SLOT_PASS6, 0)]] RWStructuredBuffer<uint> commands : register(MIRAI_REGISTER(u, SLOT_PASS6), space0);
// How many tiles are mixed, the bin of each tile (or TILE_KEY_MIXED, or
// INVALID where it has nothing to shade), then where each mixed one is and its class.
[[vk::binding(SLOT_PASS9, 0)]] RWStructuredBuffer<uint> tiles : register(MIRAI_REGISTER(u, SLOT_PASS9), space0);
[[vk::binding(SLOT_PASS7, 0)]] StructuredBuffer<uint> cull_state : register(MIRAI_REGISTER(t, SLOT_PASS7), space0);
// The points of direct_points.comp and the grid of the lights, with more than one class.
[[vk::binding(SLOT_PASS5, 0)]] Texture2D<float4> points_in : register(MIRAI_REGISTER(t, SLOT_PASS5), space0);
[[vk::binding(SLOT_PASS8, 0)]] StructuredBuffer<uint4> light_grid : register(MIRAI_REGISTER(t, SLOT_PASS8), space0);
#include "direct_grid.slang"
[[vk::binding(SLOT_TLAS_REFS, 0)]] [[vk::image_format("rgba16f")]]
RWTexture2DArray<float4> scatter : register(MIRAI_REGISTER(u, SLOT_TLAS_REFS), space0);

#define TILE_KEY_MIXED 0xfffffffeu

uint2 tile_grid() {
    return (uint2(frame.resolution) + 7u) / 8u;
}

// The mixed tiles take the first command, the bins those after it.
void dispatch_groups(uint p, uint groups) {
    commands[3u * p] = min(groups, 65535u);
    commands[3u * p + 1u] = max(1u, (groups + 65534u) / 65535u);
    commands[3u * p + 2u] = 1u;
}

#define TILE_MIXED 1u    // more than one bin
#define TILE_OPEN 2u     // a sampled light shines on a point of it
#define TILE_SEEN 4u     // some of that light gets to one
#define TILE_LISTED 8u   // a light without shadows reaches a cell of it
#define TILE_CROWDED 16u // a cell of it holds more lights than a pixel takes one by one
groupshared uint first_key;
groupshared uint tile;

// The points light_points takes the pixels of the tile from, spread over the lanes.
uint tile_points(uint2 corner, uint lane) {
    uint2 first = corner / params.scale;
    uint2 side = (corner + 7u) / params.scale + 2u - first;
    int2 last = direct_points(int(params.scale)) - 1;
    uint found = 0u;
    for (uint i = lane; i < side.x * side.y; i += 64u) {
        int2 q = min(int2(first + uint2(i % side.x, i / side.x)), last);
        float2 local = points_in.Load(int3(q, 0)).xw;
        found |= (local.x > 0.0 ? TILE_OPEN : 0u) | (local.y > 0.0 ? TILE_SEEN : 0u);
    }
    return found;
}

// What the cell of a pixel holds. The lights of the GPU are in no cell: they may reach any.
uint pixel_lights(int2 pixel) {
    uint found = frame.dynamic_lights.x != 0u ? TILE_LISTED : 0u;
    if (frame.shadowless_lights == 0u && params.classes < 3u) return found;
    float2 uv = (float2(pixel) + 0.5) * frame.inv_resolution;
    float3 position = position_from_depth(uv, depth_distance(opaque_depth_at(g_depth, pixel)));
    if (frame.shadowless_lights != 0u) {
        uint list = grid_lights(position);
        if (list != LIGHT_GRID_LIST_EMPTY) found |= TILE_LISTED;
        if (list == LIGHT_GRID_LIST_WALK) found |= TILE_CROWDED;
    }
    if (params.classes > 2u && params.sampled != 0u) {
        uint4 row = direct_cell(position);
        if (row.y + row.z > DIRECT_FEW) found |= TILE_CROWDED;
    }
    return found;
}

// The class of render.Visibility_Lights of the tile.
uint tile_class() {
    bool sampled = (tile & (TILE_OPEN | TILE_SEEN)) == (TILE_OPEN | TILE_SEEN);
    if (!sampled && (tile & TILE_LISTED) == 0u) return 0u;
    return params.classes > 2u && (tile & TILE_CROWDED) != 0u ? 2u : 1u;
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint local : SV_GroupIndex) {
    uint programs = params.programs;
    if (params.mode == 1u) {
        if (local != 0u) return;
        // Two histograms, two scatter cursors, then the base for each bin.
        uint base = 5u * programs;
        // The first pass counted the mixed tiles where the first cursor goes.
        uint mixed = entries[2u * programs];
        tiles[0] = mixed;
        dispatch_groups(0u, mixed);
        bool cached = cull_state[CULL_MOVED_VERTICES] <= params.capacity;
        for (uint p = 0u; p < programs; ++p) {
            uint tiles = entries[p], pixels = entries[programs + p];
            entries[2u * programs + p] = base;
            entries[3u * programs + p] = base + tiles;
            entries[4u * programs + p] = base;
            base += tiles + pixels;
            uint groups = tiles + (pixels + 63u) / 64u;
            dispatch_groups(1u + p, groups);
            if (params.capacity != 0u) {
                dispatch_groups(1u + programs + p, cached ? groups : 0u);
                dispatch_groups(1u + 2u * programs + p, cached ? 0u : groups);
            }
        }
        return;
    }
    uint2 grid = tile_grid();
    if (params.mode == 2u) {
        uint2 at_tile = group.xy * 8u + uint2(local & 7u, local >> 3u);
        if (any(at_tile >= grid)) return;
        uint bin = tiles[1u + at_tile.y * grid.x + at_tile.x];
        if (bin >= TILE_KEY_MIXED) return;
        uint at;
        InterlockedAdd(entries[2u * programs + bin], 1u, at);
        entries[at] = at_tile.x * 8u | (at_tile.y * 8u << 14u);
        return;
    }
    uint2 place = group.xy;
    uint mixed_class = 0u;
    if (params.mode == 3u) {
        uint index = group.x + group.y * 65535u;
        if (index >= tiles[0]) return;
        uint packed = tiles[1u + grid.x * grid.y + index];
        place = uint2(packed & 0x3fffu, (packed >> 14u) & 0x3fffu);
        mixed_class = packed >> 28u;
    }
    uint2 corner = place * 8u;
    uint2 pixel = corner + uint2(local & 7u, local >> 3u);
    bool inside = all(pixel < uint2(frame.resolution));
    if (inside && pixel_view(int2(pixel)) != params.view) inside = false;
    uint id = inside ? visibility.Load(int3(pixel, 0)) : 0u;
    // Below 0: off the subsurface (subsurface.comp). A bin with one writes it after.
    if (inside && params.mode == 0u && params.scatter != 0u) scatter[uint3(pixel, 0u)] = float4(0.0, 0.0, 0.0, -1.0);
    uint key = !inside ? INVALID : id != 0u ? visibility_key(int2(pixel), id) : 0u;
    // Keep all lanes active through the prefix. Even the first lane can
    // belong to the sky, or a program already counted.
    if (key >= params.bins) key = INVALID;
    if (params.mode == 0u) {
        uint found = 0u;
        if (params.classes > 1u) {
            if (params.sampled != 0u) found = tile_points(corner, local);
            if (id != 0u) found |= pixel_lights(int2(pixel));
        }
        if (local == 0u) {
            first_key = key;
            tile = 0u;
        }
        GroupMemoryBarrierWithGroupSync();
        if (key != first_key) found |= TILE_MIXED;
        found = WaveActiveBitOr(found);
        if (found != 0u && WaveIsFirstLane()) InterlockedOr(tile, found);
        GroupMemoryBarrierWithGroupSync();
        mixed_class = params.classes > 1u ? tile_class() : 0u;
        if (local == 0u) {
            uint slot = 1u + place.y * grid.x + place.x;
            if ((tile & TILE_MIXED) != 0u) {
                uint index;
                InterlockedAdd(entries[2u * programs], 1u, index);
                tiles[slot] = TILE_KEY_MIXED;
                tiles[1u + grid.x * grid.y + index] = place.x | (place.y << 14u) | (mixed_class << 28u);
            } else if (key != INVALID) {
                uint bin = key + mixed_class * params.bins;
                InterlockedAdd(entries[bin], 1u);
                tiles[slot] = bin;
            } else {
                tiles[slot] = INVALID;
            }
        }
        if ((tile & TILE_MIXED) == 0u) return;
    }
    if (key != INVALID) key += mixed_class * params.bins;
    uint cursor = params.mode == 0u ? programs : 3u * programs;
    for (;;) {
        uint lead = WaveActiveMin(key);
        if (lead == INVALID) break;
        bool mine = key == lead;
        uint count = WaveActiveCountBits(mine);
        uint start = 0u;
        if (WaveIsFirstLane())
            InterlockedAdd(entries[cursor + lead], count, start);
        uint at = WaveReadLaneFirst(start) + WavePrefixCountBits(mine);
        if (mine && params.mode != 0u) entries[at] = pixel.x | (pixel.y << 14u);
        if (mine) key = INVALID;
    }
}
