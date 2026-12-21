// The geometry of the scene, read here alone: the chains, levels and clusters
// of the meshes, their triangles and vertices, and where a skinned or
// deformed mesh is now (render/levels.odin, render/gpu_types.odin,
// asset/mesh.odin). The vertices and triangles of a cluster are read through
// the block of its level: the streams asset.mesh_level_layout lays out
// (where each vertex is and where it goes in the next level, its
// attributes, its second uv set, its color and its surface), then the
// vertices of the level each cluster names and the corners of its
// triangles. The includer declares the pools before it: vertex_words
// (SLOT_VERTICES), indices (SLOT_INDICES, the u32 pool) and meshes
// (SLOT_MESHES).
#ifndef MIRAI_GEOMETRY_SLANG
#define MIRAI_GEOMETRY_SLANG
#include "posed.slang"

// CLUSTER_DRAW_VERTICES: the vertices a draw gives a cluster, the corners of
// as many triangles as one has. A primitive a ray meets is the cluster among
// those of its mesh, then the triangle of the cluster in the low
// PRIMITIVE_TRIANGLE_BITS bits.

Cluster cluster_at(uint word) {
    Cluster c;
    c.level = indices[word];
    c.counts = indices[word + 1u];
    c.vertices = indices[word + 2u];
    c.triangles = indices[word + 3u];
    c.low = asfloat(uint3(indices[word + 4u], indices[word + 5u], indices[word + 6u]));
    c.high = asfloat(uint3(indices[word + 7u], indices[word + 8u], indices[word + 9u]));
    c.cone_chain = indices[word + 10u];
    c.first_triangle = indices[word + 11u];
    return c;
}
// A cluster of a mesh by its place among those of the mesh.
uint mesh_cluster_word(Mesh mesh, uint ordinal) { return mesh.cluster_word + ordinal * CLUSTER_WORDS; }
Cluster mesh_cluster(Mesh mesh, uint ordinal) { return cluster_at(mesh_cluster_word(mesh, ordinal)); }
uint cluster_vertex_count(Cluster c) { return (c.counts & 0xffu) + 1u; }
uint cluster_triangle_count(Cluster c) { return (c.counts >> 8u) & 0xffu; }
uint cluster_slot(Cluster c) { return (c.counts >> 16u) & 0x1fu; }
uint cluster_chain(Cluster c) { return c.cone_chain >> 16u; }

Level level_at(uint word) {
    Level l;
    l.base = indices[word];
    l.vertex_count = indices[word + 1u];
    l.error = asfloat(indices[word + 2u]);
    l.first_number = indices[word + 3u];
    l.first_cluster = indices[word + 4u];
    l.cluster_count = indices[word + 5u];
    l.chain = indices[word + 6u];
    return l;
}
uint mesh_level_word(Mesh mesh, uint level) { return mesh.level_word + level * LEVEL_WORDS; }
Level mesh_level(Mesh mesh, uint level) { return level_at(mesh_level_word(mesh, level)); }
// The clusters of a level of a mesh: its first, and how many.
uint2 mesh_level_clusters(Mesh mesh, uint level) {
    uint word = mesh_level_word(mesh, level);
    return uint2(indices[word + 4u], indices[word + 5u]);
}
// Whether the block of a level is in the vertex pool: the root of a mesh
// always is; a finer level of a streamed mesh (MESH_FLAG_STREAMED) while the
// pools hold it.
bool level_resident(Mesh mesh, uint level) { return indices[mesh_level_word(mesh, level)] != INVALID; }
bool cluster_resident(Mesh mesh, Cluster c) { return level_resident(mesh, c.level); }

