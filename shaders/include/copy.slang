// A copy the cull of a view lists (cull_copies.comp) and its vertices: the
// rasters of its depth (visibility.vert) and the resolve of its triangles
// (resolve.frag) place them with these functions alone, so at the same bits.
#ifndef MIRAI_COPY_SLANG
#define MIRAI_COPY_SLANG
#include "scene.slang"
#include <extension_vertex.slang>

struct Copy {
    float4 world[3];  // rows: from the unit cube of its chain to the world; of a posed one, from the space of its mesh
    uint instance;    // an instance index (scene_instance), | COPY_MIRRORED
    uint material;    // the row it shows
    uint chain;
    uint shape;       // its way to the next level, unorm16 | its level << COPY_LEVEL_SHIFT | COPY_POSED
};
// Of a draw: the copy of each of its instances.
struct Listed {
    uint copy;
    uint word;        // of the places of its level, or of its posed vertices
    uint shape;
    uint triangle;    // its first one, of those of index_words
};
#ifdef COPIES_WRITABLE
[[vk::binding(SLOT_COPIES, 0)]] RWStructuredBuffer<Copy> copies : register(MIRAI_REGISTER(u, SLOT_COPIES), space0);
#else
[[vk::binding(SLOT_COPIES, 0)]] StructuredBuffer<Copy> copies : register(MIRAI_REGISTER(t, SLOT_COPIES), space0);
#endif

uint copy_index(Copy c) { return c.instance & COPY_INSTANCE; }
bool copy_mirrored(Copy c) { return (c.instance & COPY_MIRRORED) != 0u; }
bool copy_posed(uint shape) { return (shape & COPY_POSED) != 0u; }
float shape_morph(uint shape) { return float(shape & 0xffffu) / 65535.0; }
uint shape_level(uint shape) { return (shape >> COPY_LEVEL_SHIFT) & 15u; }
uint shape_pack(float level, bool posed) {
    uint whole = uint(level);
    return uint(frac(level) * 65535.0 + 0.5) | (whole << COPY_LEVEL_SHIFT) | (posed ? COPY_POSED : 0u);
}

// From the unit cube of a chain to the world, through the transform of its mesh.
void chain_world(Chain c, float4 world[3], out float4 unit[3]) {
    for (uint row = 0u; row < 3u; row++) unit[row] = float4(world[row].xyz * c.span, dot(world[row].xyz, c.corner) + world[row].w);
}

// A normal through a transform: by its cofactors, which are the inverse
// transpose times its determinant.
float3 cofactor_normal(float4 m[3], float3 n, bool mirrored) {
    float3 r = cross(m[1].xyz, m[2].xyz) * n.x + cross(m[2].xyz, m[0].xyz) * n.y + cross(m[0].xyz, m[1].xyz) * n.z;
    return normalize(mirrored ? -r : r);
}

// Its own color of a vertex of an instance, in place of that of the mesh.
float4 instance_vertex_color(Instance inst, uint number, float4 color) {
    return number < inst.color_count ? unpack_rgba8(vertex_words[inst.colors + number]) : color;
}

// What the vertex hook moves a copy by, now and in the frame before (cull_copies.comp).
#ifdef MIRAI_HOOK_VERTEX
struct Copy_Moved { float4 now; float4 before; };
float3 copy_hooked(Copy c, float3 world, float4 color, float4 moved) {
    if (all(moved == 0.0)) return world;
    // The place of its instance is that of the corner of its mesh.
    Chain chain = chains[c.chain];
    float3 pivot = transform_point(c.world, -chain.corner / chain.span);
    return mirai_batch_vertex(world, pivot, color, moved);
}
#endif

// Two copies at one depth are drawn in no order: each is nearer by steps of
// its own, the same in every pass, under what a depth holds.
float copy_depth_bias(Copy c) {
    uint h = (copy_index(c) * 2654435761u) ^ (c.material * 2246822519u) ^ (c.chain * 3266489917u);
    return 1.0 + float((h >> 24u) & 7u) * (1.0 / 8388608.0);
}
float4 copy_clip(Copy c, float3 world) {
    float4 clip = view_clip(world);
    clip.z *= copy_depth_bias(c);
    return clip;
}
#endif
