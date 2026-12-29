#include "native.slang"
//! per surface program =opaque
//! specialize
// Lit views need neither debug outputs nor subsurface diffusion.
//! constant lit MIRAI_VIS_LIT
//! constant unshadowed MIRAI_VIS_LIGHT_FAST
//! constant directional MIRAI_VIS_DIRECTIONAL
//! constant decals MIRAI_DECALS
//! constant listed MIRAI_VIS_LISTED
//! constant dry MIRAI_DRY_VIEW
// even: no water the view can meet changes from place to place.
//! constant even MIRAI_MEDIA_EVEN
//! constant unlayered MIRAI_MATERIAL_NO_LAYERS
// Coat and unlit only. Program bins also require simple vertex and row inputs.
//! constant simple MIRAI_VIS_SIMPLE
#define MIRAI_INDEPENDENT_PIXELS
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1
#define MIRAI_VIS_SHADE
#define MIRAI_TEXTURE_FEEDBACK
#define MATERIAL_GRADIENTS
#define MIRAI_BATCHES
// The local lights of a bin (render.Visibility_Lights). Directional: none, or
// with listed the few lamps of a scene without shadowed ones. Listed: each that
// reaches the pixel by itself. Neither: the walk of the tree, whose held groups
// (light_walk) cost every thread their private memory.
// Directional bins may still read the sun and temporal marks of the points.
#define MIRAI_VIS_UNSAMPLED MIRAI_VIS_DIRECTIONAL
#define MIRAI_NO_LOCAL_LIGHTS (MIRAI_VIS_DIRECTIONAL && !MIRAI_VIS_LISTED)
// In directional bins the third bit skips sun shadows. In the others it skips shapes.
#define MIRAI_VIS_UNSHADOWED (MIRAI_VIS_DIRECTIONAL && MIRAI_VIS_LIGHT_FAST)
#define MIRAI_LIGHTS_UNSHAPED (MIRAI_VIS_DIRECTIONAL || MIRAI_VIS_LIGHT_FAST)
#include "raster.slang"
#include "vis_lighting.slang"
#ifdef MIRAI_HAS_SURFACE_PROGRAM
#define MIRAI_SIMPLE_INPUTS MIRAI_VIS_SIMPLE
#else
#define MIRAI_SIMPLE_INPUTS false
#endif
#define VIS_BIN_SLOT SLOT_PASS3
#include "vis_work.slang"
#include "vis_surface.slang"

// What a pixel shows the others of its quad; no plane where it holds no
// surface, and no coat normal where it holds no coat.
struct Quad_Pixel { float3 position, plane, normal, coat_normal; uint2 surface; }; // surface: its instance and its material

float3 quad_beside<let below : bool>(float3 value) {
    if (below) return QuadReadAcrossY(value);
    return QuadReadAcrossX(value);
}
uint2 quad_beside<let below : bool>(uint2 value) {
    if (below) return QuadReadAcrossY(value);
    return QuadReadAcrossX(value);
}

// The squares of the steps of the shading normal and of the coat's to the pixel
// beside, or below. None over an edge: it is off the plane of the triangle, its
// own triangle faces another way, or it is of another instance or material. The
// shading normals do not say: those of two sides of a steep bump are far apart.
// Every lane of the quad runs it; on a device without quads (rhi.Features
// compute_quads) each reads itself, and there are no steps.
float2 quad_step<let below : bool>(Quad_Pixel here) {
    float3 way = quad_beside<below>(here.position) - here.position;
    float3 plane = quad_beside<below>(here.plane);
    float3 normal = quad_beside<below>(here.normal) - here.normal;
    float3 coat = 0.0;
    if (!MIRAI_MATERIAL_NO_LAYERS) {
        float3 there_coat = quad_beside<below>(here.coat_normal);
        if (dot(here.coat_normal, here.coat_normal) > 0.0 && dot(there_coat, there_coat) > 0.0) {
            coat = there_coat - here.coat_normal;
        }
    }
    bool joined = abs(dot(way, here.plane)) <= 0.25 * length(way) && dot(here.plane, plane) > 0.5
        && all(quad_beside<below>(here.surface) == here.surface);
    return joined ? float2(dot(normal, normal), dot(coat, coat)) : 0.0;
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
[DerivativeGroupLinear]
void main(uint3 group : SV_GroupID, uint lane : SV_GroupIndex) {
    uint2 pixel;
    bool tiled;
    bool inside = visibility_pixel(group, lane, pixel, tiled);
    uint own = inside ? visibility.Load(int3(pixel, 0)) : 0u;
    Raster_Input input;
    float3 plane;
    Fragment f;
    Quad_Pixel shown = {};
    if (own != 0u) {
        f = visibility_surface(own, float2(pixel) + 0.5, input, plane);
        float3 coat_normal = (!MIRAI_MATERIAL_NO_LAYERS && f.values.layers.coat > 0.0)
            ? f.values.layers.coat_normal : 0.0;
        shown = { input.in_world, plane, f.normal, coat_normal, uint2(input.in_instance, input.in_material) };
    }
    // The steps of its quad, as the derivatives of a fragment. The lanes of a
    // tile all get here, those without a pixel too; loose pixels have no quad.
    // Anchoring ddx_fine makes Slang emit DerivativeGroupLinearKHR so Vulkan
    // guarantees SV_GroupIndex pairs 4-at-a-time into 2x2 quads; the zero weight
    // folds out of SPIR-V and MSL.
    float2 variance = 0.0;
    if (tiled) {
        variance = 0.25 * (quad_step<false>(shown) + quad_step<true>(shown)) + 0.0 * ddx_fine(shown.position.x);
    }
    if (!inside) return;
#ifndef MIRAI_HAS_SURFACE_PROGRAM
    if (own == 0u) {
        if (params.output >= 2u) { normal_out[pixel] = 0u; return; }
        image_out[pixel] = visibility_background(int2(pixel));
        return;
    }
#endif
    fragment_widen(f, variance);
    if (params.output >= 2u) {
        // Visibility_Output: simulation reads roughness, other readers see material flags.
        uint flags = params.output == 2u ? gbuffer_unorm(f.values.roughness, 8u)
                                        : surface_pixel(f.values, f.normal).bits;
        normal_out[pixel] = gbuffer_normal_pack(f.normal, flags);
        return;
    }
    image_out[pixel] = visibility_light(f, input, plane, int2(pixel));
}