Chain chain_at(uint word) {
    Chain c;
    c.corner = asfloat(uint3(indices[word], indices[word + 1u], indices[word + 2u]));
    c.span = asfloat(indices[word + 3u]);
    c.bounds_min = asfloat(uint3(indices[word + 4u], indices[word + 5u], indices[word + 6u]));
    c.bounds_max = asfloat(uint3(indices[word + 7u], indices[word + 8u], indices[word + 9u]));
    c.uv = asfloat(uint4(indices[word + 10u], indices[word + 11u], indices[word + 12u], indices[word + 13u]));
    c.uv1 = asfloat(uint4(indices[word + 14u], indices[word + 15u], indices[word + 16u], indices[word + 17u]));
    c.first_level = indices[word + 18u];
    c.level_count = indices[word + 19u];
    c.flags = indices[word + 20u];
    c.first_number = indices[word + 21u];
    c.detail = asfloat(indices[word + 22u]);
    c.wanted = indices[word + 23u];
    return c;
}
uint mesh_chain_word(Mesh mesh, uint chain) { return mesh.chain_word + chain * CHAIN_WORDS; }
Chain mesh_chain(Mesh mesh, uint chain) { return chain_at(mesh_chain_word(mesh, chain)); }

// The color of a vertex of an instance by its number in its mesh: of the
// colors the instance was given, else the one its mesh has.
float4 instance_vertex_color(Instance inst, uint number, float4 color) {
    return number < inst.color_count ? unpack_rgba8(vertex_words[inst.colors + number]) : color;
}

// What the vertices of a cluster are read by: of its chain, the grid of its
// places, the boxes of its uvs and the streams its levels have; where each
// stream of the block of its level starts in the vertex pool, then the
// vertices of the level it names and its triangles; and the number of the
// first vertex of its level.
struct Cluster_Block {
    float3 corner;
    float span;
    float4 uv_box;
    float4 uv1_box;
    uint flags;
    uint places;
    uint attributes;
    uint uv1s;
    uint colors;
    uint surfaces;
    uint vertices;
    uint triangles;
    uint first_number;
};
uint chain_place_words(uint flags) { return (flags & CHAIN_FLAG_EXACT) != 0u ? EXACT_PLACE_WORDS : PLACE_WORDS; }
uint chain_attribute_words(uint flags) { return (flags & CHAIN_FLAG_WIDE) != 0u ? ATTRIBUTE_WORDS_WIDE : ATTRIBUTE_WORDS; }
uint chain_uv1_words(uint flags) {
    if ((flags & CHAIN_FLAG_UV1) == 0u) return 0u;
    return (flags & CHAIN_FLAG_WIDE) != 0u ? UV1_WORDS_WIDE : UV1_WORDS;
}
// The block of a level of a mesh, whose row is l.
Cluster_Block level_block(Mesh mesh, Level l) {
    Chain ch = mesh_chain(mesh, l.chain);
    Cluster_Block b;
    b.corner = ch.corner;
    b.span = ch.span;
    b.uv_box = ch.uv;
    b.uv1_box = ch.uv1;
    b.flags = ch.flags;
    b.places = l.base;
    b.attributes = b.places + l.vertex_count * chain_place_words(ch.flags);
    b.uv1s = b.attributes + l.vertex_count * chain_attribute_words(ch.flags);
    b.colors = b.uv1s + l.vertex_count * chain_uv1_words(ch.flags);
    b.surfaces = b.colors + ((ch.flags & CHAIN_FLAG_COLORS) != 0u ? l.vertex_count : 0u);
    b.vertices = l.base;
    b.triangles = l.base;
    b.first_number = l.first_number;
    return b;
}
// Of a cluster, from the word of its level in the index pool.
Cluster_Block cluster_block_at(Mesh mesh, Cluster c, uint level_word) {
    Cluster_Block b = level_block(mesh, level_at(level_word));
    b.vertices += c.vertices;
    b.triangles += c.triangles;
    return b;
}
Cluster_Block cluster_block(Mesh mesh, Cluster c) { return cluster_block_at(mesh, c, mesh_level_word(mesh, c.level)); }

// The vertex of its level a vertex of a cluster is, and its number in its mesh.
uint block_vertex(Cluster_Block b, uint local) { return (vertex_words[b.vertices + local / 2u] >> ((local & 1u) * 16u)) & 0xffffu; }
uint block_number(Cluster_Block b, uint local) { return b.first_number + block_vertex(b, local); }

// The normal of a vertex of a cluster as its level packs it (unpack_normal).
uint block_normal_packed(Cluster_Block b, uint local) { return vertex_words[b.attributes + block_vertex(b, local) * chain_attribute_words(b.flags)]; }

