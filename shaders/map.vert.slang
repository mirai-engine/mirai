#include "native.slang"
// A vertex of a draw of the cull of the maps (cull.slang), in the square of
// the face its entry in the lists names. tested: of what its mask cuts;
// posed: of a posed mesh.
//! variant tested MIRAI_TESTED=1
//! variant posed MIRAI_POSED=1
//! variant posed_tested MIRAI_POSED=1 MIRAI_TESTED=1
#include "copy.slang"
#include "maps.slang"

[[vk::binding(SLOT_PASS0, 0)]] StructuredBuffer<Listed> lists : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
#ifdef MIRAI_HOOK_VERTEX
[[vk::binding(SLOT_PASS1, 0)]] StructuredBuffer<Copy_Moved> moved : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
#endif
[[vk::binding(SLOT_PASS3, 0)]] StructuredBuffer<Map_Face> faces : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);

struct Stage_Vertex {
    float4 position : SV_Position;
#ifdef MIRAI_TESTED
    [[vk::location(0)]] nointerpolation uint2 out_material : TEXCOORD0; // its row, and the words of it its instance gives (material_row_given)
    [[vk::location(1)]] float2 out_uv : TEXCOORD1;                      // of the set its mask map reads (mask_uv_set)
#endif
    float inside[4] : SV_ClipDistance;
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
#if defined(MIRAI_TESTED) || (defined(MIRAI_HOOK_VERTEX) && !defined(MIRAI_POSED))
    Chain chain = chains[c.chain];
    Level level = levels[chain.first_level + shape_level(entry.shape)];
#endif
#if defined(MIRAI_HOOK_VERTEX) && !defined(MIRAI_POSED)
    // The colors of the level this face draws.
    if (copy_swayed(c)) world = copy_hooked(moved[entry.copy], world, chain_color(chain, level, vertex_id));
#endif
    Stage_Vertex output = (Stage_Vertex)0;
    float4 inside;
    output.position = map_clip(faces[entry.triangle], world, inside);
    for (uint side = 0u; side < 4u; side++) output.inside[side] = inside[side];
#ifdef MIRAI_TESTED
    float2 uv = level_uv(chain, level, vertex_id, morph);
    output.out_uv = mask_uv_set(c.material) == 1u ? level_uv1(chain, level, vertex_id, morph, uv) : uv;
    output.out_material = uint2(c.material, c.given);
#endif
    return output;
}
