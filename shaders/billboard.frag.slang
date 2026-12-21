#include "native.slang"
#include "scene.slang"
#include "billboards.slang"
// The color of a quad or a ribbon: its color by the texel of its texture,
// lit by nothing, as the view is exposed, brighter by 1 + its emission; it
// fades over `soft` metres before what is behind it and the camera. Each
// pass draws one glass interval. Radiance is premultiplied:
// an additive one adds it, another covers what is behind by its alpha. The
// second target is the share of the pixel covered, which TAA reads.
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> scene_depth : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float4> glass_depth : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS3, 0)]] Texture3D<float4> media : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);
#include "blend_depth.slang"

struct Stage_Output {
    [[vk::location(0)]] float4 out_color : SV_Target0;
    [[vk::location(1)]] float4 out_coverage : SV_Target1;
};

[shader("fragment")]
Stage_Output main(Billboard_Varyings input) {
    int2 pixel = int2(input.position.xy);
    float depth = view_depth(input.world);
    float from;
    if (!blend_side(params.pass, pixel, depth, from)) discard;
    float fade = 1.0;
    float soft = input.emission_soft.y;
    if (soft > 0.0) {
        float scene = scene_depth.Load(int3(pixel, 0)).r;
        fade = saturate((depth - frame.camera_position.w) / soft);
        if (!depth_empty(scene)) fade *= saturate((depth_distance(scene) - depth) / soft);
    }
    uint texture = input.bits & ((1u << BILLBOARD_TEXTURE_BITS) - 1u);
    float4 texel = texture != 0u ? material_textures[mirai_nonuniform(texture - 1u)].SampleBias(material_sampler, input.uv, frame.texturing.x) : float4(1.0);
    float alpha = saturate(input.color.a * texel.a * fade);
    if (alpha <= 0.0) discard;
    bool additive = (input.bits & BILLBOARD_ADDITIVE) != 0u;
    float3 radiance = emission_render_units(input.color.rgb * texel.rgb * (1.0 + input.emission_soft.x), true);
    Media_Between medium = blend_media(media, params.media, pixel, input.world, from);
    radiance = radiance * medium.kept + (additive ? float3(0.0) : medium.sent);
    Stage_Output output;
    output.out_color = float4(radiance * alpha, additive ? 0.0 : alpha);
    output.out_coverage = float4(additive ? saturate(alpha * luminance(radiance)) : alpha, 0.0, 0.0, 0.0);
    return output;
}
