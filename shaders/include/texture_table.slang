// The texture table of the RHI and the samplers of the scene (SLOT_* of
// render/abi). MATERIAL_TEXTURE_SLOT holds every texture a material, a light
// or the renderer reads, picked by the index each stores; it has no size and
// grows with the textures of the scene. Its first TEXTURE_TABLE_RESERVED
// entries hold the tables of the renderer (DFG_TEXTURE, AIR_*_TEXTURE). A
// module: the BRDF and the air read their tables through it, and scene.slang
// imports it for the stages.
module texture_table;
#include <shared_constants.slang>

[[vk::binding(SLOT_LINEAR_SAMPLER, 0)]] public SamplerState linear_sampler;
[[vk::binding(SLOT_POINT_SAMPLER, 0)]] public SamplerState point_sampler;
[[vk::binding(SLOT_MATERIAL_SAMPLER, 0)]] public SamplerState material_sampler; // trilinear, anisotropic, repeating
[[vk::binding(MATERIAL_TEXTURE_SLOT, 1)]] public Texture2D<float4> material_textures[];
