#include "native.slang"
#define PARTICLES_WRITABLE
#include "particles.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

struct Params_Block { uint count; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS7, 0)]] StructuredBuffer<uint> slots : register(MIRAI_REGISTER(t, SLOT_PASS7), space0);

// The clusters an emitter draws of a mesh: of a mesh of one chain, the
// coarsest level the pools hold whose error is within frame.cut.x of the
// distance to the emitter, for the size of its particles (as chain_cut);
// of one of more, its finest levels.
uint2 particle_mesh_clusters(Mesh mesh, uint slot) {
    if (mesh.chain_count != 1u) return uint2(0u, mesh.finest_clusters);
    Chain c = mesh_chain(mesh, 0u);
    uint level = uint(c.detail);
    if (particle_emitters[slot].program.x == 0u) {
        float3 center = transform_point(particle_emitters[slot].world, float3(0.0));
        float size = max(particle_emitters[slot].size_rotation.x, particle_emitters[slot].size_rotation.y);
        float4 sizes0 = particle_emitters[slot].size_curve[0], sizes1 = particle_emitters[slot].size_curve[1];
        float4 sizes = max(sizes0, sizes1);
        size *= max(max(sizes.x, sizes.y), max(sizes.z, sizes.w));
        if ((particle_emitters[slot].range.w & PARTICLE_FLAG_LOCAL) != 0u) {
            size *= max(length(particle_emitters[slot].world[0].xyz),
                max(length(particle_emitters[slot].world[1].xyz), length(particle_emitters[slot].world[2].xyz)));
        }
        float error = frame.cut.x * length(frame.detail_eye.xyz - center) / max(size, 1e-5);
        while (level + 2u < c.level_count && asfloat(indices[mesh_level_word(mesh, c.first_level + level + 1u) + 2u]) <= error) level++;
    }
    return mesh_level_clusters(mesh, c.first_level + level);
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    if (id.x >= params.count) return;
    uint slot = slots[id.x];
    uint count = particle_emitters[slot].mesh.x;
    for (uint choice = 0u; choice < count; choice++) {
        Mesh mesh = meshes[particle_emitters[slot].mesh_handles[choice]];
        uint2 clusters = mesh.chain_count > 0u ? particle_mesh_clusters(mesh, slot) : uint2(0u);
        uint words = PARTICLE_MESH_DRAWS_AT + (slot * PARTICLE_MESHES + choice) * PARTICLE_MESH_DRAW_WORDS;
        uint4 range = particle_emitters[slot].range;
        if ((range.w & FLAG_STATELESS) != 0u) {
            particle_queue[words + 1u] = range.z;
            particle_queue[words + 3u] = 0u;
        }
        particle_queue[words] = clusters.y * CLUSTER_DRAW_VERTICES;
        particle_queue[words + 2u] = clusters.x * CLUSTER_DRAW_VERTICES;
    }
}