// The vertex of its cluster a corner of a cluster names: corner 3t + k is
// corner k of triangle t.
uint block_corner(Cluster_Block b, uint corner) {
    return (vertex_words[b.triangles + corner / 4u] >> ((corner & 3u) * 8u)) & 0xffu;
}
uint3 block_triangle(Cluster_Block b, uint t) {
    return uint3(block_corner(b, t * 3u), block_corner(b, t * 3u + 1u), block_corner(b, t * 3u + 2u));
}
uint cluster_corner(Mesh mesh, Cluster c, uint corner) { return block_corner(cluster_block(mesh, c), corner); }
uint3 cluster_triangle(Mesh mesh, Cluster c, uint t) { return block_triangle(cluster_block(mesh, c), t); }

// A live pose of a mesh (render.Gpu_Pose), stored in the index pool at
// Instance.pose_slot: the vertices of its mesh by their numbers from
// first_vertex, vertices_posed of them (those of every level, or of the
// finest alone with POSE_FLAG_LEVEL0), and the boxes of its clusters from
// first_cluster. lod_reach: how far a posed vertex has gone past the box of
// its chain at rest.
struct Pose_Slot {
    uint posed_word;
    uint previous_word;
    uint part_word;
    uint part_layers;
    uint bounds_word;
    uint vertices_posed;
    uint first_vertex;
    uint first_cluster;
    uint flags;
    float lod_reach;
    uint bvh_root;
    uint triangle_offset;
};
Pose_Slot pose_at(uint slot) {
    Pose_Slot p;
    p.posed_word = indices[slot];
    p.previous_word = indices[slot + 1u];
    p.part_word = indices[slot + 2u];
    p.part_layers = indices[slot + 3u];
    p.bounds_word = indices[slot + 4u];
    p.vertices_posed = indices[slot + 5u];
    p.first_vertex = indices[slot + 6u];
    p.first_cluster = indices[slot + 7u];
    p.flags = indices[slot + 8u];
    p.lod_reach = asfloat(indices[slot + 9u]);
    p.bvh_root = indices[slot + 10u];
    p.triangle_offset = indices[slot + 11u];
    return p;
}
// Whether a pose holds the vertices of a cluster: of a level it holds all or none.
bool pose_holds(Pose_Slot p, Cluster_Block b) {
    return p.posed_word != INVALID && b.first_number >= p.first_vertex && b.first_number - p.first_vertex < p.vertices_posed;
}

// The box and the cone of the normals of cluster k of a pose as posed now;
// false where the pose has none for it.
struct Posed_Bounds { float3 low; float3 high; bool cone; float3 axis; float cutoff; };
bool posed_bounds(Pose_Slot pose, uint k, out Posed_Bounds b) {
    b.low = float3(0.0);
    b.high = float3(0.0);
    b.cone = false;
    b.axis = float3(0.0, 0.0, 1.0);
    b.cutoff = 1.0;
    if (pose.bounds_word == INVALID || k < pose.first_cluster) return false;
    uint at = pose.bounds_word + (k - pose.first_cluster) * POSED_BOUNDS_WORDS;
    uint flags = vertex_words[at + 3u];
    if ((flags & POSED_BOUNDS_BOX) == 0u) return false;
    b.low = asfloat(uint3(vertex_words[at], vertex_words[at + 1u], vertex_words[at + 2u]));
    b.high = asfloat(uint3(vertex_words[at + 4u], vertex_words[at + 5u], vertex_words[at + 6u]));
    b.cone = (flags & POSED_BOUNDS_CONE) != 0u;
    b.cutoff = float(int(flags << 16u) >> 24) / 127.0;
    uint axis = vertex_words[at + 7u];
    b.axis = oct_decode(max(float2(float(int(axis << 24u) >> 24), float(int(axis << 16u) >> 24)) / 127.0, float2(-1.0)));
    return true;
}
// The material word of the slot of a cluster: the row of the table, and its source slot << 24.
uint cluster_material(Mesh mesh, Cluster c) { return indices[mesh.slot_word + cluster_slot(c)]; }

