#include "native.slang"
// The level and the draw of each entry (entry.slang), in its order, as
// rhi.Draw_Indexed_Indirect: nothing where the view does not draw its
// instance (hidden, out of its layers, faded out, out of its planes) or the
// pyramid of this frame hides its box.
#include "detail.slang"
#include "pyramid.slang"
#include "entry.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

// outlined: the entries of the highlight, which draws what is outlined though it is hidden.
struct Params_Block { uint count; uint pyramid_levels; uint outlined; uint pad; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
struct Cull_Draw { uint level; uint first; uint index_count; uint draw_class; };
[[vk::binding(SLOT_PASS1, 0)]] StructuredBuffer<Cull_Draw> draws : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float4> pyramid : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS3, 0)]] RWStructuredBuffer<uint> arguments : register(MIRAI_REGISTER(u, SLOT_PASS3), space0);
[[vk::binding(SLOT_PASS4, 0)]] RWStructuredBuffer<uint> entry_shapes : register(MIRAI_REGISTER(u, SLOT_PASS4), space0);

bool planes_hold(float3 low, float3 high) {
    for (int i = 0; i < 6; i++) {
        float4 plane = frame.frustum[i];
        if (dot(plane.xyz, lerp(low, high, step(float3(0.0), plane.xyz))) + plane.w < 0.0) return false;
    }
    float3 clipped = lerp(low, high, step(float3(0.0), frame.clip_plane.xyz));
    return dot(frame.clip_plane.xyz, clipped) + frame.clip_plane.w >= 0.0;
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 dispatch_id : SV_DispatchThreadID) {
    uint k = dispatch_id.x;
    if (k >= params.count) return;
    Entry e = entries[k];
    Instance inst = scene_instance(e.instance);
    Mesh mesh = meshes[instance_mesh(inst)];
    Chain c = chains[e.chain];
    uint flags = inst.meta.w;
    bool hidden = (flags & INSTANCE_FLAG_HIDDEN) != 0u;
    if (params.outlined != 0u) hidden = hidden && (flags & (INSTANCE_FLAG_OUTLINE_ONLY | INSTANCE_FLAG_COLLAPSED)) != INSTANCE_FLAG_OUTLINE_ONLY;
    bool shown = !hidden && max(view_body_fade(flags), material_values_fade(inst.material_values)) < 1.0
        && view_draws_layers(flags >> INSTANCE_LAYERS_SHIFT, flags) && planes_hold(inst.bounds_min, inst.bounds_max.xyz)
        && !(params.pyramid_levels != 0u && pyramid_hides(pyramid, params.pyramid_levels, inst.bounds_min, inst.bounds_max.xyz, frame.view_proj_unjittered, frame.camera_position.xyz));
    bool posed = mesh.posed_word != INVALID;
    float last = float(c.level_count - 1u);
    float level = 0.0;
    if (shown) {
        float3 low, high;
        box_transformed(inst.world, c.bounds_min, c.bounds_max, low, high);
        level = detail_level(c, view_detail(), (low + high) * 0.5, length(high - low) * 0.5, transform_scale(inst.world));
        if (instance_batched(e.instance)) {
            Instance row = batch_row(batch_of(e.instance));
            float cull = batch_cull(row);
            if (cull > 0.0) {
                float start = min(batch_fade(row), cull);
                float distance = length(frame.detail_eye.xyz - clamp(frame.detail_eye.xyz, low, high));
                level = lerp(level, last, saturate((distance - start) / max(cull - start, 1e-4)));
            }
        }
        shown = level < last;
        if (posed) level = float(min(mesh.posed_level, c.level_count - 2u));
        else level = max(level, c.detail);
        shown = shown && level < last;
    }
    uint at = k * DRAW_WORDS;
    uint whole = min(uint(level), c.level_count - 2u);
    Cull_Draw d = draws[e.draw + whole];
    entry_shapes[k] = shape_pack(min(level, float(c.level_count - 2u) + 0.999), posed);
    arguments[at] = shown ? d.index_count : 0u;
    arguments[at + 1u] = shown ? 1u : 0u;
    arguments[at + 2u] = levels[d.level].first_index + d.first;
    arguments[at + 3u] = 0u;
    arguments[at + 4u] = k;
}
