#include "native.slang"
//! per surface program mesh
// What the Gbuffer stage of an extension draws into the G-buffer with its own
// vertices (render.pass_gbuffer_pipeline), a fragment each: the scene is
// resolved once a pixel from the visibility target (resolve.frag).
// It reports the levels it samples of each texture (texture_feedback in scene.slang).
#define MIRAI_TEXTURE_FEEDBACK
#include "gbuffer_output.slang"

[shader("fragment")]
Stage_Output main(Raster_Input input, float4 pixel_position : SV_Position, bool front_facing : SV_IsFrontFace) {
    input = raster_facing(input, front_facing);
    if ((input.in_flags & RASTER_FLAG_FADING) != 0u && fade_pixel_left(uint2(pixel_position.xy), float(input.in_flags >> RASTER_FADE_SHIFT) / 65535.0)) discard;
    Fragment f = fragment_evaluate(input);
    // Blended surfaces are drawn after the scene is lit; the holes of a masked one show what is behind.
    if (!material_covers(f.material, f.values.alpha)) discard;
    float3 face = cross(ddx(input.in_world), ddy(input.in_world));
    face = dot(face, face) > 1e-30 ? normalize(face) : f.normal;
    return gbuffer_output(input, f, dot(face, f.to_camera) < 0.0 ? -face : face);
}
