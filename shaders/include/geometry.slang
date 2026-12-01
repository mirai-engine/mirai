// The geometry of the scene (render/geometry.odin): the vertices of the levels
// of the chains of the meshes, in words of vertex_words, and the indices of
// their triangles, 16 bits each, in index_words. A level has the streams
// asset.mesh_level_layout says, less its indices: the place of each vertex and
// its place in the next level, then its attributes, its second uv set, its
// color and its surface. A posed mesh has its vertices where a pose put them, a
// Posed_Vertex each, of one level a frame, with its way to the next one already
// in them.
#ifndef MIRAI_GEOMETRY_SLANG
#define MIRAI_GEOMETRY_SLANG
#include "posed.slang"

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

// The place of a vertex in the unit cube of its chain, `morph` of its way to the next level.
float3 place_unit(uint places, uint vertex, float morph) {
    uint at = places + vertex * PLACE_WORDS;
    uint a = vertex_words[at], b = vertex_words[at + 1u], c = vertex_words[at + 2u];
    float3 here = float3(float(a & 0xffffu), float(a >> 16u), float(b & 0xffffu));
    float3 next = float3(float(b >> 16u), float(c & 0xffffu), float(c >> 16u));
    return lerp(here, next, morph) * (1.0 / 65535.0);
}

float2 uv_narrow(uint here, uint next, float4 box, float morph) {
    float2 unit = lerp(float2(float(here & 0xffffu), float(here >> 16u)), float2(float(next & 0xffffu), float(next >> 16u)), morph);
    return box.xy + unit * (1.0 / 65535.0) * box.zw;
}
float2 uv_wide(uint at, float morph) {
    return lerp(asfloat(uint2(vertex_words[at], vertex_words[at + 1u])), asfloat(uint2(vertex_words[at + 2u], vertex_words[at + 3u])), morph);
}
float2 uv_unpack(Chain c, uint at, float4 box, float morph) {
    if ((c.flags & CHAIN_FLAG_WIDE) != 0u) return uv_wide(at, morph);
    return uv_narrow(vertex_words[at], vertex_words[at + 1u], box, morph);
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

float4 chain_color(Chain c, Level l, uint vertex) {
    return (c.flags & CHAIN_FLAG_COLORS) != 0u ? unpack_rgba8(vertex_words[level_colors(c, l) + vertex]) : float4(1.0);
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
    // emission in y (nits, rgb9e5); 0 for the others, whose material says it.
    uint2 surface;
};
#define MESH_SURFACE_SET (1u << 31u)

void frame_unpack(uint packed, uint next_tangent, float morph, out float3 normal, out float4 tangent) {
    int2 far = int2(int(next_tangent << 24u) >> 24, int(next_tangent << 16u) >> 24);
    normal = normalize(lerp(unpack_normal(packed), oct_decode(clamp(float2(far) / 127.0, -1.0, 1.0)), morph));
    tangent = unpack_tangent_angle(packed, next_tangent >> 16u);
}
// Its normal and tangent, the normal `morph` of its way to the next level.
void level_frame(Chain c, Level l, uint vertex, float morph, out float3 normal, out float4 tangent) {
    uint at = level_attributes(l) + vertex * chain_attribute_words(c);
    frame_unpack(vertex_words[at], vertex_words[at + 1u], morph, normal, tangent);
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
    p.color = chain_color(c, l, vertex);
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

// A vertex of a mesh at rest, by its number among those of its finest levels.
Mesh_Point mesh_point(Mesh mesh, uint number) {
    uint last = mesh.chain_first + max(mesh.chain_count, 1u) - 1u;
    uint row = mesh.chain_first;
    while (row < last && number >= chains[row].first_number + levels[chains[row].first_level].vertex_count) row++;
    Chain c = chains[row];
    return level_point(c, levels[c.first_level], number - c.first_number, 0.0, INVALID);
}

// The chain of a triangle counted over the finest levels of the chains of a
// mesh, one after another: `triangle` becomes its own in the chain. INVALID
// past them all.
uint mesh_triangle_chain(Mesh mesh, inout uint triangle) {
    for (uint row = mesh.chain_first; row < mesh.chain_first + mesh.chain_count; row++) {
        uint count = levels[chains[row].first_level].index_count / 3u;
        if (triangle < count) return row;
        triangle -= count;
    }
    return INVALID;
}
// The triangles of those levels.
uint mesh_triangle_count(Mesh mesh) {
    uint count = 0u;
    for (uint row = mesh.chain_first; row < mesh.chain_first + mesh.chain_count; row++) count += levels[chains[row].first_level].index_count / 3u;
    return count;
}
uint3 level_triangle(Level l, uint triangle) {
    uint at = l.first_index + triangle * 3u;
    return uint3(level_index(at), level_index(at + 1u), level_index(at + 2u));
}

// Its own color of a vertex of an instance, in place of that of the mesh.
float4 instance_vertex_color(Instance inst, uint number, float4 color) {
    return number < inst.color_count ? unpack_rgba8(vertex_words[inst.colors + number]) : color;
}
#endif
