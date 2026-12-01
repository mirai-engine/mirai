#include "native.slang"
// The raster of the maps of the lights (maps.slang), of depth alone. tested:
// of a masked material, whose mask map alone decides its pixels.
//! variant tested MIRAI_TESTED=1
#ifdef MIRAI_TESTED
#define MATERIAL_RASTER
#include "scene.slang"
struct Stage_Input {
    [[vk::location(0)]] nointerpolation uint2 in_material : TEXCOORD0;
    [[vk::location(1)]] float2 in_uv : TEXCOORD1;
};

[shader("fragment")]
void main(Stage_Input input) {
    Material m = material_row_given(input.in_material.x, input.in_material.y);
    if (!material_covers(m, material_mask(m, input.in_uv, input.in_uv, float2(0.0)))) discard;
}
#else
[shader("fragment")]
void main() {}
#endif
