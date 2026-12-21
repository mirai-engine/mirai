#include "native.slang"
#include "common.slang"
// Batched per-cluster posed AABB + normal cone computation: runs once after
// skinning, external GPU deformers, and surface vertex hooks have written the
// final posed vertex positions; for a sway of a declared reach, from where the
// vertices rest, grown by it (rest), with no cone. One workgroup per posed cluster: every lane
// takes its share of the vertices and the triangles, and what each found is
// reduced through group memory.
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1
struct Params_Block { uint count; uint total_groups; uint pad0; uint pad1; };
struct Pose_Bounds_Job {
    uint start_group;
    uint cluster_first;
    uint mesh;
    uint posed_word;
    uint first_vertex;
    uint bounds_word;
    float reach;
    uint rest; // 1: the boxes of where the vertices rest, grown by reach
};
[[vk::binding(SLOT_PARAMS,0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b,SLOT_PARAMS),space0);
[[vk::binding(SLOT_PASS0,0)]] StructuredBuffer<Pose_Bounds_Job> jobs : register(MIRAI_REGISTER(t,SLOT_PASS0),space0);
[[vk::binding(SLOT_MESHES,0)]] StructuredBuffer<Mesh> meshes : register(MIRAI_REGISTER(t,SLOT_MESHES),space0);
[[vk::binding(SLOT_VERTICES,0)]] RWStructuredBuffer<uint> vertex_words : register(MIRAI_REGISTER(u,SLOT_VERTICES),space0);
[[vk::binding(SLOT_INDICES,0)]] StructuredBuffer<uint> indices : register(MIRAI_REGISTER(t,SLOT_INDICES),space0);
#include "geometry.slang"

groupshared float3 posed_positions[256];
groupshared float3 lane_low[MIRAI_GROUP_X];
groupshared float3 lane_high[MIRAI_GROUP_X];
groupshared float3 lane_sum[MIRAI_GROUP_X];
groupshared float lane_least[MIRAI_GROUP_X];

// The unit normal of a triangle of the cluster; zero for one without area.
float3 posed_face(Cluster_Block block, uint t) {
    uint3 corners = block_triangle(block, t);
    float3 face = cross(posed_positions[corners.y] - posed_positions[corners.x], posed_positions[corners.z] - posed_positions[corners.x]);
    return dot(face, face) > 1e-40 ? normalize(face) : float3(0.0);
}

Pose_Bounds_Job pose_bounds_job(uint group_index) {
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
    Pose_Bounds_Job job = pose_bounds_job(group_index);
    uint local_cluster = group_index - job.start_group;
    uint ordinal = job.cluster_first + local_cluster;
    Mesh mesh = meshes[job.mesh];
    Cluster c = mesh_cluster(mesh, ordinal);
    uint at = job.bounds_word + local_cluster * POSED_BOUNDS_WORDS;
    if (!cluster_resident(mesh, c)) {
        if (lane.x == 0u) vertex_words[at + 3u] = 0u;
        return;
    }
    uint vcount = cluster_vertex_count(c);
    float3 low = float3(FLT_MAX), high = float3(-FLT_MAX);
    Cluster_Block block = cluster_block(mesh, c);
    for (uint local = lane.x; local < vcount; local += MIRAI_GROUP_X) {
        float3 position = job.rest != 0u ? block_rest_position(mesh, c, block, local) : posed_position(job.posed_word, block_number(block, local) - job.first_vertex);
        posed_positions[local] = position;
        low = min(low, position);
        high = max(high, position);
    }
    lane_low[lane.x] = low;
    lane_high[lane.x] = high;
    GroupMemoryBarrierWithGroupSync();
    uint tcount = cluster_triangle_count(c);
    float3 sum = float3(0.0);
    for (uint t = lane.x; t < tcount; t += MIRAI_GROUP_X) sum += posed_face(block, t);
    lane_sum[lane.x] = sum;
    GroupMemoryBarrierWithGroupSync();
    // Every lane adds the same sums in the same order: all of them test against one axis.
    float3 total = float3(0.0);
    for (uint i = 0u; i < MIRAI_GROUP_X; ++i) total += lane_sum[i];
    bool coned = job.reach == 0.0 && dot(total, total) > 1e-12;
    int2 packed = int2(0, 0);
    float least = 1.0;
    if (coned) {
        packed = int2(round(clamp(oct_encode(normalize(total)), -1.0, 1.0) * 127.0));
        float3 stored = oct_decode(max(float2(packed) / 127.0, float2(-1.0)));
        for (uint t = lane.x; t < tcount; t += MIRAI_GROUP_X) {
            float3 face = posed_face(block, t);
            if (dot(face, face) > 0.0) least = min(least, dot(stored, face));
        }
    }
    lane_least[lane.x] = least;
    GroupMemoryBarrierWithGroupSync();
    if (lane.x != 0u) return;
    for (uint i = 1u; i < MIRAI_GROUP_X; ++i) {
        low = min(low, lane_low[i]);
        high = max(high, lane_high[i]);
        least = min(least, lane_least[i]);
    }
    low -= job.reach;
    high += job.reach;
    uint flags = POSED_BOUNDS_BOX;
    uint packed_axis = 0u;
    if (coned) {
        float cutoff = ceil(sqrt(max(1.0 - least * least, 0.0)) * 127.0);
        if (least > 0.0 && cutoff < 127.0) {
            flags |= POSED_BOUNDS_CONE | ((uint(int(cutoff)) & 255u) << 8u);
            packed_axis = (uint(packed.x) & 255u) | ((uint(packed.y) & 255u) << 8u);
        }
    }
    vertex_words[at] = asuint(low.x); vertex_words[at + 1u] = asuint(low.y); vertex_words[at + 2u] = asuint(low.z); vertex_words[at + 3u] = flags;
    vertex_words[at + 4u] = asuint(high.x); vertex_words[at + 5u] = asuint(high.y); vertex_words[at + 6u] = asuint(high.z); vertex_words[at + 7u] = packed_axis;
}
