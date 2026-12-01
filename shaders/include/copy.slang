// A copy the cull of a view lists (cull_copies.comp) and its vertices: the
// rasters of its depth (visibility.vert) and the resolve of its triangles
// (resolve.frag) place them with these functions alone, so at the same bits.
#ifndef MIRAI_COPY_SLANG
#define MIRAI_COPY_SLANG
#include "scene.slang"
#include <extension_vertex.slang>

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
bool copy_rich(Copy c) { return (c.shape & COPY_RICH) != 0u; }
bool copy_wide(Copy c) { return (c.shape & COPY_WIDE) != 0u; }
bool copy_colored(Copy c) { return (c.shape & COPY_COLORED) != 0u; }
bool copy_swayed(Copy c) { return (c.shape & COPY_SWAYED) != 0u; }
float copy_wet(Copy c) { return float(c.shape >> COPY_WET_SHIFT) / 127.0; }

// Where a view has the vertices of a chain of a posed mesh of an instance with
// those flags, now and in the frame before: the part of a skinned mesh it does
// not draw is collapsed.
uint2 chain_posed_words(Mesh mesh, Chain c, uint flags) {
    if (mesh.part_word == INVALID || view_draws_layers(mesh.part_layers, flags)) return uint2(chain_posed(mesh, c), chain_posed_before(mesh, c));
    uint now = mesh.part_word + c.first_number * POSED_WORDS;
    return uint2(now, now + mesh.number_count * POSED_WORDS);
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

// What the vertex hook moves a copy by, now and in the frame before (cull_copies.comp).
// pivot: the place of its instance.
struct Copy_Moved { float4 now; float4 before; float4 pivot; };
#ifdef MIRAI_HOOK_VERTEX
float3 copy_hooked(Copy_Moved hook, float3 world, float4 color) { return all(hook.now == 0.0) ? world : mirai_batch_vertex(world, hook.pivot.xyz, color, hook.now); }
float3 copy_hooked_before(Copy_Moved hook, float3 world, float4 color) { return all(hook.before == 0.0) ? world : mirai_batch_vertex(world, hook.pivot.xyz, color, hook.before); }
#endif

// The color of its mesh at a vertex of its level, which the hook sways by: white where the mesh has none.
float4 copy_vertex_color(Copy c, uint vertex) { return c.colors != INVALID ? unpack_rgba8(vertex_words[c.colors + vertex]) : float4(1.0); }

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
