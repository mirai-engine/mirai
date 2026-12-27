#include "native.slang"
#include "mesh_blend.slang"
#include "halves.slang"

[[vk::binding(SLOT_PASS3, 0)]] [[vk::image_format("rgba16f")]]
RWTexture2D<float4> image_out : register(MIRAI_REGISTER(u, SLOT_PASS3), space0);
[[vk::binding(SLOT_PASS4, 0)]] StructuredBuffer<uint2> surfaces : register(MIRAI_REGISTER(t, SLOT_PASS4), space0);
[[vk::binding(SLOT_PASS6, 0)]] StructuredBuffer<uint> tiles : register(MIRAI_REGISTER(t, SLOT_PASS6), space0);

[shader("compute")]
[numthreads(TILE, TILE, 1)]
void main(uint3 group : SV_GroupID, uint3 local : SV_GroupThreadID) {
    uint slot = tile_slot(group.xy);
    if (slot >= tiles[ARGS_TILES]) return;
    uint2 c = surfaces[surface_slot(slot, local.xy)];
    if (c.x == UNCHANGED) return;
    int2 p = tile_pixel(tiles[list_word(slot)], local.xy);
    image_out[p] = float4(half_value(c.x & 0xffffu), half_value(c.x >> 16u),
                          half_value(c.y & 0xffffu), half_value(c.y >> 16u));
}
