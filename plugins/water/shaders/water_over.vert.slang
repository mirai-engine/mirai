#include "native.slang"
// The view at the near plane in cells, those the line of a surface may cross (water_over.frag): the
// depth test of the Blend stage lets every pixel through, and the pass finds the scene behind itself. The
// surface is found back once a corner here, so a pixel does it only near the line.
#define WATER_STAGE
#include "scene.slang"
#include "water.slang"

static const uint2 OVER_CELLS = uint2(48u, 27u); // water.OVER_CELLS

struct Stage_Output {
    float4 position : SV_Position;
};

// Whether the line of a surface may show in a cell.
bool shown(uint2 cell) {
    float3 lens[4];
    for (uint i = 0u; i < 4u; i++) {
        float2 uv = float2(cell + uint2(i & 1u, i >> 1u)) / float2(OVER_CELLS);
        lens[i] = view_origin(uv) + view_ray(uv) * frame.camera_position.w;
    }
    for (uint i = 0u; i < water.count; i++) {
        if (water_crosses(bodies[i], bodies[i].surface.y == MEDIA_PLANE, lens, int(i) == water.band_body)) return true;
    }
    return false;
}

[shader("vertex")]
Stage_Output main(uint vertex_id : SV_VulkanVertexID) {
    Stage_Output output;
    uint index = vertex_id / 6u, corner = vertex_id % 6u;
    uint2 cell = uint2(index % OVER_CELLS.x, index / OVER_CELLS.x);
    if (corner > 2u) corner = corner == 5u ? 3u : 5u - corner; // 0 1 2, 2 1 3
    float2 uv = float2(cell + uint2(corner & 1u, corner >> 1u)) / float2(OVER_CELLS);
    // Behind the near plane: clipped whole.
    output.position = shown(cell) ? float4(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, 1.0, 1.0) : float4(0.0, 0.0, -1.0, 1.0);
    return output;
}
