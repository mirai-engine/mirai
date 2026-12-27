// The decals projected into a box (render/projected_decals.odin) over the mesh
// decals of a pixel. decal_tiles.comp lists for each tile those that reach a
// surface of it, the lower ones first; the lists and the rows are in the words
// after the bins of vis_work.slang, for a stage that has them.
#ifndef MIRAI_PROJECTED_DECALS_SLANG
#define MIRAI_PROJECTED_DECALS_SLANG
#include "decal_buffer.slang"

float4 projected_words(uint at) { return asfloat(uint4(bins[at], bins[at + 1u], bins[at + 2u], bins[at + 3u])); }

// place and smooth: of the surface, as in decal_apply. Its images are read
// with the gradients of the triangle, which end at its edges.
void projected_decals_blend(inout Decal_Layers layers, uint2 pixel, float3 place, float3 smooth, float3 to_camera) {
    uint2 size = uint2(params.projected_size & 0xffffu, params.projected_size >> 16u);
    // Before the first tile it wraps past the size.
    uint2 tile = pixel / PROJECTED_DECAL_TILE - uint2(params.projected_low & 0xffffu, params.projected_low >> 16u);
    if (any(tile >= size)) return;
    uint list = bins[params.projected_lists + tile.y * size.x + tile.x];
    if (list == 0u) return;
    uint count = bins[list];
    float sharper = exp2(frame.texturing.x);
    float3 dx = material_world_gradients[0] * sharper, dy = material_world_gradients[1] * sharper;
    for (uint i = 1u; i <= count; i++) {
        // render.Gpu_Projected_Decal
        uint at = params.projected_rows + bins[list + i] * PROJECTED_DECAL_WORDS;
        float4 x = projected_words(at), y = projected_words(at + 4u), z = projected_words(at + 8u);
        float3 local = float3(dot(x.xyz, place) + x.w, dot(y.xyz, place) + y.w, dot(z.xyz, place) + z.w);
        // A little past the box, so that rounding does not speckle a surface on its face.
        if (any(abs(local) > float3(0.5005))) continue;
        float4 color = projected_words(at + 12u), emission = projected_words(at + 16u);
        uint4 images = asuint(projected_words(at + 20u)); // color, normal map, writes
        float2 uv = local.xz + 0.5;
        float2 uv_dx = float2(dot(x.xyz, dx), dot(z.xyz, dx)), uv_dy = float2(dot(x.xyz, dy), dot(z.xyz, dy));
        color *= mirai_sample_texture_grad(images.x, uv, uv_dx, uv_dy);
        float fade = emission.a > 0.0 ? smoothstep(0.0, emission.a, abs(dot(smooth, normalize(y.xyz)))) : 1.0;
        float covered = saturate(color.a) * fade;
        if (!(covered > 0.0)) continue;
        if ((images.z & DECAL_WRITE_COLOR) != 0u) decal_over(layers.color, saturate(color.rgb), covered);
        if ((images.z & DECAL_WRITE_NORMAL) != 0u) {
            float2 xy = mirai_sample_texture_grad(images.y, uv, uv_dx, uv_dy).rg * 2.0 - 1.0;
            float3 tangent = x.xyz - smooth * dot(x.xyz, smooth);
            // At a grazing projection the U axis can point straight into the surface.
            if (dot(tangent, tangent) < dot(x.xyz, x.xyz) * 1e-8) tangent = cross(z.xyz, smooth);
            tangent = normalize(tangent);
            float side = dot(cross(smooth, tangent), z.xyz) < 0.0 ? -1.0 : 1.0;
            float3 mapped = tangent_frame_normal(smooth, float4(tangent, side), float3(xy, sqrt(max(1.0 - dot(xy, xy), 0.0))));
            decal_over(layers.normal, fragment_facing(mapped, to_camera) - smooth, covered);
        }
        if ((images.z & DECAL_WRITE_SURFACE) != 0u) {
            float4 surface = projected_words(at + 24u);
            decal_over(layers.surface, float3(surface.xy, 1.0), covered);
        }
        if ((images.z & DECAL_WRITE_EMISSION) != 0u) decal_over(layers.emission, render_units(emission.rgb), covered);
    }
}
#endif
