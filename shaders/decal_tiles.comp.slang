#include "native.slang"
// The decals projected into a box that reach a surface of each tile of the
// view (render/projected_decals.odin), as projected_decals.slang reads them.
// A group is a tile: its threads take the nearest and the farthest depth of
// its pixels, then each tests 32 decals, whose bits keep their order in the
// list. A decal is out where the corners of the tile between both depths are
// all past one side of its box; more than those in it may stay, never fewer.
#include "scene.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1
#define TILE_SIDE 8u // threads across a tile
static const uint TILE_STEP = PROJECTED_DECAL_TILE / TILE_SIDE; // pixels across those of a thread

// render.Gpu_Projected_Decal
struct Projected_Decal {
    float4 to_box[3];
    float4 color, emission;
    uint texture, normal_map, writes, pad;
    float roughness, metallic;
    uint tiles_low, tiles_high; // of the view, x under y << 16: the last ones left out
};
// low, size: the tiles dispatched. lists: where the word of each is; the one
// before counts the words taken from entries on, up to end.
struct Params_Block { uint2 low, size; uint count, lists, entries, end; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS0, 0)]] StructuredBuffer<Projected_Decal> projected : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] RWStructuredBuffer<uint> words : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);

groupshared float2 depths[64]; // nearest and farthest, reversed: the greatest and the least
groupshared float2 tile_depths;
groupshared uint masks[64];
groupshared uint list;

bool tile_reached(Projected_Decal d, uint2 tile, float3 corners[8]) {
    uint2 low = uint2(d.tiles_low & 0xffffu, d.tiles_low >> 16u), high = uint2(d.tiles_high & 0xffffu, d.tiles_high >> 16u);
    if (any(tile < low) || any(tile >= high)) return false;
    float3 least = float3(1e30), most = float3(-1e30);
    [ForceUnroll] for (uint c = 0u; c < 8u; c++) {
        float3 local = transform_point(d.to_box, corners[c]);
        least = min(least, local);
        most = max(most, local);
    }
    // Past what projected_decals.slang takes: a depth rounds more than its place.
    return all(least <= float3(0.501)) && all(most >= float3(-0.501));
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint lane : SV_GroupIndex) {
    uint2 tile = params.low + group.xy;
    uint2 from = tile * PROJECTED_DECAL_TILE + uint2(lane % TILE_SIDE, lane / TILE_SIDE) * TILE_STEP;
    float2 reached = float2(0.0, 1.0);
    for (uint k = 0u; k < TILE_STEP * TILE_STEP; k++) {
        uint2 p = from + uint2(k % TILE_STEP, k / TILE_STEP);
        if (any(p >= uint2(frame.resolution))) continue;
        float depth = g_depth.Load(int3(int2(p), 0)).r;
        if (depth > 0.0) reached = float2(max(reached.x, depth), min(reached.y, depth));
    }
    depths[lane] = reached;
    GroupMemoryBarrierWithGroupSync();
    if (lane == 0u) {
        for (uint i = 1u; i < 64u; i++) reached = float2(max(reached.x, depths[i].x), min(reached.y, depths[i].y));
        tile_depths = reached;
    }
    GroupMemoryBarrierWithGroupSync();
    uint mask = 0u, first = lane * 32u;
    if (tile_depths.x > 0.0 && first < params.count) {
        float3 corners[8];
        [ForceUnroll] for (uint c = 0u; c < 8u; c++) {
            float2 uv = float2(tile + uint2(c & 1u, (c >> 1u) & 1u)) * float(PROJECTED_DECAL_TILE) * frame.inv_resolution;
            float depth = (c & 4u) != 0u ? tile_depths.x : tile_depths.y;
            float4 at = mul(frame.inv_view_proj, float4(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, depth, 1.0));
            corners[c] = at.xyz / at.w + frame.camera_position.xyz;
        }
        uint count = min(params.count - first, 32u);
        for (uint i = 0u; i < count; i++) {
            if (tile_reached(projected[first + i], tile, corners)) mask |= 1u << i;
        }
    }
    masks[lane] = mask;
    GroupMemoryBarrierWithGroupSync();
    if (lane == 0u) {
        uint total = 0u, at = 0u;
        for (uint i = 0u; i < 64u; i++) total += countbits(masks[i]);
        if (total != 0u) {
            InterlockedAdd(words[params.lists - 1u], total + 1u, at);
            at += params.entries;
            if (at + total < params.end) words[at] = total;
            else at = 0u;
        }
        words[params.lists + group.y * params.size.x + group.x] = at;
        list = at;
    }
    GroupMemoryBarrierWithGroupSync();
    if (list == 0u || mask == 0u) return;
    uint at = list + 1u;
    for (uint i = 0u; i < lane; i++) at += countbits(masks[i]);
    for (; mask != 0u; mask &= mask - 1u) {
        words[at] = first + firstbitlow(mask);
        at++;
    }
}
