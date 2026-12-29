// What the raster passes of a layer that draw it at its nearest share (render/water.odin).
#ifndef MIRAI_LAYER_PASS_SLANG
#define MIRAI_LAYER_PASS_SLANG
#include "glass_pass.slang"

[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float4> opaque_z : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS8, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS8), space0);

// Whether a fragment of the layer shows at pixel p, at z of the raster: glass
// in front of the opaque scene and of the water, out of every dry room, by a face its material
// shows or, from within the solid the camera may be in, by its inside face (leaving).
bool layer_shows(Raster_Input input, Material m, int2 p, float z, out bool leaving) {
    leaving = false;
    // Strict reverse-Z against the original D32: the private one of the pass selects the nearest survivor.
    if (!(m.transmission > 0.0) || !(z > opaque_z.Load(int3(p, 0)).r)) return false;
    if (behind_layer(fragment_depth(input), depth_distance(opaque_depth_at(g_depth, p)))) return false;
    if (behind_layer(fragment_depth(input), water_behind(p))) return false;
    bool medium = input.in_instance + 1u == params.medium;
    if (medium && solid_cut_contains(params.cuts, input.in_world)) return false;
    if (fragment_blended(input, m)) return true;
    leaving = medium && params.can_exit != 0u && m.alpha_mode == ALPHA_BLEND && material_solid(m);
    return leaving;
}
#endif