// The box of a cluster in the space of its mesh, over where its vertices are
// in its level and in the next.
void cluster_box(Mesh mesh, Cluster c, out float3 low, out float3 high) {
    low = c.low;
    high = c.high;
}

// A vertex of a mesh as shading reads it, in the space of the mesh.
struct Mesh_Point {
    float3 position;
    float3 normal;  // unit
    float4 tangent; // xyz along u, w the sign of its bitangent, sign * cross(normal, tangent)
    float2 uv;
    float2 uv1;
    float4 color;
    // A far mesh says its surface at each vertex (asset.Surface_Vertex):
    // roughness and metallic in x, MESH_SURFACE_SET with them, and the
    // emission in y; 0 for the others, whose material says it.
    uint2 surface;
};
#define MESH_SURFACE_SET (1u << 31u)

// Where a vertex of a level is, `along` of its way to where it goes in the
// next level (0: where its level has it). Every cluster of a chain under an
// instance takes the same along, so a vertex two of them share stays where
// both have it.
float3 block_place(Cluster_Block b, uint vertex, float along) {
    float3 here, next;
    if ((b.flags & CHAIN_FLAG_EXACT) != 0u) {
        uint at = b.places + vertex * EXACT_PLACE_WORDS;
        here = asfloat(uint3(vertex_words[at], vertex_words[at + 1u], vertex_words[at + 2u]));
        if (along <= 0.0) return here;
        next = asfloat(uint3(vertex_words[at + 3u], vertex_words[at + 4u], vertex_words[at + 5u]));
    } else {
        uint at = b.places + vertex * PLACE_WORDS;
        uint x = vertex_words[at], y = vertex_words[at + 1u];
        here = b.corner + float3(float(x & 0xffffu), float(x >> 16u), float(y & 0xffffu)) * b.span;
        if (along <= 0.0) return here;
        uint z = vertex_words[at + 2u];
        next = b.corner + float3(float(y >> 16u), float(z & 0xffffu), float(z >> 16u)) * b.span;
    }
    return lerp(here, next, along);
}
// Its normal, `along` of its way to the one of the next level, and its tangent.
void block_frame(Cluster_Block b, uint vertex, float along, out float3 normal, out float4 tangent, bool tangents = true) {
    uint at = b.attributes + vertex * chain_attribute_words(b.flags);
    uint packed = vertex_words[at], next_tangent = vertex_words[at + 1u];
    normal = unpack_normal(packed);
    tangent = tangents ? unpack_tangent_angle(packed, next_tangent >> 16u) : float4(0.0);
    if (along > 0.0) {
        float2 far = float2(float(int(next_tangent << 24u) >> 24), float(int(next_tangent << 16u) >> 24)) / 127.0;
        normal = normalize(lerp(normal, oct_decode(max(far, float2(-1.0))), along));
    }
}
float2 uv_unpack(bool wide, uint at, float4 box, float along) {
    if (wide) {
        float2 here = asfloat(uint2(vertex_words[at], vertex_words[at + 1u]));
        return along > 0.0 ? lerp(here, asfloat(uint2(vertex_words[at + 2u], vertex_words[at + 3u])), along) : here;
    }
    uint w = vertex_words[at];
    float2 unit = float2(float(w & 0xffffu), float(w >> 16u));
    if (along > 0.0) {
        uint n = vertex_words[at + 1u];
        unit = lerp(unit, float2(float(n & 0xffffu), float(n >> 16u)), along);
    }
    return box.xy + unit * (1.0 / 65535.0) * box.zw;
}
// The uv of a set (0 or 1) of a vertex of a level: a chain without a second set gives the first.
float2 block_level_uv(Cluster_Block b, uint vertex, uint set, float along) {
    bool wide = (b.flags & CHAIN_FLAG_WIDE) != 0u;
    if (set == 1u && (b.flags & CHAIN_FLAG_UV1) != 0u) return uv_unpack(wide, b.uv1s + vertex * chain_uv1_words(b.flags), b.uv1_box, along);
    return uv_unpack(wide, b.attributes + vertex * chain_attribute_words(b.flags) + 2u, b.uv_box, along);
}

