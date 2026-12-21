//! mirai needs nested_views
#include "native.slang"
// The light around a point of a medium (media_ambient) at each corner of the
// 2 x 2 x 1 cells of the grid (fog.fog_record), at the front of its slice on
// the view or on what is drawn there if nearer, where a block the eye sees
// with a medium meets it: the cells of fog_lit take it between the corners
// around them, as it changes over more than two cells, so the light goes on
// across them without a step.
#include "media.slang"
#define FOG_VOLUMES_SLOT SLOT_PASS2
#define FOG_DEPTH
[[vk::binding(SLOT_PASS6, 0)]] Texture2D<float4> linear_depth : register(MIRAI_REGISTER(t, SLOT_PASS6), space0);
#include "fog_cells.slang"
#define MIRAI_GROUP_X 4
#define MIRAI_GROUP_Y 4
#define MIRAI_GROUP_Z 4

// rgb the light around, a 1 where a block wants it; 0 elsewhere.
[[vk::binding(SLOT_PASS0, 0)]] [[vk::image_format("rgba16f")]] RWTexture3D<float4> around_now : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS3, 0)]] Texture3D<uint> blocks : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 c : SV_DispatchThreadID) {
    if (any(c > fog_around_cells())) return;
    int3 count = int3(fog_blocks_along(fog.grid.x), fog_blocks_along(fog.grid.y), fog_blocks_along(fog.grid.z));
    bool wanted = false;
    [unroll]
    for (uint k = 0u; k < 8u; k++) {
        // The blocks of the cells on each side of the corner.
        int3 cell = int3(c * uint3(2u, 2u, 1u)) - int3(int(k & 1u), int((k >> 1u) & 1u), int(k >> 2u));
        int3 b = cell / int(FOG_BLOCK);
        if (any(cell < 0) || any(b >= count)) continue;
        uint word = blocks.Load(int4(b, 0));
        wanted = wanted || (word & (FOG_BLOCK_MEDIUM | FOG_BLOCK_SEEN)) == (FOG_BLOCK_MEDIUM | FOG_BLOCK_SEEN);
    }
    if (!wanted) {
        around_now[c] = float4(0.0);
        return;
    }
    uint3 corner = c * uint3(2u, 2u, 1u);
    float2 uv = float2(corner.xy) / float2(fog.grid.xy);
    // A corner behind a wall would take the light of the other side of it.
    float depth = fog_slice_depth(float(corner.z));
    int2 p = clamp(int2(uv * frame.resolution), int2(0), int2(frame.resolution) - 1);
    float raw = linear_depth.Load(int3(p, 0)).r;
    if (!depth_empty(raw)) depth = min(depth, depth_distance(raw));
    float3 around = media_ambient(position_from_depth(uv, depth), -view_direction(uv));
    around_now[c] = float4(finite_or_zero(around), 1.0);
}
