#include "native.slang"
// The tiles of the view the search of mesh_blend.comp takes: those within
// the reach of a seam, where two neighbouring pixels belong to surfaces of
// different groups that meet within the width of the blend in the world.
// Three steps over the tiles, by params.step:
//   TILES_MARK: a group per tile, a thread per pixel: the reach in tiles of
//               the seams of the tile, + 1 (0: none).
//   TILES_ROWS: a thread per tile: the largest reach of the tiles of its row
//               that reach it.
//   TILES_LIST: a thread per tile: listed when a tile of its column reaches
//               it with what reached that one along its row.
#include "mesh_blend.slang"

[[vk::binding(SLOT_PASS6, 0)]] RWStructuredBuffer<uint> tiles : register(MIRAI_REGISTER(u, SLOT_PASS6), space0);

groupshared uint tile_reach;

// The reach in pixels of a seam between a pixel and its neighbour q, or 0
// where they do not make one: a neighbour of another group, at least one taking
// part, whose surfaces are within the width of the blend in the world.
float seam_reach(Sample self, int2 q) {
    if (!inside(q)) return 0.0;
    Sample other = sample_at(q);
    if (other.id == 0u || same_group(other.data, self.data)) return 0.0;
    float depth = min(self.depth, other.depth);
    float width = seam_width(pair_width(self.data, other.data), depth);
    if (length(other.position - self.position) > width) return 0.0;
    // A pixel nearer than the seam spans less of the world: what the width reaches there.
    float nearest = max(depth - width, 1e-3);
    return seam_radius(width, nearest);
}

[shader("compute")]
[numthreads(TILE, TILE, 1)]
void main(uint3 group : SV_GroupID, uint3 local : SV_GroupThreadID, uint3 id : SV_DispatchThreadID) {
    uint2 size = uint2(params.tiles_x, params.tiles_y);
    if (params.step == TILES_MARK) {
        uint index = local.y * TILE + local.x;
        if (index == 0u) tile_reach = 0u;
        GroupMemoryBarrierWithGroupSync();
        int2 p = int2(group.xy * TILE + local.xy);
        if (inside(p)) {
            Sample self = sample_at(p);
            // Either side alone may supply the width. Only marked pixels probe neighbours.
            if (self.data.width > 0.0) {
                float x = max(seam_reach(self, p + int2(1, 0)), seam_reach(self, p - int2(1, 0)));
                float y = max(seam_reach(self, p + int2(0, 1)), seam_reach(self, p - int2(0, 1)));
                float reach = max(x, y);
                if (reach > 0.0) InterlockedMax(tile_reach, uint(ceil(reach / float(TILE))) + 1u);
            }
        }
        GroupMemoryBarrierWithGroupSync();
        if (index == 0u) tiles[reach_word(group.y * size.x + group.x)] = tile_reach;
        return;
    }
    int2 t = int2(id.xy);
    if (any(t >= int2(size))) return;
    if (params.step == TILES_ROWS) {
        uint widest = 0u;
        for (int d = -TILE_REACH_MAX; d <= TILE_REACH_MAX; d++) {
            int x = t.x + d;
            if (x < 0 || x >= int(size.x)) continue;
            uint reach = tiles[reach_word(uint(t.y) * size.x + uint(x))];
            if (int(reach) > abs(d)) widest = max(widest, reach);
        }
        tiles[rows_word(uint(t.y) * size.x + uint(t.x))] = widest;
        return;
    }
    for (int d = -TILE_REACH_MAX; d <= TILE_REACH_MAX; d++) {
        int y = t.y + d;
        if (y < 0 || y >= int(size.y)) continue;
        if (int(tiles[rows_word(uint(y) * size.x + uint(t.x))]) <= abs(d)) continue;
        uint slot;
        InterlockedAdd(tiles[ARGS_TILES], 1u, slot);
        InterlockedMax(tiles[ARGS_ROWS], slot / SEARCH_ROW + 1u);
        tiles[list_word(slot)] = uint(t.x) | (uint(t.y) << 16u);
        return;
    }
}
