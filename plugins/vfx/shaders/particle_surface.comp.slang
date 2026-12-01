#include "native.slang"
// The surface of a mesh for the particles of a world: the area of each
// triangle of its finest levels added up in their order (geometry.slang), which
// a birth searches for a share of the whole (particle_surface_sample). A group:
// each thread adds up a run of triangles, then the group adds up the runs.
#include "scene.slang"
#define MIRAI_GROUP_X 256
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

struct Params_Block { uint mesh; uint first; uint count; uint pad; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS6, 0)]] RWStructuredBuffer<float> surfaces : register(MIRAI_REGISTER(u, SLOT_PASS6), space0);

groupshared float runs[MIRAI_GROUP_X];

float triangle_area(Mesh m, uint triangle) {
    uint row = mesh_triangle_chain(m, triangle);
    if (row == INVALID) return 0.0;
    Chain chain = chains[row];
    Level l = levels[chain.first_level];
    uint3 corner = level_triangle(l, triangle);
    uint posed = chain_posed(m, chain);
    float3 a = level_point(chain, l, corner.x, 0.0, posed).position;
    float3 b = level_point(chain, l, corner.y, 0.0, posed).position;
    float3 c = level_point(chain, l, corner.z, 0.0, posed).position;
    return 0.5 * length(cross(b - a, c - a));
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 local : SV_GroupThreadID) {
    Mesh m = meshes[params.mesh];
    uint count = min(params.count, mesh_triangle_count(m));
    uint per = (count + MIRAI_GROUP_X - 1u) / MIRAI_GROUP_X;
    uint start = min(local.x * per, count), end = min(start + per, count);
    float sum = 0.0;
    for (uint t = start; t < end; t++) {
        sum += triangle_area(m, t);
        surfaces[params.first + t] = sum;
    }
    runs[local.x] = sum;
    GroupMemoryBarrierWithGroupSync();
    for (uint d = 1u; d < MIRAI_GROUP_X; d <<= 1u) {
        float before = local.x >= d ? runs[local.x - d] : 0.0;
        GroupMemoryBarrierWithGroupSync();
        runs[local.x] += before;
        GroupMemoryBarrierWithGroupSync();
    }
    float before = local.x > 0u ? runs[local.x - 1u] : 0.0;
    for (uint t = start; t < end; t++) surfaces[params.first + t] += before;
}
