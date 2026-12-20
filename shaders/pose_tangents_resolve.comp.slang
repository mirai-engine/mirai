#include "native.slang"
#include "common.slang"
#include "pose_tangents.slang"
// Batched GPU recompute tangents pass 2: resolves shared seam/boundary
// vertices from compact global welded sums using relative Rodrigues rotation
// and Gram-Schmidt tangent orthonormalization. Local-only vertices already
// finalized in pass 1 early-out when wd.x == INVALID.
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

[[vk::binding(SLOT_PARAMS,0)]] ConstantBuffer<Pose_Tangent_Params> params : register(MIRAI_REGISTER(b,SLOT_PARAMS),space0);
[[vk::binding(SLOT_PASS0,0)]] StructuredBuffer<Pose_Tangent_Job> jobs : register(MIRAI_REGISTER(t,SLOT_PASS0),space0);
[[vk::binding(SLOT_PASS1,0)]] StructuredBuffer<uint2> welds : register(MIRAI_REGISTER(t,SLOT_PASS1),space0);
[[vk::binding(SLOT_PASS2,0)]] StructuredBuffer<uint> accum : register(MIRAI_REGISTER(t,SLOT_PASS2),space0);
[[vk::binding(SLOT_MESHES,0)]] StructuredBuffer<Mesh> meshes : register(MIRAI_REGISTER(t,SLOT_MESHES),space0);
[[vk::binding(SLOT_VERTICES,0)]] RWStructuredBuffer<uint> vertex_words : register(MIRAI_REGISTER(u,SLOT_VERTICES),space0);
[[vk::binding(SLOT_INDICES,0)]] StructuredBuffer<uint> indices : register(MIRAI_REGISTER(t,SLOT_INDICES),space0);
#include "geometry.slang"

Pose_Tangent_Job pose_tangent_job(uint group_index) {
    uint low = 0u, high = params.count;
    while (high - low > 1u) {
        uint middle = (low + high) / 2u;
        if (jobs[middle].start_group <= group_index) low = middle;
        else high = middle;
    }
    return jobs[low];
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X,MIRAI_GROUP_Y,MIRAI_GROUP_Z)]
void main(uint3 group:SV_GroupID, uint3 lane:SV_GroupThreadID) {
    uint group_index = group.y * SKIN_DISPATCH_X + group.x;
    if (group_index >= params.total_groups) return;
    Pose_Tangent_Job job = pose_tangent_job(group_index);
    uint ordinal = job.cluster_first + (group_index - job.start_group);
    Mesh mesh = meshes[job.mesh];
    Cluster c = mesh_cluster(mesh, ordinal);
    if (!cluster_resident(mesh, c)) return;
    Cluster_Block block = cluster_block(mesh, c);
    uint vcount = cluster_vertex_count(c);
    for (uint local = lane.x; local < vcount; local += MIRAI_GROUP_X) {
        uint v_global = block_number(block, local);
        uint2 wd = welds[job.weld_base + v_global];
        if (wd.x == INVALID) continue;

        uint nslot = job.normal_accum_base + wd.x * 6u;
        int3 rest_ni = int3(
            asint(accum[nslot + 0u]),
            asint(accum[nslot + 1u]),
            asint(accum[nslot + 2u])
        );
        int3 posed_ni = int3(
            asint(accum[nslot + 3u]),
            asint(accum[nslot + 4u]),
            asint(accum[nslot + 5u])
        );
        uint tslot = job.tangent_accum_base + wd.y * 4u;
        int3 acc_ti = int3(
            asint(accum[tslot + 0u]),
            asint(accum[tslot + 1u]),
            asint(accum[tslot + 2u])
        );
        int acc_si = asint(accum[tslot + 3u]);
        if (posed_ni.x == 0 && posed_ni.y == 0 && posed_ni.z == 0 &&
            acc_ti.x == 0 && acc_ti.y == 0 && acc_ti.z == 0) {
            continue;
        }

        uint out_index = v_global - job.first_vertex;
        uint at = job.posed_word + out_index * POSED_WORDS;
        float3 imported_n = unpack_normal(block_normal_packed(block, local));
        float3 n;
        if (!resolve_recomputed_normal(float3(rest_ni), float3(posed_ni), imported_n, n)) {
            n = unpack_normal(vertex_words[at + 3u]);
        }
        float3 t;
        float sign;
        resolve_tangent_frame(n, float3(acc_ti), float(acc_si), vertex_words[at + 4u], t, sign);
        vertex_words[at + 3u] = packSnorm2x16(oct_encode(n));
        vertex_words[at + 4u] = pack_tangent(t, sign);
    }
}
