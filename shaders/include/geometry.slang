// The geometry of the scene (render/geometry.odin): the vertices of the levels
// of the chains of the meshes, in words of vertex_words, and the indices of
// their triangles, 16 bits each, in index_words. A level has the streams
// asset.mesh_level_layout says, less its indices: the place of each vertex and
// its place in the next level, then its attributes, its second uv set, its
// color and its surface; after them, on a skinned mesh, its skin and the
// vertex of the level whose place its place in the next level is. A posed mesh
// has its vertices where a pose put them, a Posed_Vertex each, of one level a
// frame, with its way to the next one already in them.
#ifndef MIRAI_GEOMETRY_SLANG
#define MIRAI_GEOMETRY_SLANG
#include "posed.slang"

// A chain of levels of a mesh (asset.Mesh_Chain, render.Gpu_Chain). Its
// vertices are in the unit cube of its grid: a place of the mesh is
// corner + unit * span.
struct Chain {
    float3 corner;
    float span;         // metres of the side of its grid
    float3 bounds_min;  // of every level, in the space of the mesh
    uint first_level;
    float3 bounds_max;
    uint level_count;
    float4 uv;          // the lowest corner and the size of the box of its uvs
    float4 uv1;
    uint flags;         // CHAIN_FLAG_*
    uint first_number;  // the number of its first vertex, of its finest level
    float detail;       // the finest level it draws, between two while one that loaded arrives
    uint pad0;
};
// A level of a chain (render.Gpu_Level): where its vertices and its indices are, while they are there.
struct Level {
    uint word;          // of its streams in vertex_words
    uint vertex_count;
    uint first_index;
    uint index_count;
    float error;        // metres
    float spread;
    uint first_number;  // the number of its first vertex
    uint pad0;
};
[[vk::binding(SLOT_CHAINS, 0)]] StructuredBuffer<Chain> chains : register(MIRAI_REGISTER(t, SLOT_CHAINS), space0);
[[vk::binding(SLOT_LEVELS, 0)]] StructuredBuffer<Level> levels : register(MIRAI_REGISTER(t, SLOT_LEVELS), space0);
[[vk::binding(SLOT_INDICES, 0)]] StructuredBuffer<uint> index_words : register(MIRAI_REGISTER(t, SLOT_INDICES), space0);

uint level_index(uint at) { return (index_words[at >> 1u] >> ((at & 1u) * 16u)) & 0xffffu; }

uint chain_attribute_words(Chain c) { return (c.flags & CHAIN_FLAG_WIDE) != 0u ? ATTRIBUTE_WORDS_WIDE : ATTRIBUTE_WORDS; }
uint chain_uv1_words(Chain c) {
    if ((c.flags & CHAIN_FLAG_UV1) == 0u) return 0u;
    return (c.flags & CHAIN_FLAG_WIDE) != 0u ? UV1_WORDS_WIDE : UV1_WORDS;
}
// Where the streams of a level start.
uint level_attributes(Level l) { return l.word + l.vertex_count * PLACE_WORDS; }
uint level_uv1s(Chain c, Level l) { return level_attributes(l) + l.vertex_count * chain_attribute_words(c); }
uint level_colors(Chain c, Level l) { return level_uv1s(c, l) + l.vertex_count * chain_uv1_words(c); }
uint level_surfaces(Chain c, Level l) { return level_colors(c, l) + ((c.flags & CHAIN_FLAG_COLORS) != 0u ? l.vertex_count : 0u); }
uint level_skin(Chain c, Level l) { return level_surfaces(c, l) + ((c.flags & CHAIN_FLAG_SURFACE) != 0u ? l.vertex_count * SURFACE_WORDS : 0u); }
uint level_next(Chain c, Level l) { return level_skin(c, l) + l.vertex_count * SKIN_WORDS; }

// The place of a vertex in the unit cube of its chain, `morph` of its way to the next level.
float3 place_unit(uint places, uint vertex, float morph) {
    uint at = places + vertex * PLACE_WORDS;
    uint a = vertex_words[at], b = vertex_words[at + 1u], c = vertex_words[at + 2u];
    float3 here = float3(float(a & 0xffffu), float(a >> 16u), float(b & 0xffffu));
    float3 next = float3(float(b >> 16u), float(c & 0xffffu), float(c >> 16u));
    return lerp(here, next, morph) * (1.0 / 65535.0);
}

