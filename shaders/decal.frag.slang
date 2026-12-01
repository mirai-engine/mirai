#include "native.slang"
//! per surface program decal
// What a decal changes of the surface under it (render/decals.odin), into the
// decal targets of the view before the resolve applies them (decal_buffer.slang):
// its material is evaluated and never lit. A decal is a surface of a decal
// material, or a layer an instance shows over its own (ENTRY_LAYER), which is
// there where its own surface is. Each target blends premultiplied with the
// coverage (opacity times alpha) of what the decal writes there, and zero where
// it writes nothing (asset.Decal_Writes): its base color; the difference of its
// shading normal from its smooth normal; its roughness, metallic and occlusion;
// its emission, in render units. A layer that adds (ENTRY_ADDS) writes its
// color and emission without a coverage; one that multiplies (the variant of
// its blend, filters) multiplies what the targets hold and the filter target,
// by which the surface under them all is multiplied.
//
// emissive: the view has the emission target, while a decal emits. filtered: it
// has the filter target too, while a layer multiplies.
// quiet: off the feedback turn of the program, texture feedback is skipped.
// multiplies: the draw is of a layer that multiplies.
//! variant emissive MIRAI_DECAL_EMISSIVE=1
//! variant filtered MIRAI_DECAL_EMISSIVE=1 MIRAI_DECAL_FILTERED=1
//! constant quiet MIRAI_TEXTURE_FEEDBACK_QUIET
//! constant multiplies MIRAI_DECAL_MULTIPLIES
#define MIRAI_MATERIAL_NO_LAYERS true
#define MIRAI_TEXTURE_FEEDBACK
#include "raster.slang"

struct Stage_Output {
    [[vk::location(0)]] float4 color : SV_Target0;
    [[vk::location(1)]] float4 normal : SV_Target1;
    [[vk::location(2)]] float4 surface : SV_Target2;
#ifdef MIRAI_DECAL_EMISSIVE
    [[vk::location(3)]] float4 emission : SV_Target3;
#endif
#ifdef MIRAI_DECAL_FILTERED
    [[vk::location(4)]] float4 filter : SV_Target4;
#endif
};
struct Stage_Input {
    Raster_Input raster;
    [[vk::location(15)]] nointerpolation uint2 in_base : TEXCOORD15;
};

// What a decal writes, on a grid of 2^-16. Its values carry the last bits of
// the interpolation of its vertices, which differ from pixel to pixel and from
// view to view, and each blend of the targets rounds what it holds: on the
// grid, a decal of one value writes the same at every pixel, from every side.
float4 decal_snapped(float4 value) { return round(value * 65536.0) / 65536.0; }

[shader("fragment")]
[earlydepthstencil]
Stage_Output main(Stage_Input stage, float4 pixel_position : SV_Position, bool front_facing : SV_IsFrontFace) {
    Raster_Input input = raster_facing(stage.raster, front_facing);
    Instance inst = scene_instance(input.in_instance);
    bool layer = (stage.in_base.y & ENTRY_LAYER) != 0u;
    Material material;
    if (layer) {
        // A layer is the row as it is, over what its instance shows there.
        Material base = material_row(stage.in_base.x, inst.material_values);
        if (base.two_sided == 0u && raster_back(input)) discard;
        if (base.alpha_mode == ALPHA_MASK && !material_covers(base, material_mask(base, input.in_uv, input.in_uv1, float2(frame.texturing.x)))) discard;
        material = material_row(input.in_material);
        input.in_color = float3(1.0);
        input.in_emission = float3(0.0);
    } else {
        material = material_row(input.in_material, inst.material_values);
        if (!material_decal(material) || material.two_sided == 0u && raster_back(input)) discard;
    }
    float3 to_camera = to_eye(input.in_world);
    Fragment f = fragment_evaluate(input, material, inst, 0.0);
    float covered = saturate(f.values.alpha);
    if (layer && material.alpha_mode == ALPHA_MASK && f.values.alpha < material.alpha_cutoff) discard;
    if (!(covered > 0.0)) discard;
    uint writes = layer ? uint(DECAL_WRITES_ALL) : material_decal_writes(material);
    float3 smooth = normalize(input.in_normal);
    if (fragment_turned(input, to_camera)) smooth = -smooth;
    Stage_Output output = (Stage_Output)0;
    covered = decal_snapped(covered).x;
    if (MIRAI_DECAL_MULTIPLIES) {
        // What is under it, times this: what the targets hold too, so a surface over it is not.
        float4 kept = float4(decal_snapped(float4(lerp(float3(1.0), saturate(f.values.base_color), covered), 1.0)).rgb, 1.0);
        output.color = kept;
        output.normal = float4(1.0);
        output.surface = float4(1.0);
#ifdef MIRAI_DECAL_EMISSIVE
        output.emission = kept;
#endif
#ifdef MIRAI_DECAL_FILTERED
        output.filter = kept;
#endif
        return output;
    }
    if ((stage.in_base.y & ENTRY_ADDS) != 0u) {
        output.color = float4(decal_snapped(float4(saturate(f.values.base_color), 0.0)).rgb * covered, 0.0);
#ifdef MIRAI_DECAL_EMISSIVE
        output.emission = float4(finite_or_zero(f.values.emission) * covered, 0.0);
#endif
        return output;
    }
    if ((writes & DECAL_WRITE_COLOR) != 0u) output.color = decal_snapped(float4(saturate(f.values.base_color), 1.0)) * covered;
    if ((writes & DECAL_WRITE_NORMAL) != 0u) output.normal = decal_snapped(float4(f.normal - smooth, 1.0)) * covered;
    if ((writes & DECAL_WRITE_SURFACE) != 0u) output.surface = decal_snapped(float4(f.material_roughness, f.values.metallic, f.values.occlusion, 1.0)) * covered;
#ifdef MIRAI_DECAL_EMISSIVE
    if ((writes & DECAL_WRITE_EMISSION) != 0u) output.emission = float4(finite_or_zero(f.values.emission), 1.0) * covered;
#endif
#ifdef MIRAI_DECAL_FILTERED
    // A filter under what covers it does not show.
    if ((writes & DECAL_WRITE_COLOR) != 0u) output.filter = float4(covered);
#endif
    return output;
}
