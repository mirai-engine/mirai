#include "native.slang"
#include "common.slang"
#include "pose_tangents.slang"
// Batched GPU recompute tangents pass 1: accumulates angle-weighted rest and
// deformed face normals plus UV-derived tangents per cluster in groupshared
// memory. Unshared interior/closed-fan vertices (wd.x == INVALID, classified
// once on CPU in mesh_tangent_welds_ensure) resolve immediately via relative
// Rodrigues rotation with zero global atomics; only shared seam/boundary
// vertices flush their sums to their compact global weld accumulator slots.
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1
#define TANGENT_LDS_STRIDE 10u

[[vk::binding(SLOT_PARAMS,0)]] ConstantBuffer<Pose_Tangent_Params> params : register(MIRAI_REGISTER(b,SLOT_PARAMS),space0);
[[vk::binding(SLOT_PASS0,0)]] StructuredBuffer<Pose_Tangent_Job> jobs : register(MIRAI_REGISTER(t,SLOT_PASS0),space0);
[[vk::binding(SLOT_PASS1,0)]] StructuredBuffer<uint2> welds : register(MIRAI_REGISTER(t,SLOT_PASS1),space0);
[[vk::binding(SLOT_PASS2,0)]] RWStructuredBuffer<uint> accum : register(MIRAI_REGISTER(u,SLOT_PASS2),space0);
[[vk::binding(SLOT_MESHES,0)]] StructuredBuffer<Mesh> meshes : register(MIRAI_REGISTER(t,SLOT_MESHES),space0);
[[vk::binding(SLOT_VERTICES,0)]] RWStructuredBuffer<uint> vertex_words : register(MIRAI_REGISTER(u,SLOT_VERTICES),space0);
[[vk::binding(SLOT_INDICES,0)]] StructuredBuffer<uint> indices : register(MIRAI_REGISTER(t,SLOT_INDICES),space0);
#include "geometry.slang"

groupshared float3 posed_positions[256];
groupshared float2 vertex_uvs[256];
groupshared int group_accum[256 * TANGENT_LDS_STRIDE]; // [0..2] rest_n, [3..5] posed_n, [6..8] tangent, [9] sign

Pose_Tangent_Job pose_tangent_job(uint group_index) {
    uint low = 0u, high = params.count;
    while (high - low > 1u) {
        uint middle = (low + high) / 2u;
        if (jobs[middle].start_group <= group_index) low = middle;
        else high = middle;
    }
    return jobs[low];
}

