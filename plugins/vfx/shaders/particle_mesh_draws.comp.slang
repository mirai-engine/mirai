#include "native.slang"
#define PARTICLES_WRITABLE
#include "particles.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

struct Params_Block { uint count; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS7, 0)]] StructuredBuffer<uint> slots : register(MIRAI_REGISTER(t, SLOT_PASS7), space0);

// The level of the chains of a mesh its particles show: the coarsest whose
// error the view allows on the largest of them, of those that are there.
uint particle_mesh_level(Mesh mesh, uint slot) {
    uint there = 0u;
    for (uint row = mesh.chain_first; row < mesh.chain_first + mesh.chain_count; row++) there = max(there, uint(ceil(chains[row].detail)));
    if (particle_emitters[slot].program.x != 0u) return there;
    float3 center = transform_point(particle_emitters[slot].world, float3(0.0));
    float size = max(particle_emitters[slot].size_rotation.x, particle_emitters[slot].size_rotation.y);
    float4 sizes0 = particle_emitters[slot].size_curve[0], sizes1 = particle_emitters[slot].size_curve[1];
    float4 sizes = max(sizes0, sizes1);
    size *= max(max(sizes.x, sizes.y), max(sizes.z, sizes.w));
    if ((particle_emitters[slot].range.w & PARTICLE_FLAG_LOCAL) != 0u) {
        size *= max(length(particle_emitters[slot].world[0].xyz),
            max(length(particle_emitters[slot].world[1].xyz), length(particle_emitters[slot].world[2].xyz)));
    }
    float worlds_per_pixel = 2.0 * abs(view_clip(center).w) / max(abs(frame.view_proj[1][1]) * frame.resolution.y, 1.0);
    float error = frame.cut.x * worlds_per_pixel / max(size, 1e-5);
    for (uint level = there; level < LEVELS_MAX; level++) {
        bool last = true;
        for (uint row = mesh.chain_first; row < mesh.chain_first + mesh.chain_count; row++) {
            Chain c = chains[row];
            if (level + 2u < c.level_count) last = last && levels[c.first_level + level + 1u].error > error;
        }
        if (last) return level;
    }
    return there;
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    if (id.x >= params.count) return;
    uint slot = slots[id.x];
    uint count = particle_emitters[slot].mesh.x;
    for (uint choice = 0u; choice < count; choice++) {
        Mesh mesh = meshes[particle_emitters[slot].mesh_handles[choice]];
        uint level = particle_mesh_level(mesh, slot);
        uint corners = 0u;
        for (uint row = mesh.chain_first; row < mesh.chain_first + mesh.chain_count; row++) {
            Chain c = chains[row];
            corners += levels[c.first_level + min(level, c.level_count - 2u)].index_count;
        }
        uint words = PARTICLE_MESH_DRAWS_AT + (slot * PARTICLE_MESHES + choice) * PARTICLE_MESH_DRAW_WORDS;
        particle_queue[words] = corners;
        particle_queue[words + 2u] = level << PARTICLE_LEVEL_SHIFT;
    }
}
