#include "native.slang"
// The raster of the visibility target (visibility.slang): the copy and the
// triangle nearest at each pixel, by the depth test. Without `tested` nothing
// is discarded, so what is hidden is left out before it runs; tested: of a
// masked material, whose mask map alone decides its pixels, or of what fades.
//! variant tested MIRAI_TESTED=1
#ifdef MIRAI_TESTED
#define MATERIAL_RASTER
#endif
#include "scene.slang"

#ifdef MIRAI_TESTED
struct Stage_Input {
    [[vk::location(0)]] nointerpolation uint2 in_id : TEXCOORD0;
    [[vk::location(1)]] nointerpolation uint3 in_material : TEXCOORD1;
    [[vk::location(2)]] float2 in_uv : TEXCOORD2;
};

[shader("fragment")]
uint2 main(Stage_Input input, float4 pixel : SV_Position, uint primitive : SV_PrimitiveID) : SV_Target0 {
    if (input.in_material.z != 0u && fade_pixel_left(uint2(pixel.xy), float(input.in_material.z) / 65535.0)) discard;
    Material m = material_row(input.in_material.x, input.in_material.y);
    if (m.alpha_mode == ALPHA_MASK && !material_covers(m, material_mask(m, input.in_uv, input.in_uv, float2(frame.texturing.x)))) discard;
    return uint2(input.in_id.x, input.in_id.y + primitive);
}
#else
struct Stage_Input {
    [[vk::location(0)]] nointerpolation uint2 in_id : TEXCOORD0;
};

[shader("fragment")]
[earlydepthstencil]
uint2 main(Stage_Input input, uint primitive : SV_PrimitiveID) : SV_Target0 {
    return uint2(input.in_id.x, input.in_id.y + primitive);
}
#endif
