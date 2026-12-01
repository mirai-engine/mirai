#include "native.slang"
// The tiles of a Surface program (program_tiles.comp), two triangles each.
#include "common.slang"
[[vk::binding(SLOT_FRAME, 0)]] ConstantBuffer<Frame_Data> frame : register(MIRAI_REGISTER(b, SLOT_FRAME), space0);
[[vk::binding(SLOT_PASS0, 0)]] StructuredBuffer<uint> program_tiles : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);

[shader("vertex")]
float4 main(uint vertex_id : SV_VulkanVertexID, uint instance_id : SV_VulkanInstanceID) : SV_Position {
    uint tile = program_tiles[instance_id];
    // Corners 0 1 2 and 2 1 3 of the tile, two bits each.
    uint corner = (0xda4u >> (vertex_id * 2u)) & 3u;
    float2 pixel = float2((tile & 0xffffu) + (corner & 1u), (tile >> 16u) + (corner >> 1u)) * float(PROGRAM_TILE);
    float2 ndc = min(pixel, frame.resolution) * frame.inv_resolution * 2.0 - 1.0;
    return float4(ndc.x, -ndc.y, 0.0, 1.0);
}
