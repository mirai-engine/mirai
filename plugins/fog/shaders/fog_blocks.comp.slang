#include "native.slang"
// Which blocks of the grid the eye sees (fog.fog_record), after their medium
// (fog_medium.comp): along each column, from the eye, what the media of this
// frame stop before each block, the glass of a surface besides; a block whose
// columns and those around them, which the integration blends with it, all
// let through less than e^-FOG_SEEN_DEPTH of the light behind it is not lit,
// whatever the frame before found. A block a local light reaches, or one
// that glows, is seen through more (FOG_BRIGHT_DEPTH): a lamp in it may be
// that much brighter than what lights the rest. Past the grid, its slices
// are seen as what lies behind its end is. A group for each column of blocks;
// its word gets FOG_BLOCK_SEEN, and past the grid it is made here. Each block
// the eye sees with a medium goes on the lists fog_lit_cut and fog_lit light
// (fog_cells.slang FOG_LIST_*); the cells of the other blocks of the grid get
// no light here, which they keep.
#include "fog.slang"
#define FOG_VOLUMES_SLOT SLOT_PASS3
#include "fog_cells.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

[[vk::binding(SLOT_PASS0, 0)]] Texture3D<float4> medium_now : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] [[vk::image_format("r32ui")]] RWTexture3D<uint> blocks : register(MIRAI_REGISTER(u, SLOT_PASS1), space0);
// fog.Gpu_Dispatch, which fog.fog_record empties before.
[[vk::binding(SLOT_PASS2, 0)]] RWStructuredBuffer<uint> dispatch : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS4, 0)]] [[vk::image_format("rgba16f")]] RWTexture3D<float4> light_now : register(MIRAI_REGISTER(u, SLOT_PASS4), space0);

// What lets this share through: e^-6.9 is 1e-3, and e^-11.5 1e-5.
static const float FOG_SEEN_DEPTH = 6.9;
static const float FOG_BRIGHT_DEPTH = 11.5;

// The columns a block blends with: its own and one more on each side.
#define FOG_SEEN_SIDE (FOG_BLOCK + 2u)
#define FOG_SEEN_COLUMNS (FOG_SEEN_SIDE * FOG_SEEN_SIDE)
// The front of each block of the grid along each of those columns, and its
// end: render.MEDIA_SLICES_MAX slices at most.
#define FOG_SEEN_FRONTS (128u / FOG_BLOCK + 1u)
groupshared float fog_fronts[FOG_SEEN_COLUMNS][FOG_SEEN_FRONTS];
// A bit for each block of the grid in the column that is lit.
groupshared uint fog_lit_blocks;

// A block onto a list, and the groups of its dispatch to cover it.
void fog_list_add(uint list, uint3 block) {
    uint at;
    InterlockedAdd(dispatch[FOG_DISPATCH_COUNT + list], 1u, at);
    InterlockedMax(dispatch[3u * list], min(at + 1u, FOG_LIST_ROW));
    InterlockedMax(dispatch[3u * list + 1u], at / FOG_LIST_ROW + 1u);
    blocks[fog_list_at(list, at)] = fog_block_index(block);
}

// What the glass of the volumes stops to `at` metres along the ray, of the
// colour it stops least of.
float fog_glass_least(Fog_Ray ray, float at) {
    if (fog.glass == 0u) return 0.0;
    float3 depth = glass_depth_to(ray, at);
    return min(depth.x, min(depth.y, depth.z));
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 thread : SV_GroupThreadID, uint index : SV_GroupIndex) {
    uint grid_blocks = fog_blocks_along(fog.grid.z);
    uint far_blocks = fog_blocks_along(fog.far);
    if (index == 0u) fog_lit_blocks = 0u;
    if (all(thread.xy < uint2(FOG_SEEN_SIDE, FOG_SEEN_SIDE))) {
        uint column_at = thread.x + FOG_SEEN_SIDE * thread.y;
        int2 column = clamp(int2(group.xy * FOG_BLOCK + thread.xy) - 1, int2(0), int2(fog.grid.xy) - 1);
        float2 uv = (float2(column) + 0.5) / float2(fog.grid.xy);
        // Metres along the ray of the column for each metre of depth.
        float stretch = length(view_ray(uv));
        Fog_Ray ray = fog_ray(uv);
        float depth = 0.0;
        float near = 0.0;
        for (uint z = 0u; z < fog.grid.z; z++) {
            if (z % FOG_BLOCK == 0u) {
                fog_fronts[column_at][min(z / FOG_BLOCK, FOG_SEEN_FRONTS - 1u)] = depth + fog_glass_least(ray, near * stretch);
            }
            float far = fog_slice_depth(float(z + 1u));
            depth += medium_now.Load(int4(column, int(z), 0)).a * (far - near) * stretch;
            near = far;
        }
        fog_fronts[column_at][min(grid_blocks, FOG_SEEN_FRONTS - 1u)] = depth + fog_glass_least(ray, near * stretch);
    }
    GroupMemoryBarrierWithGroupSync();
    for (uint b = index; b < grid_blocks + far_blocks; b += MIRAI_GROUP_X * MIRAI_GROUP_Y) {
        uint front = min(min(b, grid_blocks), FOG_SEEN_FRONTS - 1u);
        float least = FLT_MAX;
        for (uint c = 0u; c < FOG_SEEN_COLUMNS; c++) least = min(least, fog_fronts[c][front]);
        uint3 at = uint3(group.xy, b);
        uint word = b < grid_blocks ? blocks[at] : (fog_sun_lights() ? FOG_BLOCK_MEDIUM : 0u);
        float most = (word & (FOG_BLOCK_LOCAL | FOG_BLOCK_GLOWS)) != 0u ? FOG_BRIGHT_DEPTH : FOG_SEEN_DEPTH;
        if ((word & FOG_BLOCK_MEDIUM) != 0u && least < most) word |= FOG_BLOCK_SEEN;
        blocks[at] = word;
        if (b < grid_blocks && (word & (FOG_BLOCK_MEDIUM | FOG_BLOCK_SEEN)) == (FOG_BLOCK_MEDIUM | FOG_BLOCK_SEEN)) {
            InterlockedOr(fog_lit_blocks, 1u << b);
            fog_list_add(FOG_LIST_LIT, at);
            if ((word & FOG_BLOCK_SHADOWED) != 0u && frame.light_nodes != 0u) fog_list_add(FOG_LIST_CUT, at);
        }
    }
    GroupMemoryBarrierWithGroupSync();
    // A thread for each cell of a block.
    uint3 cell = uint3(group.xy * FOG_BLOCK, 0u) + uint3(index & 3u, (index >> 2u) & 3u, index >> 4u);
    if (any(cell.xy >= fog.grid.xy)) return;
    for (uint b = 0u; b < grid_blocks; b++) {
        uint3 id = uint3(cell.xy, b * FOG_BLOCK + cell.z);
        if ((fog_lit_blocks & (1u << b)) == 0u && id.z < fog.grid.z) light_now[id] = float4(0.0);
    }
}
