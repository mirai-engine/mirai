#include "native.slang"
// Where the nearest surface of water of a view lies (render/water.odin): its
// linear depth, with whose surface it is and whether the view leaves the water
// there in its last bits (water_tagged). It evaluates no material: what a
// surface covers of its pixel, water.frag weighs. Like a layer of glass, the
// surface is cut where a dry room holds it, and shows its inside face only to
// a camera in it.
#define GLASS_LIGHT
#define GLASS_POINTS
#define MIRAI_WATER
#define MIRAI_NO_SHADOW_RAYS
#include "raster.slang"
#include "water_pass.slang"

[shader("fragment")]
float main(Raster_Input input, float4 pixel_position : SV_Position, bool front_facing : SV_IsFrontFace) : SV_Target0 {
    input = raster_facing(input, front_facing);
    bool leaving;
    if (!water_shows(input, int2(pixel_position.xy), pixel_position.z, leaving)) discard;
    return water_tagged(fragment_depth(input), water_surface_of(input.in_instance), leaving);
}
