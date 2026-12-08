#include "native.slang"
#include "common.slang"
#include "hair_common.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

struct Hair_Ribbon_Params {
    uint root_first;
    uint render_first;
    uint vertex_map_first;
    uint written_word;
    uint vertex_count;
    uint scalp_mesh;
    uint scalp_pose_slot;
    uint pad0;
};

[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Hair_Ribbon_Params> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS0, 0)]] StructuredBuffer<Hair_Root> roots : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] StructuredBuffer<Hair_Point> points : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] StructuredBuffer<uint> vertex_map : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS3, 0)]] StructuredBuffer<Hair_Render_Strand> render_strands : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);
[[vk::binding(SLOT_MESHES, 0)]] StructuredBuffer<Mesh> meshes : register(MIRAI_REGISTER(t, SLOT_MESHES), space0);
[[vk::binding(SLOT_INDICES, 0)]] StructuredBuffer<uint> indices : register(MIRAI_REGISTER(t, SLOT_INDICES), space0);
[[vk::binding(SLOT_VERTICES, 0)]] RWStructuredBuffer<uint> vertex_words : register(MIRAI_REGISTER(u, SLOT_VERTICES), space0);
#define MIRAI_POSED_STORE
#include "geometry.slang"

struct Scalp_Frame {
    float3 a, b, c;
    float3 t, b_axis, n;
};

Scalp_Frame scalp_frame(uint primitive) {
    Scalp_Frame f;
    uint material;
    mesh_triangle_positions_posed(meshes[params.scalp_mesh], params.scalp_pose_slot,
                                  primitive, f.a, f.b, f.c, material);
    triangle_frame(f.a, f.b, f.c, f.t, f.b_axis, f.n);
    return f;
}

float3 scalp_anchor(Scalp_Frame f, float u, float v, float offset) {
    return f.a + u * (f.b - f.a) + v * (f.c - f.a) + offset * f.n;
}

float3 scalp_vector(Scalp_Frame f, float3 local) {
    return f.t * local.x + f.b_axis * local.y + f.n * local.z;
}

float3 render_point(uint k, Hair_Render_Strand strand, Hair_Root g0, Hair_Root g1,
                    Scalp_Frame fs, float3 anchor) {
    Hair_Point p0 = points[g0.point_first + k];
    if (strand.weight0 == 1.0) return p0.pos_seg_len.xyz;
    if (k == 0u) return anchor;
    float3 root0 = points[g0.point_first].pos_seg_len.xyz;
    float3 root1 = points[g1.point_first].pos_seg_len.xyz;
    float3 v0 = p0.pos_seg_len.xyz - root0;
    float3 v1 = points[g1.point_first + k].pos_seg_len.xyz - root1;

    float t = float(k) / float(g0.point_count - 1u);
    float angle = 6.2831853 * t;
    float2 curl = strand.rest_local_offset.xy;
    float2 rotated = curl * cos(angle) + float2(-curl.y, curl.x) * sin(angle);
    float3 offset = scalp_vector(fs, float3((rotated - curl) * t, strand.rest_local_offset.z * t));
    return anchor + lerp(v1, v0, strand.weight0) + offset;
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    if (id.x >= params.vertex_count) return;
    uint packed = vertex_map[params.vertex_map_first + id.x];
    uint strand_idx = packed >> 16u;
    uint k = (packed >> 1u) & 0x7FFFu;
    float side = (packed & 1u) != 0u ? 1.0 : -1.0;

    Hair_Render_Strand strand = render_strands[params.render_first + strand_idx];
    Hair_Root g0 = roots[params.root_first + strand.guide0];
    Hair_Root g1 = roots[params.root_first + strand.guide1];
    Scalp_Frame fs = scalp_frame(strand.primitive);
    float3 anchor = scalp_anchor(fs, strand.bary_u, strand.bary_v, strand.normal_offset);
    float3 p = render_point(k, strand, g0, g1, fs, anchor);
    float3 prev = k == 0u ? p : render_point(k - 1u, strand, g0, g1, fs, anchor);
    float3 next = k + 1u == g0.point_count ? p : render_point(k + 1u, strand, g0, g1, fs, anchor);
    float3 tang = next - prev;
    float t2 = dot(tang, tang);
    float3 T = t2 > 1e-16 ? tang * rsqrt(t2) : fs.n;

    // Emit stable, view-independent 3D ribbon geometry cross-oriented by golden
    // angle in the scalp frame so shadows, reflections, mirrors, portals, and
    // multiple viewports all see consistent undistorted strands.
    float phi = float(strand_idx) * 2.39996323;
    float3 ref_axis = fs.t * cos(phi) + fs.b_axis * sin(phi);
    float3 W = cross(T, ref_axis);
    float w2 = dot(W, W);
    if (w2 <= 1e-8) {
        W = cross(T, fs.n);
        w2 = dot(W, W);
    }
    float3 unused;
    if (w2 > 1e-16) W *= rsqrt(w2);
    else make_basis(T, W, unused);
    float3 N_base = normalize(cross(W, T));
    float half_w = 0.5 * lerp(g0.root_width, g0.tip_width, float(k) / float(g0.point_count - 1u));
    float3 N = normalize(N_base * 0.85 + W * (side * 0.5268));

    Posed_Vertex out_v;
    out_v.position = p + W * (side * half_w);
    out_v.normal = packSnorm2x16(oct_encode(N));
    // MikkTSpace as the uvs run: u across along W, v from root to tip along T.
    // cross(N, W) = 0.85 * T / |N|, so the sign -1 sends the bitangent up the image.
    out_v.tangent = pack_tangent(W, -1.0);
    posed_store(params.written_word, id.x, out_v);
}
