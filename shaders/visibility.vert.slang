#include "native.slang"
// A vertex of a draw of the cull (cull.slang): the vertex is the index the
// draw reads and the instance its entry in the lists, which names its copy.
// tested: of what its mask or its fade cut; posed: of a posed mesh; nested: of
// a nested view, cut by its plane.
//! variant tested MIRAI_TESTED=1
//! variant posed MIRAI_POSED=1
//! variant posed_tested MIRAI_POSED=1 MIRAI_TESTED=1
//! variant nested MIRAI_CLIP_PLANE=1
//! variant nested_tested MIRAI_CLIP_PLANE=1 MIRAI_TESTED=1
//! variant nested_posed MIRAI_CLIP_PLANE=1 MIRAI_POSED=1
//! variant nested_posed_tested MIRAI_CLIP_PLANE=1 MIRAI_POSED=1 MIRAI_TESTED=1
#include "copy.slang"

[[vk::binding(SLOT_PASS0, 0)]] StructuredBuffer<Listed> lists : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
#ifdef MIRAI_HOOK_VERTEX
[[vk::binding(SLOT_PASS1, 0)]] StructuredBuffer<Copy_Moved> moved : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
#endif

struct Stage_Vertex {
    float4 position : SV_Position;
    [[vk::location(0)]] nointerpolation uint2 out_id : TEXCOORD0; // its copy + 1, and the first triangle of its draw
#ifdef MIRAI_TESTED
    [[vk::location(1)]] nointerpolation uint3 out_material : TEXCOORD1; // its row, the values of its instance (material_row) and what fades out of it, unorm16
    [[vk::location(2)]] float2 out_uv : TEXCOORD2;                      // of the set its mask map reads (mask_uv_set)
#endif
#ifdef MIRAI_CLIP_PLANE
    float clip : SV_ClipDistance0;
#endif
};

[shader("vertex")]
Stage_Vertex main(uint vertex_id : SV_VulkanVertexID, uint instance_id : SV_VulkanInstanceID) {
    Listed entry = lists[instance_id];
    Copy c = copies[entry.copy];
    float morph = shape_morph(entry.shape);
#ifdef MIRAI_POSED
    float3 world = transform_point(c.world, posed_position(entry.word, vertex_id));
#else
    float3 world = transform_point(c.world, place_unit(entry.word, vertex_id, morph));
#endif
#if defined(MIRAI_HOOK_VERTEX) && !defined(MIRAI_POSED)
    if (instance_batched(copy_index(c))) {
        Copy_Moved hook = moved[entry.copy];
        Chain hooked = chains[c.chain];
        Level level = levels[hooked.first_level + shape_level(entry.shape)];
        float4 color = (hooked.flags & CHAIN_FLAG_COLORS) != 0u ? unpack_rgba8(vertex_words[level_colors(hooked, level) + vertex_id]) : float4(1.0);
        world = copy_hooked(c, world, color, hook.now);
    }
#endif
    Stage_Vertex output = (Stage_Vertex)0;
    output.position = copy_clip(c, world);
    output.out_id = uint2(entry.copy + 1u, entry.triangle);
#ifdef MIRAI_TESTED
    Chain chain = chains[c.chain];
    Level l = levels[chain.first_level + shape_level(entry.shape)];
    float2 uv = level_uv(chain, l, vertex_id, morph);
    output.out_uv = mask_uv_set(c.material) == 1u ? level_uv1(chain, l, vertex_id, morph, uv) : uv;
    Instance inst = scene_instance(copy_index(c));
    float fade = max(view_body_fade(inst.meta.w), material_values_fade(inst.material_values));
    output.out_material = uint3(c.material, inst.material_values, uint(saturate(fade) * 65535.0 + 0.5));
#endif
#ifdef MIRAI_CLIP_PLANE
    output.clip = dot(frame.clip_plane.xyz, world) + frame.clip_plane.w;
#endif
    return output;
}
