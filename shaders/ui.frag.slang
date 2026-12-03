#include "native.slang"
#define MIRAI_NO_INSTANCES
//! per surface program preview
// world: a panel placed in the scene, which the scene may hide.
//! constant world MIRAI_UI_WORLD

#include "material_raster.slang"
#include "display.slang"
#include "studio.slang"
#include "ui_shape.slang"
#include <ui_programs.slang>
#include "overlay.slang"
[[vk::binding(SLOT_PASS3, 0)]] Texture2D<float4> scene_depth : register(MIRAI_REGISTER(t, SLOT_PASS3), space0); // of a panel in the world: linear depth of the visible surface
struct Params_Block {
    float2 viewport; // of the panel pass: the output, in pixels
    uint shape_base, shape_count;
    // Of a panel in the world.
    float4 origin;   // w = 1 to hide the panel behind the scene
    float4 right;
    float4 down;
};
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS4, 0)]] StructuredBuffer<Ui_Shape> ui_shapes : register(MIRAI_REGISTER(t, SLOT_PASS4), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> font_atlas : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float4> thumbnails : register(MIRAI_REGISTER(t, SLOT_PASS2), space0); // previews of assets, premultiplied alpha

// A fixed studio, independent of the scene's lights, exposure and GI. Uses the
// same material evaluation, normal mapping and BRDF as scene surfaces, with
// an analytic environment: no offscreen targets, reflection rays or new binds.
float4 material_preview(uint index, float2 coord) {
    float2 xy = (coord * 2.0 - 1.0) / 0.92;
    float radius2 = dot(xy, xy);
    float edge = max(fwidth(radius2), 1e-4);
    float coverage = 1.0 - smoothstep(1.0 - edge, 1.0, radius2);
    float3 n = normalize(float3(xy.x, -xy.y, sqrt(max(1.0 - radius2, 1e-4))));
    float3 position = n;
    float2 uv = float2(atan2(n.x, n.z) / (2.0 * PI) + 0.5, acos(clamp(n.y, -1.0, 1.0)) / PI);
    Material m = material_row(index);
    // The tangent of the sphere along u, the direction its longitude grows in;
    // the bitangent cross(n, tangent) points up its v, towards the top of the image.
    float3 sphere = n;
    float4 tangent = float4(normalize(float3(n.z, 0.0, -n.x) + float3(1e-6, 0.0, 0.0)), 1.0);
    if (material_has(m.textures[MATERIAL_MAP_NORMAL])) {
        n = tangent_frame_normal(n, tangent, material_map_normal(m, uv, uv, float2(0.0), false));
        if (n.z < 0.0) n = normalize(float3(n.xy, 1e-3));
    }
    Mirai_Surface_Context ctx = material_context(position, n, sphere, tangent, uv, uv, float2(0), false);
    ctx.position_dx = ddx(position); ctx.position_dy = ddy(position);
    Material_Sample values = material_sample(m, ctx, float3(1), float3(0), n);
    values.roughness = specular_antialiasing(n, values.roughness);
    if (values.layers.coat > 0.0) values.layers.coat_roughness = specular_antialiasing(values.layers.coat_normal, values.layers.coat_roughness);
    values.emission = studio_emission(sample_emission(values, values.layers.coat_normal.z), values.emission_relative);
    float3 radiance = studio_radiance(position, n, float3(0, 0, 1), m, values);
    if (m.alpha_mode == ALPHA_MASK) coverage *= values.alpha >= m.alpha_cutoff ? 1.0 : 0.0;
    coverage *= preview_alpha(m, values);
    return float4(studio_display(radiance), coverage);
}

// The alpha that, blended in display space as the UI blends, gives what the
// coverage of a glyph gives blended in linear light over the opposite
// luminance: the correction of Skia, without its added contrast. The UI does
// not know what is under the text; with it light text on a dark panel keeps
// its weight. ui.TEXT_GAMMA holds the same gamma for the tests.
static const float TEXT_GAMMA = 2.2;
float glyph_alpha(float coverage, float3 color) {
    float luminance = dot(pow(saturate(color), TEXT_GAMMA), float3(0.2126, 0.7152, 0.0722));
    float src = pow(luminance, 1.0 / TEXT_GAMMA);
    float dst = 1.0 - src;
    if (abs(src - dst) < 1.0 / 256.0) return coverage;
    float blended = pow(luminance * coverage + pow(dst, TEXT_GAMMA) * (1.0 - coverage), 1.0 / TEXT_GAMMA);
    return saturate((blended - dst) / (src - dst));
}

// A node colored by a ui program, cut to its rounded corners. With an image
// (stroke.y: its texture plus one, fill2: its part), the color of the node is
// the image tinted by fill.
float4 ui_program_color(float2 p, Ui_Shape shape) {
    float distance = ui_rounded_distance(p, shape.bounds, shape.radii);
    float coverage = saturate(0.5 - distance / max(fwidth(distance), 1e-4));
    Mirai_Ui_Context ctx;
    ctx.size = shape.bounds.zw;
    ctx.uv = (p - shape.bounds.xy) / max(shape.bounds.zw, float2(1e-4));
    ctx.color = shape.fill;
    float2 uv = shape.fill2.xy + ctx.uv * shape.fill2.zw;
    float2 dx = ddx(uv), dy = ddy(uv);
    uint image = asuint(shape.stroke.y);
    if (image != 0u) {
        float4 c = mirai_sample_texture_grad(image - 1u, uv, dx, dy);
        ctx.color *= float4(linear_to_srgb(c.rgb), c.a);
    }
    ctx.time = frame.time.x;
    float4 packed[16];
    for (uint i = 0u; i < 16u; ++i) packed[i] = float4(0.0);
    packed[0] = shape.params;
    float4 color = mirai_evaluate_ui(asuint(shape.stroke.x), packed, ctx);
    return float4(color.rgb, saturate(color.a) * coverage);
}

// An image of the texture table whose alpha, or luminance times alpha, cuts
// the fill of a rounded rectangle (ui.draw_image_mask): the part of the image
// in stroke, the texture in the bits of params.x, and of a fill of one color a
// blur in params.z, which samples a coarser level of the image.
float4 ui_mask_color(float2 p, Ui_Shape shape) {
    float distance = ui_rounded_distance(p, shape.bounds, shape.radii);
    float coverage = saturate(0.5 - distance / max(fwidth(distance), 1e-4));
    float2 uv = shape.stroke.xy + (p - shape.bounds.xy) / max(shape.bounds.zw, float2(1e-4)) * shape.stroke.zw;
    float spread = shape.params.w < 0.5 ? 1.0 + max(shape.params.z, 0.0) / max(length(ddx(p)), 1e-4) : 1.0;
    float2 dx = ddx(uv) * spread, dy = ddy(uv) * spread;
    uint texture = asuint(shape.params.x);
    float4 c = mirai_sample_texture_grad(texture & 0x3fffffffu, uv, dx, dy);
    float mask = (texture & 0x40000000u) != 0u ? dot(linear_to_srgb(c.rgb), float3(0.2126, 0.7152, 0.0722)) * c.a : c.a;
    float4 fill = ui_fill_color(p, shape);
    return float4(fill.a > 1e-6 ? fill.rgb / fill.a : float3(0.0), fill.a * saturate(mask) * coverage);
}

struct Stage_Input {
    [[vk::location(0)]] float4 in_color : TEXCOORD0;
    [[vk::location(1)]] float2 in_uv : TEXCOORD1;
    [[vk::location(2)]] nointerpolation uint in_material : TEXCOORD2;
    [[vk::location(3)]] float in_depth : TEXCOORD3; // of a panel in the world
    float4 pixel : SV_Position;
};
struct Stage_Output {
    [[vk::location(0)]] float4 out_color : SV_Target0;
};
[shader("fragment")]
Stage_Output main(Stage_Input input) {
    Stage_Output output;
    if (MIRAI_UI_WORLD && params.origin.w > 0.5 && overlay_occluded(scene_depth, input.pixel.xy / params.viewport, input.in_depth)) discard;
    if ((input.in_material & 0x20000000u) != 0u && (input.in_material & 0xc0000000u) == 0u) {
        uint index = input.in_material & 0x1fffffffu;
        if (index < params.shape_count) {
            Ui_Shape shape = ui_shapes[params.shape_base + index];
            output.out_color = (shape.params.y > 2.5 ? ui_mask_color(input.in_uv, shape) : ui_shape_color(input.in_uv, shape)) * input.in_color;
        } else output.out_color = float4(0.0);
    } else if ((input.in_material & 0xf0000000u) == 0x10000000u) {
        uint index = input.in_material & 0x0fffffffu;
        output.out_color = index < params.shape_count ? ui_program_color(input.in_uv, ui_shapes[params.shape_base + index]) * input.in_color : float4(0.0);
    } else if (input.in_material == 1u) {
        float coverage = font_atlas.SampleLevel(linear_sampler, input.in_uv, 0.0).r;
        output.out_color = float4(input.in_color.rgb, input.in_color.a * glyph_alpha(coverage, input.in_color.rgb));
    } else if (input.in_material == 2u) {
        // A preview is shown smaller than it is stored: four taps cover the pixel.
        float2 dx = ddx(input.in_uv) * 0.25;
        float2 dy = ddy(input.in_uv) * 0.25;
        float4 c = thumbnails.SampleLevel(linear_sampler, input.in_uv - dx - dy, 0.0)
               + thumbnails.SampleLevel(linear_sampler, input.in_uv + dx - dy, 0.0)
               + thumbnails.SampleLevel(linear_sampler, input.in_uv - dx + dy, 0.0)
               + thumbnails.SampleLevel(linear_sampler, input.in_uv + dx + dy, 0.0);
        c *= 0.25;
        output.out_color = float4(c.a > 0.0 ? c.rgb / c.a : float3(0.0), c.a) * input.in_color;
    } else if ((input.in_material & 0x80000000u) != 0u) {
        output.out_color = material_preview(input.in_material & 0x7fffffffu, input.in_uv) * input.in_color;
    } else if ((input.in_material & 0x40000000u) != 0u) {
        // An image of the texture table, filtered over the pixel and shown as
        // the display color it stores.
        float4 c = mirai_sample_texture_grad(input.in_material & 0x3fffffffu, input.in_uv, ddx(input.in_uv), ddy(input.in_uv));
        output.out_color = float4(linear_to_srgb(c.rgb), c.a) * input.in_color;
    } else {
        output.out_color = input.in_color;
    }
    return output;
}
