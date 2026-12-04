#include "native.slang"
// The lists of the lights that cast no shadows of the screen tiles of a view
// (light_lists.slang, render/light_lists.odin), a thread a tile: the box of
// the points of its pixels and that of their normals, then what the walks of
// the tree would visit for any point in them. A tile whose farthest point is
// LIGHT_LIST_APART times as far as its nearest or more (an edge of what stands
// before something far) is two cells, split at the geometric middle of those
// depths, each with a list of its own: what stands before takes no light that
// only reaches what lies behind it, nor walks for its sake. Each walk is followed over the
// cell with bounds in place of a point. A group none of whose lights can
// reach the cell is left out with what lies under it; one that opens whole at
// every point is left out and what lies under it listed; one that stands for
// its lights at every point (what it may err at most, against the least light
// the estimate gives the cell) is listed alone; any other is listed with what
// lies under it, and each point weighs them as its walk would. The bounds are
// loose, never tight: a list holds more than a point needs, never less.
//
// A list keeps LIGHT_LIST_ROUGH nodes of the estimate and LIGHT_LIST_FINE of
// the light. A cell that would list more lists none (LIGHT_LIST_WALK): its
// points walk the tree, each by itself (Stats_Block.lists counts it).
#define GBUFFER_NORMAL SLOT_PASS0
#define LIGHT_LISTS_WRITTEN
#include "gbuffer.slang"
#include "pixel.slang"
#include "cull_stats.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1
// How many times as far as the nearest point of a tile the farthest one is
// where the tile splits into a near and a far cell.
#define LIGHT_LIST_APART 1.25

// tiles: across and down the view.
struct Params_Block { uint2 tiles; uint pad0; uint pad1; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] [[vk::image_format("r32ui")]] RWTexture2D<uint> out_lists : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS3, 0)]] RWStructuredBuffer<Stats_Block> list_stats : register(MIRAI_REGISTER(u, SLOT_PASS3), space0);
#include "light_cells.slang"

// The list of the points of the tile at `corner` whose linear depth is in
// [near, far), into the block at `block`: none of them, an empty list.
void tile_list(int2 corner, int2 block, float near, float far) {
    int2 size = int2(frame.resolution);
    cell.low = float3(FLT_MAX);
    cell.high = float3(-FLT_MAX);
    cell.normal_low = float3(1.0);
    cell.normal_high = float3(-1.0);
    for (uint k = 0u; k < LIGHT_LIST_TILE * LIGHT_LIST_TILE; k++) {
        int2 p = corner + int2(int(k % LIGHT_LIST_TILE), int(k / LIGHT_LIST_TILE));
        if (any(p >= size)) continue;
        float depth = g_depth.Load(int3(p, 0)).r;
        float away = depth_distance(depth);
        if (depth_empty(depth) || away < near || away >= far) continue;
        float3 position = pixel_at(p, (float2(p) + 0.5) * frame.inv_resolution, depth).position;
        float3 normal = gbuffer_normal(p);
        cell.low = min(cell.low, position);
        cell.high = max(cell.high, position);
        cell.normal_low = min(cell.normal_low, normal);
        cell.normal_high = max(cell.normal_high, normal);
    }
    if (cell.low.x > cell.high.x) {
        out_lists[block] = 0u;
        return;
    }
    cell.middle = 0.5 * (cell.low + cell.high);
    cell.radius = 0.5 * length(cell.high - cell.low);

    uint count;
    bool listed = cell_list(block, count);
    InterlockedAdd(list_stats[0].lists[0], 1u);
    if (!listed) {
        InterlockedAdd(list_stats[0].lists[2], 1u);
        return;
    }
    InterlockedAdd(list_stats[0].lists[1], count);
    InterlockedMax(list_stats[0].lists[3], count);
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    if (any(id.xy >= params.tiles)) return;
    int2 tile = int2(id.xy);
    int2 corner = tile * int(LIGHT_LIST_TILE);
    int2 size = int2(frame.resolution);
    float nearest = FLT_MAX, farthest = 0.0;
    for (uint k = 0u; k < LIGHT_LIST_TILE * LIGHT_LIST_TILE; k++) {
        int2 p = corner + int2(int(k % LIGHT_LIST_TILE), int(k / LIGHT_LIST_TILE));
        if (any(p >= size)) continue;
        float depth = g_depth.Load(int3(p, 0)).r;
        if (depth_empty(depth)) continue;
        nearest = min(nearest, depth_distance(depth));
        farthest = max(farthest, depth_distance(depth));
    }
    float split = farthest >= LIGHT_LIST_APART * nearest ? sqrt(nearest * farthest) : FLT_MAX;
    out_lists[light_list_split_texel(tile, params.tiles.y)] = asuint(split);
    int2 near_block = light_list_half(tile, 0u, params.tiles.y), far_block = light_list_half(tile, 1u, params.tiles.y);
    out_lists[far_block] = 0u;
    if (farthest <= 0.0) {
        out_lists[near_block] = 0u;
        return;
    }
    tile_list(corner, near_block, 0.0, split);
    if (split < FLT_MAX) tile_list(corner, far_block, split, FLT_MAX);
}
