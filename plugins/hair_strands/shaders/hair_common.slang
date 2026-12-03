//! mirai constant HAIR_MAX_POINTS_PER_STRAND uint ../runtime/binding.odin
//! mirai constant HAIR_COLLIDERS_MAX uint ../runtime/hair_strands.odin
#ifndef MIRAI_HAIR_COMMON_SLANG
#define MIRAI_HAIR_COMMON_SLANG

#include <constants/plugins/hair_strands.slang>


// 32 bytes per strand root binding to a live scalp mesh triangle.
struct Hair_Root {
    uint primitive;       // (cluster_ordinal << PRIMITIVE_TRIANGLE_BITS) | local_triangle
    float bary_u;         // barycentric weight for corner B (corner A = 1 - u - v)
    float bary_v;         // barycentric weight for corner C
    float normal_offset;  // offset along live triangle normal (m)
    uint point_first;     // index of point 0 in hair_points buffer
    uint point_count;     // number of control points along this strand (2..32)
    float root_width;     // ribbon width at root (m)
    float tip_width;      // ribbon width at tip (m)
};

// 64 bytes per strand control point.
struct Hair_Point {
    float4 pos_seg_len;    // xyz = simulated position (object space), w = rest segment length from k-1
    float4 vel_bend_len;   // xyz = velocity (object space), w = rest 2-hop bend length from k-2
    float4 rest_local;     // xyz = rest offset in scalp triangle TBN frame, w = stiffness weight [0..1]
    float4 prev_root;      // strand point 0: xyz = previous frame root position
};

// 48 bytes per rendered hair strand (primary guide or interpolated child).
struct Hair_Render_Strand {
    uint guide0;
    uint guide1;
    uint primitive;       // scalp triangle carrying this strand's root
    float weight0;
    float bary_u;
    float bary_v;
    float normal_offset;
    uint pad0;
    float3 rest_local_offset;
    uint pad1;
};

// 48 bytes per sphere or capsule collider (optional GPU bone attachment).
struct Hair_Collider {
    float3 point_a; // in object space; of a bone, where the scalp mesh has it at bind: what its Skin_Joint moves
    float radius;
    float3 point_b;
    int bone;      // joint index in scalp's skinned Pose_Slot; < 0 for object-space static
    uint kind;     // 0 = sphere, 1 = capsule
    float friction;
    uint pad0;
    uint pad1;
};

struct Skin_Joint {
    float4 current[3];
    float4 previous[3];
};

// Where a joint has a point of the mesh at bind, `frac` of the way from the frame before to this one.
float3 joint_point(Skin_Joint j, float3 p, float frac) {
    float3 before = float3(dot(j.previous[0].xyz, p) + j.previous[0].w, dot(j.previous[1].xyz, p) + j.previous[1].w, dot(j.previous[2].xyz, p) + j.previous[2].w);
    float3 now = float3(dot(j.current[0].xyz, p) + j.current[0].w, dot(j.current[1].xyz, p) + j.current[1].w, dot(j.current[2].xyz, p) + j.current[2].w);
    return lerp(before, now, frac);
}

float3 xform_vec(float4 r0, float4 r1, float4 r2, float3 v) {
    return float3(dot(r0.xyz, v), dot(r1.xyz, v), dot(r2.xyz, v));
}

void triangle_frame(float3 a, float3 b, float3 c, out float3 T, out float3 B, out float3 N) {
    float3 ab = b - a;
    float3 ac = c - a;
    float3 fn = cross(ab, ac);
    float fn2 = dot(fn, fn);
    N = fn2 > 1e-20 ? fn * rsqrt(fn2) : float3(0.0, 1.0, 0.0);
    float ab2 = dot(ab, ab);
    if (ab2 > 1e-20) {
        T = ab * rsqrt(ab2);
        T = T - N * dot(N, T);
        float t2 = dot(T, T);
        T = t2 > 1e-20 ? T * rsqrt(t2) : float3(1.0, 0.0, 0.0);
    } else {
        make_basis(N, T, B);
        return;
    }
    B = cross(N, T);
}

bool finite3(float3 v) { return !(any(isnan(v)) || any(isinf(v))); }

#endif