// The place of a vertex of a cluster at rest.
float3 block_rest_position(Mesh mesh, Cluster c, Cluster_Block b, uint local, float along = 0.0) { return block_place(b, block_vertex(b, local), along); }
float3 cluster_rest_position(Mesh mesh, Cluster c, uint local) { return block_rest_position(mesh, c, cluster_block(mesh, c), local); }

// The uv of a set (0 or 1) of a vertex of a cluster, alone: what a mask map reads.
float2 block_uv_at(Mesh mesh, Cluster c, Cluster_Block b, uint local, uint set, float along = 0.0) {
    return block_level_uv(b, block_vertex(b, local), set, along);
}

// The tangent of a vertex of a cluster (Mesh_Point.tangent), alone: what a
// stage that needs it only for some materials reads where it does.
float4 block_tangent_at(Mesh mesh, Cluster c, Cluster_Block b, uint local, uint posed_word, uint first_vertex = 0u) {
    if (posed_word != INVALID) return unpack_tangent(posed_load(posed_word, block_number(b, local) - first_vertex).tangent);
    uint at = b.attributes + block_vertex(b, local) * chain_attribute_words(b.flags);
    return unpack_tangent_angle(vertex_words[at], vertex_words[at + 1u] >> 16u);
}
// A vertex of a level: posed at posed_word (by its number less first_vertex),
// or at rest with INVALID, `along` of its way to the next level.
// tangents: false leaves the tangent out, for materials that read none.
Mesh_Point level_point(Cluster_Block b, uint vertex, uint posed_word, uint first_vertex = 0u, float along = 0.0, bool tangents = true) {
    Mesh_Point p;
    p.uv = block_level_uv(b, vertex, 0u, along);
    p.uv1 = (b.flags & CHAIN_FLAG_UV1) != 0u ? block_level_uv(b, vertex, 1u, along) : p.uv;
    p.color = (b.flags & CHAIN_FLAG_COLORS) != 0u ? unpack_rgba8(vertex_words[b.colors + vertex]) : float4(1.0);
    p.surface = uint2(0u, 0u);
    if ((b.flags & CHAIN_FLAG_SURFACE) != 0u) {
        uint at = b.surfaces + vertex * SURFACE_WORDS;
        p.surface = uint2(vertex_words[at] | MESH_SURFACE_SET, vertex_words[at + 1u]);
    }
    p.tangent = float4(0.0);
    if (posed_word != INVALID) {
        Posed_Vertex posed = posed_load(posed_word, b.first_number + vertex - first_vertex);
        p.position = posed.position;
        p.normal = unpack_normal(posed.normal);
        if (tangents) p.tangent = unpack_tangent(posed.tangent);
    } else {
        p.position = block_place(b, vertex, along);
        block_frame(b, vertex, along, p.normal, p.tangent, tangents);
    }
    return p;
}
// Of a vertex of a cluster.
Mesh_Point block_point_at(Mesh mesh, Cluster c, Cluster_Block b, uint local, uint posed_word, uint first_vertex = 0u, float along = 0.0, bool tangents = true) {
    return level_point(b, block_vertex(b, local), posed_word, first_vertex, along, tangents);
}
// A vertex of a mesh at rest by its number, for what walks the vertices
// without their clusters; false where the pools do not hold its level.
bool mesh_number_point(Mesh mesh, uint number, out Mesh_Point p) {
    p = (Mesh_Point)0;
    for (uint level = 0u; level < mesh.level_count; level++) {
        Level l = mesh_level(mesh, level);
        if (number < l.first_number || number - l.first_number >= l.vertex_count) continue;
        if (l.base == INVALID) return false;
        p = level_point(level_block(mesh, l), number - l.first_number, INVALID);
        return true;
    }
    return false;
}
Mesh_Point cluster_point_at(Mesh mesh, Cluster c, uint local, uint posed_word, uint first_vertex = 0u) { return block_point_at(mesh, c, cluster_block(mesh, c), local, posed_word, first_vertex); }
// A vertex of a cluster at rest.
Mesh_Point cluster_point(Mesh mesh, Cluster c, uint local) { return cluster_point_at(mesh, c, local, INVALID, 0u); }
// Where it was in the frame before: a mesh that is not posed does not move.
float3 block_position_previous(Mesh mesh, Cluster c, Cluster_Block b, uint local, uint previous_word, uint first_vertex = 0u, float along = 0.0) {
    return previous_word != INVALID ? posed_position(previous_word, block_number(b, local) - first_vertex) : block_rest_position(mesh, c, b, local, along);
}
float3 cluster_position_previous(Mesh mesh, Cluster c, uint local, uint previous_word, uint first_vertex = 0u) {
    return block_position_previous(mesh, c, cluster_block(mesh, c), local, previous_word, first_vertex);
}