float2 uv_unpack(Chain c, uint at, float4 box, float morph) {
    if ((c.flags & CHAIN_FLAG_WIDE) != 0u) {
        return lerp(asfloat(uint2(vertex_words[at], vertex_words[at + 1u])), asfloat(uint2(vertex_words[at + 2u], vertex_words[at + 3u])), morph);
    }
    uint here = vertex_words[at], next = vertex_words[at + 1u];
    float2 unit = lerp(float2(float(here & 0xffffu), float(here >> 16u)), float2(float(next & 0xffffu), float(next >> 16u)), morph);
    return box.xy + unit * (1.0 / 65535.0) * box.zw;
}
// The uv of a vertex, `morph` of its way there.
float2 level_uv(Chain c, Level l, uint vertex, float morph) {
    return uv_unpack(c, level_attributes(l) + vertex * chain_attribute_words(c) + 2u, c.uv, morph);
}
// Its second uv, which is its uv in a mesh that has no other.
float2 level_uv1(Chain c, Level l, uint vertex, float morph, float2 uv) {
    if ((c.flags & CHAIN_FLAG_UV1) == 0u) return uv;
    return uv_unpack(c, level_uv1s(c, l) + vertex * chain_uv1_words(c), c.uv1, morph);
}

// A vertex as shading reads it, in the space of its mesh.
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

// Its normal and tangent, the normal `morph` of its way to the next level.
void level_frame(Chain c, Level l, uint vertex, float morph, out float3 normal, out float4 tangent) {
    uint at = level_attributes(l) + vertex * chain_attribute_words(c);
    uint packed = vertex_words[at], next_tangent = vertex_words[at + 1u];
    int2 far = int2(int(next_tangent << 24u) >> 24, int(next_tangent << 16u) >> 24);
    normal = normalize(lerp(unpack_normal(packed), oct_decode(clamp(float2(far) / 127.0, -1.0, 1.0)), morph));
    tangent = unpack_tangent_angle(packed, next_tangent >> 16u);
}

// A vertex of a level. posed: the first word of its chain as posed now
// (INVALID: as its level says), where its way to the next level is made.
Mesh_Point level_point(Chain c, Level l, uint vertex, float morph, uint posed) {
    Mesh_Point p;
    if (posed != INVALID) {
        Posed_Vertex v = posed_load(posed, vertex);
        p.position = v.position;
        p.normal = unpack_normal(v.normal);
        p.tangent = unpack_tangent(v.tangent);
    } else {
        p.position = c.corner + place_unit(l.word, vertex, morph) * c.span;
        level_frame(c, l, vertex, morph, p.normal, p.tangent);
    }
    p.uv = level_uv(c, l, vertex, morph);
    p.uv1 = level_uv1(c, l, vertex, morph, p.uv);
    p.color = (c.flags & CHAIN_FLAG_COLORS) != 0u ? unpack_rgba8(vertex_words[level_colors(c, l) + vertex]) : float4(1.0);
    p.surface = uint2(0u);
    if ((c.flags & CHAIN_FLAG_SURFACE) != 0u) {
        uint at = level_surfaces(c, l) + vertex * SURFACE_WORDS;
        p.surface = uint2(vertex_words[at] | MESH_SURFACE_SET, vertex_words[at + 1u]);
    }
    return p;
}

// Where the vertices of a chain of a mesh are posed now and in the frame
// before: INVALID where they are as its levels say.
uint chain_posed(Mesh mesh, Chain c) { return mesh.posed_word == INVALID ? INVALID : mesh.posed_word + c.first_number * POSED_WORDS; }
uint chain_posed_before(Mesh mesh, Chain c) { return mesh.previous_word == INVALID ? INVALID : mesh.previous_word + c.first_number * POSED_WORDS; }

// The material word of a slot of a mesh: the row of the table, and its source slot << 24.
uint mesh_material(Mesh mesh, uint slot) { return values[mesh.slot_word + slot]; }
#endif
