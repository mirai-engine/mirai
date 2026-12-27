// What the raster passes of the water share (render/water.odin).
#ifndef MIRAI_WATER_PASS_SLANG
#define MIRAI_WATER_PASS_SLANG
#include "glass_pass.slang"
#include "glass_surface_pack.slang"

#ifdef GLASS_POINTS
[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float4> opaque_z : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS8, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS8), space0);

uint water_surface_of(uint instance) {
    uint i = 0u;
    [loop]
    while (i + 1u < params.waters && water_row(i).y != instance) i++;
    return i;
}

// Whether a fragment of the water shows at pixel p, at z of the raster: in
// front of the opaque scene, out of every dry room, and by its inside face only
// from within it (leaving), as glass_layer.frag keeps the layers.
bool water_shows(Raster_Input input, int2 p, float z, out bool leaving) {
    leaving = raster_back(input);
    if (!(z > opaque_z.Load(int3(p, 0)).r)) return false;
    if (behind_layer(fragment_depth(input), depth_distance(opaque_depth_at(g_depth, p)))) return false;
    bool medium = input.in_instance + 1u == params.medium;
    if (medium && solid_cut_contains(params.cuts, input.in_world)) return false;
    return !leaving || (medium && params.can_exit != 0u);
}
#endif
#endif
