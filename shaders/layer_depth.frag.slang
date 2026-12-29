#include "native.slang"
// Where the nearest surface of a layer lies, the water or the glass of a view
// (render/water.odin): its linear depth, with which solid it is of and whether
// the view leaves it there in its last bits (layer_tagged). It evaluates no
// material but its row: what a surface covers of its pixel, layer.frag weighs.
#define GLASS_LIGHT
#define GLASS_POINTS
#define MIRAI_NO_SHADOW_RAYS
#include "raster.slang"
#include "layer_pass.slang"

[shader("fragment")]
float main(Raster_Input input, float4 pixel_position : SV_Position, bool front_facing : SV_IsFrontFace) : SV_Target0 {
    input = raster_facing(input, front_facing);
    Material m = fragment_material(input);
    bool leaving;
    if (!layer_shows(input, m, int2(pixel_position.xy), pixel_position.z, leaving)) discard;
    return layer_tagged(fragment_depth(input), material_solid(m) ? layer_solid_of(input.in_instance) : LAYER_NONE, leaving);
}
