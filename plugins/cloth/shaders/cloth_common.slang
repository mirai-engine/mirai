//! mirai constant CLOTH_FLUID_MAX uint ../runtime/cloth.odin
#ifndef MIRAI_CLOTH_COMMON_SLANG
#define MIRAI_CLOTH_COMMON_SLANG

#include <constants/plugins/cloth.slang>

// 128 bytes per simulated particle: what the solver moves. A reset fills it from its Cloth_Rest.
struct Cloth_Particle {
    float4 pos_inv_mass; // xyz position in the space of the entity, w 1/kg (0 = pinned)
    float4 prev_pos;     // xyz where the substep started
    float4 vel;          // xyz m/s: in the world, along the axes of the entity, less what Cloth.inertia_scale leaves out
    float4 prev_ref;     // xyz where the animated pose had it the frame before
    float4 curr_ref;     // xyz where the animated pose has it
    float4 ref_normal;   // xyz the normal of the animated pose
    float4 normal;       // xyz the normal of the cloth around it
    float4 aero;         // xyz m/s^2 the air gives it
};

// 96 bytes per particle: what it is made of.
struct Cloth_Rest {
    float4 pos_inv_area;  // xyz position at bind, w 1/m^2 over a third of the area of its triangles (0 = pinned)
    float4 normal_tether; // xyz normal at bind, w metres along the surface to its tether anchor (0 = none)
    float4 maps;          // max distance, backstop distance, backstop radius, animation drive: each [0..1] of the Cloth's
    uint tether_anchor;   // particle; INVALID = none
    uint corner_first;    // of its Cloth_Corner rows
    uint corner_count;
    uint pad0;
    uint joints0;         // eight joints of the mesh the entity shows, 16 bits each
    uint joints1;
    uint joints2;
    uint joints3;
    uint weights0;        // their weights, 8 bits each, adding up to 255; none: it stays at bind
    uint weights1;
    uint pad1;
    uint pad2;
};

// 24 bytes per graph-colored constraint. Stretch: a and b the ends of an edge, rest its length.
// Bend: a and b the edge two triangles share, c and d the vertices across it, rest their signed
// dihedral angle. scale is what the compliance of the Cloth is multiplied by.
struct Cloth_Constraint {
    uint a;
    uint b;
    uint c;
    uint d;
    float rest;
    float scale;
};

// 16 bytes per triangle of the cloth, as particles.
struct Cloth_Tri {
    uint p0;
    uint p1;
    uint p2;
    uint pad;
};

// 8 bytes per triangle around a particle: the two others of it, in winding order.
struct Cloth_Corner {
    uint b;
    uint c;
};

// 24 bytes per vertex the entity draws.
struct Cloth_Bind {
    uint tri;       // of the cloth; INVALID = the vertex keeps the pose it has
    float bary_u;   // the weight of p1
    float bary_v;   // the weight of p2
    float offset_t; // metres from that point along the tangent,
    float offset_b; // the bitangent
    float offset_n; // and the normal there
};

// 48 bytes per sphere or capsule collider (optional GPU bone attachment).
struct Cloth_Collider {
    float3 point_a; // in object space; of a bone, where the mesh has it at bind: what its Skin_Joint moves
    float radius;   // metres, at point_a
    float3 point_b;
    int bone;       // joint index in entity's skinned Pose_Slot; < 0 for object-space static
    uint kind;      // 0 = sphere, 1 = capsule
    float friction;
    float radius_b; // metres, at point_b of a capsule
    uint pad0;
};

// 96 bytes per fluid region (plane or oriented box, wet or dry).
struct Cloth_Fluid_Region {
    float4 inv_row0;
    float4 inv_row1;
    float4 inv_row2;
    float4 extents;   // xyz box half-extents
    float4 origin_y;  // w = plane surface Y
    uint kind;        // 0 = plane, 1 = box
    uint dry;         // 0 = fluid (wet), 1 = dry box
    uint pad0;
    uint pad1;
};

struct Cloth_Fluid_Env {
    uint count;
    uint pad0;
    uint pad1;
    uint pad2;
    Cloth_Fluid_Region regions[CLOTH_FLUID_MAX];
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

float3 xform_point(float4 r0, float4 r1, float4 r2, float3 p) {
    return float3(dot(r0.xyz, p) + r0.w, dot(r1.xyz, p) + r1.w, dot(r2.xyz, p) + r2.w);
}

float3 xform_vec(float4 r0, float4 r1, float4 r2, float3 v) {
    return float3(dot(r0.xyz, v), dot(r1.xyz, v), dot(r2.xyz, v));
}

bool finite3(float3 v) { return !(any(isnan(v)) || any(isinf(v))); }

#endif
