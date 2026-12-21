#include "native.slang"
#include "common.slang"
// Batched GPU skinning + morph target application: one dispatch across all
// dirty or settling pose slots. Each workgroup skins one cluster of a job's
// cluster range, reading persistent joint palettes, vertex influences, and
// morph data from scene-wide GPU pools.
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1
struct Skin_Joint { float4 current[3]; float4 previous[3]; };
struct Params_Block { uint count; uint total_groups; uint pad0; uint pad1; };
struct Skin_Dispatch_Job {
    uint start_group;
    uint cluster_first;
    uint cluster_count;
    uint mesh;
    uint output;
    uint previous;
    uint first_vertex;
    uint joint_base;
    uint influence_base;
    uint morph_range_base;
    uint morph_delta_base;
    uint morph_weight_base;
    uint morph_count;
    float morph_step;
    uint pad0;
    uint pad1;
};
struct Morph_Range { uint first; uint count; };
[[vk::binding(SLOT_PARAMS,0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b,SLOT_PARAMS),space0);
[[vk::binding(SLOT_PASS0,0)]] StructuredBuffer<Skin_Dispatch_Job> jobs : register(MIRAI_REGISTER(t,SLOT_PASS0),space0);
[[vk::binding(SLOT_PASS1,0)]] StructuredBuffer<Skin_Joint> joints : register(MIRAI_REGISTER(t,SLOT_PASS1),space0);
// The influences of each vertex of a mesh (asset.Skin_Vertex): eight joints in four words, eight weights of 255ths in two.
[[vk::binding(SLOT_PASS2,0)]] StructuredBuffer<uint> influences : register(MIRAI_REGISTER(t,SLOT_PASS2),space0);
[[vk::binding(SLOT_PASS3,0)]] StructuredBuffer<Morph_Range> morph_ranges : register(MIRAI_REGISTER(t,SLOT_PASS3),space0);
// Five words a delta (render.Morph_Delta): its target; its position, then its normal, as six
// int16 two to a word, low first; its tangent as three signed 10-bit fields from bit 0.
[[vk::binding(SLOT_PASS4,0)]] StructuredBuffer<uint> morph_deltas : register(MIRAI_REGISTER(t,SLOT_PASS4),space0);
// Of each target, its weight now and in the frame before.
[[vk::binding(SLOT_PASS5,0)]] StructuredBuffer<float2> morph_weights : register(MIRAI_REGISTER(t,SLOT_PASS5),space0);
[[vk::binding(SLOT_MESHES,0)]] StructuredBuffer<Mesh> meshes : register(MIRAI_REGISTER(t,SLOT_MESHES),space0);
[[vk::binding(SLOT_VERTICES,0)]] RWStructuredBuffer<uint> vertex_words : register(MIRAI_REGISTER(u,SLOT_VERTICES),space0);
[[vk::binding(SLOT_INDICES,0)]] StructuredBuffer<uint> indices : register(MIRAI_REGISTER(t,SLOT_INDICES),space0);
#define MIRAI_POSED_STORE
#include "geometry.slang"

Skin_Dispatch_Job skin_dispatch_job(uint group_index) {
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
void main(uint3 group:SV_GroupID,uint3 lane:SV_GroupThreadID) {
    uint group_index = group.y * SKIN_DISPATCH_X + group.x;
    if (group_index >= params.total_groups) return;
    Skin_Dispatch_Job job = skin_dispatch_job(group_index);
    uint local_cluster = group_index - job.start_group;
    if (local_cluster >= job.cluster_count) return;
    Mesh mesh = meshes[job.mesh];
    Cluster c = mesh_cluster(mesh, job.cluster_first + local_cluster);
    if (!cluster_resident(mesh, c)) return;
    Cluster_Block block = cluster_block(mesh, c);
    for (uint local = lane.x; local < cluster_vertex_count(c); local += MIRAI_GROUP_X) {
        uint index = block_number(block, local);
        uint out_index = index - job.first_vertex;
        float4 rows[3] = {float4(0), float4(0), float4(0)};
        float4 old_rows[3] = {float4(0), float4(0), float4(0)};
        uint inf_at = (job.influence_base + index) * 6u;
        uint packed_weights[2] = {influences[inf_at + 4u], influences[inf_at + 5u]};
        for (uint i = 0u; i < 8u; ++i) {
            float weight = float((packed_weights[i >> 2u] >> ((i & 3u) * 8u)) & 255u) / 255.0;
            if (weight == 0.0) continue;
            uint id = (influences[inf_at + (i >> 1u)] >> ((i & 1u) * 16u)) & 65535u;
            Skin_Joint joint = joints[job.joint_base + id];
            for (uint row = 0u; row < 3u; ++row) {
                rows[row] += joint.current[row] * weight;
                old_rows[row] += joint.previous[row] * weight;
            }
        }
        Mesh_Point rest = block_point_at(mesh, c, block, local, INVALID, 0u);
        float3 position = rest.position;
        float3 old_position = rest.position;
        float3 n = rest.normal;
        float4 tangent = rest.tangent;
        // The targets move the bind shape: the skin poses what they made of it.
        if (job.morph_count > 0u) {
            Morph_Range range = morph_ranges[job.morph_range_base + index];
            float3 t = tangent.xyz;
            for (uint d = 0u; d < range.count; ++d) {
                uint at = (job.morph_delta_base + range.first + d) * 5u;
                uint w1 = morph_deltas[at + 1u], w2 = morph_deltas[at + 2u], w3 = morph_deltas[at + 3u], w4 = morph_deltas[at + 4u];
                float2 weight = morph_weights[job.morph_weight_base + morph_deltas[at]];
                float3 moved = float3(asint(uint3(w1 << 16u, w1, w2 << 16u)) >> 16) * job.morph_step;
                float3 normal = float3(asint(uint3(w2, w3 << 16u, w3)) >> 16) * (2.0 / 32767.0);
                float3 turned = float3(asint(uint3(w4 << 22u, w4 << 12u, w4 << 2u)) >> 22) * (2.0 / 511.0);
                position += moved * weight.x;
                n += normal * weight.x;
                t += turned * weight.x;
                old_position += moved * weight.y;
            }
            n = dot(n, n) > 1e-20 ? normalize(n) : rest.normal;
            t -= n * dot(n, t);
            if (dot(t, t) > 1e-20) tangent.xyz = normalize(t);
        }
        float3 cof0 = cross(rows[1].xyz, rows[2].xyz);
        float3 cof1 = cross(rows[2].xyz, rows[0].xyz);
        float3 cof2 = cross(rows[0].xyz, rows[1].xyz);
        float determinant = dot(rows[0].xyz, cof0);
        float3 normal = float3(dot(cof0, n), dot(cof1, n), dot(cof2, n));
        if (dot(normal, normal) > 1e-20) n = normalize(normal) * (determinant < 0.0 ? -1.0 : 1.0);
        uint packed_normal = packSnorm2x16(oct_encode(n));
        // The tangent is a direction along the surface: it goes with the rows, and
        // a reflection turns the side its bitangent is on.
        float3 t = float3(dot(rows[0].xyz, tangent.xyz), dot(rows[1].xyz, tangent.xyz), dot(rows[2].xyz, tangent.xyz));
        uint packed_tangent = pack_tangent(dot(t, t) > 1e-20 ? normalize(t) : tangent.xyz, determinant < 0.0 ? -tangent.w : tangent.w);
        Posed_Vertex now;
        now.position = transform_point(rows, position);
        now.normal = packed_normal;
        now.tangent = packed_tangent;
        posed_store(job.output, out_index, now);
        if (job.previous != INVALID) {
            Posed_Vertex before;
            before.position = transform_point(old_rows, old_position);
            before.normal = packed_normal;
            before.tangent = packed_tangent;
            posed_store(job.previous, out_index, before);
        }
    }
}
