[[vk::binding(VIS_BIN_SLOT, 0)]] StructuredBuffer<uint> bins : register(MIRAI_REGISTER(t, VIS_BIN_SLOT), space0);
// tiled: the lanes of the group are the pixels of a tile of 8x8, each four in
// a row those of a square of 2x2 (direct_group_pixel).
bool visibility_pixel(uint3 group, uint lane, out uint2 pixel, out bool tiled) {
    pixel = 0u;
    tiled = true;
#ifndef MIRAI_HAS_SURFACE_PROGRAM
    // With rows alone the ordinary 8x8 screen grid is already one bin.
    if (params.programs == 0u) {
        pixel = uint2(direct_group_pixel(group.xy, lane));
        if (any(pixel >= uint2(frame.resolution))) return false;
    } else
#endif
    {
        uint block = group.x + group.y * 65535u;
        uint tiles = bins[params.program];
        uint base = bins[4u * params.programs + params.program];
        uint offset = block;
        tiled = block < tiles;
        if (!tiled) {
            uint index = (block - tiles) * 64u + lane;
            if (index >= bins[params.programs + params.program]) return false;
            offset = tiles + index;
        }
        uint entry = bins[base + offset];
        pixel = uint2(entry & 0x3fffu, entry >> 14u);
        if (tiled) pixel += uint2(direct_group_pixel(0u, lane));
    }
    return true;
}
