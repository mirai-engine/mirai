#define MIRAI_NO_SHADOW_RAYS
#define SUN_SHADOW_SLOT SLOT_PASS8
#define MIRAI_RECT_LOBES
#if defined(MIRAI_VIS_SIMPLE) && !defined(MIRAI_HAS_SURFACE_PROGRAM)
#define MIRAI_VIS_SIMPLE_LAYERS MIRAI_VIS_SIMPLE
#else
#define MIRAI_VIS_SIMPLE_LAYERS false
#endif
#define MIRAI_VIS_SINGLE_WALK (MIRAI_MATERIAL_NO_LAYERS || MIRAI_VIS_SIMPLE_LAYERS)
#include "light_lists.slang"
#include "shadow_maps.slang"
#include "gbuffer.slang"
#include <extension_hooks.slang>
#include "pixel.slang"
#include "probe_light.slang"
struct Params_Block {
    uint program, quiet, programs, scale;
    uint sampled, gathered, contact, samples;
    float sun_radius;
    uint scatter, direct, meter;
    uint output, marks, decals, view;
    // Of projected_decals.slang, words of the bins: the rows of the decals and
    // the word of each tile; and those tiles, x under y << 16, none without decals.
    uint projected_rows, projected_lists, projected_low, projected_size;
};
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS6, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS6), space0);
[[vk::binding(SLOT_PASS2, 0)]] [[vk::image_format("r8")]]
RWTexture2D<float> out_marks : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS5, 0)]] [[vk::image_format("rgba16f")]]
RWTexture2D<float4> image_out : register(MIRAI_REGISTER(u, SLOT_PASS5), space0);
[[vk::binding(SLOT_BLAS_TRIANGLES, 0)]] [[vk::image_format("rgba16f")]]
RWTexture2D<float4> direct_out : register(MIRAI_REGISTER(u, SLOT_BLAS_TRIANGLES), space0);
// Three slices carry irradiance and distance, diffusion radii and reflected weight.
[[vk::binding(SLOT_TLAS_REFS, 0)]] [[vk::image_format("rgba16f")]]
RWTexture2DArray<float4> scatter : register(MIRAI_REGISTER(u, SLOT_TLAS_REFS), space0);
[[vk::binding(SLOT_BLAS_NODES, 0)]] [[vk::image_format("r32ui")]]
RWTexture2D<uint> normal_out : register(MIRAI_REGISTER(u, SLOT_BLAS_NODES), space0);
[[vk::binding(SLOT_MOTION, 0)]] [[vk::image_format("rg16f")]]
RWTexture2D<float2> motion_out : register(MIRAI_REGISTER(u, SLOT_MOTION), space0);
#include "vis_light.slang"
#include "compose.slang"

bool visibility_scatter() {
    // vis_bin.comp marks every pixel off the subsurface for the lit bins. The
    // others mark their own too: a view with one bin skips that pass.
    return !MIRAI_VIS_LIT && params.scatter != 0u;
}

float4 visibility_background(int2 p) {
    if (params.marks != 0u) out_marks[p] = 0.0;
    if (visibility_scatter()) scatter[int3(p, 0)] = float4(0.0, 0.0, 0.0, -1.0);
    if (params.output != 0u) normal_out[p] = 0u;
    if ((frame.flags & FRAME_FLAG_MOTION) != 0u) motion_out[p] = 0.0;
    if (params.direct == 1u) direct_out[p] = 0.0;
    return float4(compose_background(p, (float2(p) + 0.5) * frame.inv_resolution), 1.0);
}