float corner_angle(float3 a, float3 b) {
    float la = dot(a, a), lb = dot(b, b);
    if (!(la > 1e-24) || !(lb > 1e-24)) return 0.0;
    return acos(clamp(dot(a, b) * rsqrt(la * lb), -1.0, 1.0));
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
        posed_positions[local] = posed_position(job.posed_word, v_global - job.first_vertex);
        vertex_uvs[local] = block_uv_at(mesh, c, block, local, 0u);
        uint base = local * TANGENT_LDS_STRIDE;
        [unroll]
        for (uint k = 0u; k < TANGENT_LDS_STRIDE; ++k) {
            group_accum[base + k] = 0;
        }
    }
    GroupMemoryBarrierWithGroupSync();

    // Fixed-point angle weights in [0, 1048576] fit hundreds of incident faces in 32-bit signed ints.
    const float FIXED_SCALE = 1048576.0 / PI;
    uint tcount = cluster_triangle_count(c);
    for (uint t = lane.x; t < tcount; t += MIRAI_GROUP_X) {
        uint3 corners = block_triangle(block, t);
        if (corners.x == corners.y || corners.y == corners.z || corners.z == corners.x) continue;

        uint cv[3] = { corners.x, corners.y, corners.z };

        // Rest-pose angle-weighted face normal for relative rotation.
        float3 r0 = block_rest_position(mesh, c, block, corners.x);
        float3 r1 = block_rest_position(mesh, c, block, corners.y);
        float3 r2 = block_rest_position(mesh, c, block, corners.z);
        float3 rfn = cross(r1 - r0, r2 - r0);
        float rfn2 = dot(rfn, rfn);
        if (rfn2 > 1e-24) {
            float3 rest_face_n = rfn * rsqrt(rfn2);
            float r_angles[3] = {
                corner_angle(r1 - r0, r2 - r0),
                corner_angle(r2 - r1, r0 - r1),
                corner_angle(r0 - r2, r1 - r2),
            };
            for (uint k = 0u; k < 3u; ++k) {
                float w = r_angles[k] * FIXED_SCALE;
                if (!(w > 0.0)) continue;
                int3 qr = int3(round(rest_face_n * w));
                uint lbase = cv[k] * TANGENT_LDS_STRIDE;
                if (qr.x != 0) InterlockedAdd(group_accum[lbase + 0u], qr.x);
                if (qr.y != 0) InterlockedAdd(group_accum[lbase + 1u], qr.y);
                if (qr.z != 0) InterlockedAdd(group_accum[lbase + 2u], qr.z);
            }
        }

        // Deformed angle-weighted face normal and UV tangent.
        float3 p0 = posed_positions[corners.x];
        float3 p1 = posed_positions[corners.y];
        float3 p2 = posed_positions[corners.z];
        float3 e1 = p1 - p0;
        float3 e2 = p2 - p0;
        float3 fn = cross(e1, e2);
        float fn2 = dot(fn, fn);
        if (!(fn2 > 1e-24)) continue;
        float3 face_n = fn * rsqrt(fn2);

        float angles[3] = {
            corner_angle(p1 - p0, p2 - p0),
            corner_angle(p2 - p1, p0 - p1),
            corner_angle(p0 - p2, p1 - p2),
        };

        float2 uv0 = vertex_uvs[corners.x];
        float2 uv1 = vertex_uvs[corners.y];
        float2 uv2 = vertex_uvs[corners.z];
        float2 duv1 = uv1 - uv0;
        float2 duv2 = uv2 - uv0;
        float det = duv1.x * duv2.y - duv1.y * duv2.x;
        bool has_uv = false;
        float3 tri_t = float3(0.0);
        float tri_sign = 1.0;
        if (abs(det) > 1e-12) {
            float inv_det = 1.0 / det;
            float3 t_raw = (e1 * duv2.y - e2 * duv1.y) * inv_det;
            float3 b_raw = (e2 * duv1.x - e1 * duv2.x) * inv_det;
            float t2 = dot(t_raw, t_raw);
            if (t2 > 1e-24) {
                tri_t = t_raw * rsqrt(t2);
                tri_sign = dot(cross(face_n, tri_t), b_raw) < 0.0 ? -1.0 : 1.0;
                has_uv = true;
            }
        }

        for (uint k = 0u; k < 3u; ++k) {
            float w = angles[k] * FIXED_SCALE;
            if (!(w > 0.0)) continue;
            uint lbase = cv[k] * TANGENT_LDS_STRIDE;
            int3 qn = int3(round(face_n * w));
            if (qn.x != 0) InterlockedAdd(group_accum[lbase + 3u], qn.x);
            if (qn.y != 0) InterlockedAdd(group_accum[lbase + 4u], qn.y);
            if (qn.z != 0) InterlockedAdd(group_accum[lbase + 5u], qn.z);
            if (has_uv) {
                int3 qt = int3(round(tri_t * w));
                int qs = int(round(tri_sign * w));
                if (qt.x != 0) InterlockedAdd(group_accum[lbase + 6u], qt.x);
                if (qt.y != 0) InterlockedAdd(group_accum[lbase + 7u], qt.y);
                if (qt.z != 0) InterlockedAdd(group_accum[lbase + 8u], qt.z);
                if (qs != 0) InterlockedAdd(group_accum[lbase + 9u], qs);
            }
        }
    }
    GroupMemoryBarrierWithGroupSync();

    // Finalize local-only vertices in LDS; flush only shared seam/boundary vertices to global accum.
    for (uint local = lane.x; local < vcount; local += MIRAI_GROUP_X) {
        uint lbase = local * TANGENT_LDS_STRIDE;
        int3 rest_n = int3(group_accum[lbase + 0u], group_accum[lbase + 1u], group_accum[lbase + 2u]);
        int3 posed_n = int3(group_accum[lbase + 3u], group_accum[lbase + 4u], group_accum[lbase + 5u]);
        int3 acc_t = int3(group_accum[lbase + 6u], group_accum[lbase + 7u], group_accum[lbase + 8u]);
        int acc_s = group_accum[lbase + 9u];
        uint v_global = block_number(block, local);
        uint2 wd = welds[job.weld_base + v_global];

        if (wd.x == INVALID) {
            if (posed_n.x == 0 && posed_n.y == 0 && posed_n.z == 0 && acc_t.x == 0 && acc_t.y == 0 && acc_t.z == 0) continue;
            uint at = job.posed_word + (v_global - job.first_vertex) * POSED_WORDS;
            float3 imported_n = unpack_normal(block_normal_packed(block, local));
            float3 n;
            if (!resolve_recomputed_normal(float3(rest_n), float3(posed_n), imported_n, n)) {
                n = unpack_normal(vertex_words[at + 3u]);
            }
            float3 t;
            float sign;
            resolve_tangent_frame(n, float3(acc_t), float(acc_s), vertex_words[at + 4u], t, sign);
            vertex_words[at + 3u] = packSnorm2x16(oct_encode(n));
            vertex_words[at + 4u] = pack_tangent(t, sign);
            continue;
        }

        if (rest_n.x == 0 && rest_n.y == 0 && rest_n.z == 0 &&
            posed_n.x == 0 && posed_n.y == 0 && posed_n.z == 0 &&
            acc_t.x == 0 && acc_t.y == 0 && acc_t.z == 0 && acc_s == 0) {
            continue;
        }

        uint nslot = job.normal_accum_base + wd.x * 6u;
        if (rest_n.x != 0) InterlockedAdd(accum[nslot + 0u], asuint(rest_n.x));
        if (rest_n.y != 0) InterlockedAdd(accum[nslot + 1u], asuint(rest_n.y));
        if (rest_n.z != 0) InterlockedAdd(accum[nslot + 2u], asuint(rest_n.z));
        if (posed_n.x != 0) InterlockedAdd(accum[nslot + 3u], asuint(posed_n.x));
        if (posed_n.y != 0) InterlockedAdd(accum[nslot + 4u], asuint(posed_n.y));
        if (posed_n.z != 0) InterlockedAdd(accum[nslot + 5u], asuint(posed_n.z));

        uint tslot = job.tangent_accum_base + wd.y * 4u;
        if (acc_t.x != 0) InterlockedAdd(accum[tslot + 0u], asuint(acc_t.x));
        if (acc_t.y != 0) InterlockedAdd(accum[tslot + 1u], asuint(acc_t.y));
        if (acc_t.z != 0) InterlockedAdd(accum[tslot + 2u], asuint(acc_t.z));
        if (acc_s != 0) InterlockedAdd(accum[tslot + 3u], asuint(acc_s));
    }
}