// The cluster of a mesh and the triangle of it a primitive a ray met names.
uint primitive_cluster(uint primitive) { return primitive >> PRIMITIVE_TRIANGLE_BITS; }
uint primitive_triangle(uint primitive) { return primitive & ((1u << PRIMITIVE_TRIANGLE_BITS) - 1u); }

// Where a pose holds the vertices of a block: its posed word and first
// vertex, else INVALID (they are where they rest).
uint2 pose_of_block(uint pose_slot, Cluster_Block b) {
    if (pose_slot == INVALID) return uint2(INVALID, 0u);
    Pose_Slot p = pose_at(pose_slot);
    return pose_holds(p, b) ? uint2(p.posed_word, p.first_vertex) : uint2(INVALID, 0u);
}

// A triangle of the mesh of an instance where it is now: its corners, with
// the colors of the instance, and the material word of its slot.
struct Mesh_Triangle {
    Mesh_Point a;
    Mesh_Point b;
    Mesh_Point c;
    uint material;
};
Mesh_Triangle mesh_triangle(Instance inst, Mesh mesh, uint primitive) {
    Cluster c = mesh_cluster(mesh, primitive_cluster(primitive));
    Cluster_Block block = cluster_block(mesh, c);
    uint3 corners = block_triangle(block, primitive_triangle(primitive));
    uint2 posed = pose_of_block(inst.pose_slot, block);
    Mesh_Triangle t;
    t.a = block_point_at(mesh, c, block, corners.x, posed.x, posed.y);
    t.b = block_point_at(mesh, c, block, corners.y, posed.x, posed.y);
    t.c = block_point_at(mesh, c, block, corners.z, posed.x, posed.y);
    t.a.color = instance_vertex_color(inst, block_number(block, corners.x), t.a.color);
    t.b.color = instance_vertex_color(inst, block_number(block, corners.y), t.b.color);
    t.c.color = instance_vertex_color(inst, block_number(block, corners.z), t.c.color);
    t.material = cluster_material(mesh, c);
    return t;
}
// Its corners alone, and the material word, at pose_slot (INVALID: at rest).
void mesh_triangle_positions_posed(Mesh mesh, uint pose_slot, uint primitive, out float3 a, out float3 b, out float3 d, out uint material) {
    Cluster c = mesh_cluster(mesh, primitive_cluster(primitive));
    Cluster_Block block = cluster_block(mesh, c);
    uint3 corners = block_triangle(block, primitive_triangle(primitive));
    uint2 posed = pose_of_block(pose_slot, block);
    if (posed.x != INVALID) {
        a = posed_position(posed.x, block_number(block, corners.x) - posed.y);
        b = posed_position(posed.x, block_number(block, corners.y) - posed.y);
        d = posed_position(posed.x, block_number(block, corners.z) - posed.y);
    } else {
        a = block_rest_position(mesh, c, block, corners.x);
        b = block_rest_position(mesh, c, block, corners.y);
        d = block_rest_position(mesh, c, block, corners.z);
    }
    material = cluster_material(mesh, c);
}
void mesh_triangle_positions(Instance inst, Mesh mesh, uint primitive, out float3 a, out float3 b, out float3 d, out uint material) {
    mesh_triangle_positions_posed(mesh, inst.pose_slot, primitive, a, b, d, material);
}
// The material word of the triangle a primitive names, without its corners.
uint mesh_primitive_material(Mesh mesh, uint primitive) {
    return cluster_material(mesh, mesh_cluster(mesh, primitive_cluster(primitive)));
}
#endif