float4 illuminate(int2 p, Pixel pixel, Gbuffer_Pixel g, float3 plane, float depth, float2 motion) {
    float2 uv = (float2(p) + 0.5) * frame.inv_resolution;
    bool unlit = (g.layers.bits & MATERIAL_LAYER_UNLIT) != 0u;
    // A lit bin runs only without a debug view, which the constant can say
    // without the read. AMD's Windows driver (RX 580, 31.0.21924) takes
    // `unlit && (MIRAI_VIS_LIT || ...)` for every pixel: test both apart.
    bool shown = MIRAI_VIS_LIT ? true : frame.debug_view == 0u;
    if (unlit && shown) {
        if (params.marks != 0u) out_marks[p] = 0.0;
        if (params.direct == 1u) direct_out[p] = 0.0;
        if (visibility_scatter()) scatter[int3(p, 0)] = float4(0.0, 0.0, 0.0, -1.0);
        Air_Between empty_air;
        return metered_color(compose_air(uv, pixel, finite_or_zero(g.emission), empty_air), g, 0.0, params.meter != 0u);
    }
    // Collapse the meter inputs before lighting. Keep the 0.01 cutoff and the GGX
    // alpha calculation in float. Shading holds the resulting lobe weights in mhalf.
    float reflectance = 0.0;
    if (params.meter != 0u && !unlit)
        reflectance = luminance(lerp(g.base_color, g.f0, g.metallic));
    // Reconstruct the points before expanding the surface into its BRDF lobes.
    bool gathered = params.gathered != 0u;
    Light_Points points = light_points(p, pixel.position, g, plane, depth, int(params.scale), gathered);
    Shading s = gbuffer_shading(g, pixel);
    mhalf occlusion = mhalf(saturate(g.occlusion));
    bool subsurface = !MIRAI_VIS_SINGLE_WALK && (g.layers.bits & MATERIAL_LAYER_SUBSURFACE) != 0u;
    bool scatters = subsurface && visibility_scatter();
    mhalf3 diffuse = s.diffuse;
    if (scatters) s.diffuse *= mhalf(1.0 - g.layers.subsurface);
    else if (subsurface) {
        // The default radius wraps a quarter cosine in the longest channel.
        float r = g.layers.subsurface_radius;
        float width = 0.5 * r / (r + MATERIAL_DEFAULT_SUBSURFACE_RADIUS);
        s.wrap = mhalf4(float4(width * saturate(g.layers.subsurface_color), g.layers.subsurface));
    }
    float3 lambert;
    float visible = 0.0;
    float3 direct;
    if (params.direct == 2u) {
        direct = direct_out[p].rgb;
        lambert = float3(0.0);
    } else {
        direct = vis_direct(p, pixel, depth, s, points, scatters, lambert, visible);
        if (params.direct == 1u) direct_out[p] = float4(direct, visible);
    }
    if (params.marks != 0u) out_marks[p] = points.changed ? 1.0 : 0.0;
    g.occlusion = float(occlusion);
    Indirect light = compose_indirect(p, depth, g, s, gathered, points.around,
                                      frame.debug_view == DEBUG_PROBES);
    Air_Between air;
    float3 color = compose_surface(uv, pixel, g, s, direct, light, air);
    if (visibility_scatter()) {
        float4 point = float4(0.0, 0.0, 0.0, -1.0);
        if (scatters) {
            float3 around = light.irradiance * occlusion_bounced(float3(diffuse), light.occlusion);
            point = float4(finite_or_zero(lambert + around) * air.kept, pixel.distance);
            float3 radius = g.layers.subsurface_radius * saturate(g.layers.subsurface_color);
            scatter[int3(p, 1)] = float4(radius, max(radius.x, max(radius.y, radius.z)));
            float3 weight = g.layers.subsurface * float3(diffuse) * subsurface_kept(s);
            scatter[int3(p, 2)] = float4(weight, 0.0);
        }
        scatter[int3(p, 0)] = point;
    }
    if (MIRAI_VIS_LIT) return metered_color(color, g, reflectance, params.meter != 0u);
    return surface_display(color, g, s, direct, light,
        frame.sun_direction.w > 0.5 ? visible : points.local.y, depth, motion, reflectance, params.meter != 0u);
}

float4 visibility_light(Fragment f, Raster_Input input, float3 plane, int2 p) {
    float2 motion = float2(0.0);
    if (!MIRAI_VIS_LIT && frame.debug_view == DEBUG_MOTION &&
        (frame.flags & FRAME_FLAG_MOTION) != 0u) {
        motion = visibility_motion(input.in_clip, input.in_prev_clip);
    }
    Pixel pixel;
    pixel.position = input.in_world;
    pixel.view = -f.to_camera;
    pixel.distance = eye_distance(input.in_world);
    Gbuffer_Pixel g = surface_pixel(f.values, f.normal);
    if (MIRAI_MATERIAL_NO_LAYERS) {
        g.layers = (Material_Layers)0;
        g.layers.bits = f.values.layers.bits & MATERIAL_LAYER_UNLIT;
    }
    if (MIRAI_VIS_SIMPLE_LAYERS) g.layers.bits &= MATERIAL_LAYER_COAT | MATERIAL_LAYER_UNLIT | MATERIAL_LAYER_STYLIZED;
    if (params.output != 0u) normal_out[p] = gbuffer_normal_pack(g.normal, g.bits);
    return illuminate(p, pixel, g, plane, opaque_depth_at(g_depth, p), motion);
}
