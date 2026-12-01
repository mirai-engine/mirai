// What a view draws in an order of its own (render/entries.odin): an entry is
// the triangles of one slot of one chain of an instance, drawn with a material.
// entry_draws.comp gives each entry its level and its draw, whose first
// instance is the entry; entry_vertex places its vertices.
#ifndef MIRAI_ENTRY_SLANG
#define MIRAI_ENTRY_SLANG
#include "copy.slang"

// render.Gpu_Entry.
struct Entry {
    uint instance;  // an instance index (scene_instance)
    uint chain;
    uint draw;      // of its finest level
    uint material;  // the row it is drawn with
    uint base;      // the row its instance shows there
    uint flags;     // ENTRY_*
    uint pad0;
    uint pad1;
};
[[vk::binding(SLOT_PASS0, 0)]] StructuredBuffer<Entry> entries : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);

#ifdef MIRAI_ENTRY_VERTEX
#include "gbuffer_vertex.slang"
// Of each entry, its level and its way to the next (copy.slang).
[[vk::binding(SLOT_PASS1, 0)]] StructuredBuffer<uint> entry_shapes : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);

// The vertex of an entry where it is now; the base of its instance is in out_first.
Gbuffer_Vertex entry_vertex(uint vertex_id, uint index, out Entry e) {
    Gbuffer_Vertex output = (Gbuffer_Vertex)0;
    e = entries[index];
    uint shape = entry_shapes[index];
    Instance inst = scene_instance(e.instance);
    Mesh mesh = meshes[instance_mesh(inst)];
    Chain c = chains[e.chain];
    Level l = levels[c.first_level + shape_level(shape)];
    uint posed = copy_posed(shape) ? chain_posed(mesh, c) : INVALID;
    if (posed != INVALID && mesh.part_word != INVALID && !view_draws_layers(mesh.part_layers, inst.meta.w)) posed = mesh.part_word + c.first_number * POSED_WORDS;
    Mesh_Point p = level_point(c, l, vertex_id, shape_morph(shape), posed);
    float4 color = instance_vertex_color(inst, l.first_number + vertex_id, p.color);
    float3 world = transform_point(inst.world, p.position);
#ifdef MIRAI_HOOK_VERTEX
    if (instance_batched(e.instance)) {
        float3 pivot = float3(inst.world[0].w, inst.world[1].w, inst.world[2].w);
        float4 moved = mirai_batch_instance(pivot, batch_vertex(batch_row(batch_of(e.instance))), frame.time.x);
        if (any(moved != 0.0)) world = mirai_batch_vertex(world, pivot, color, moved);
    }
#endif
    bool mirrored = instance_mirrored(inst);
    output.out_normal = transform_normal(inst.world_inv, p.normal);
    output.out_tangent = instance_tangent(inst, mirrored, p.tangent);
    output.out_material = e.material;
    bool tinted = (inst.meta.w & INSTANCE_FLAG_UNIFORM_COLOR) == 0u && materials[e.material].shared.program_id == 0u;
    output.out_color = (tinted ? color.rgb : float3(1.0)) * instance_tint(e.instance, inst);
    output.out_vertex_color = color;
    output.out_emission = instance_emission(inst) + ((p.surface.x & MESH_SURFACE_SET) != 0u ? surface_emission(p.surface.y) : float3(0.0));
    output.out_surface = p.surface.x;
    output.out_flags = ((inst.meta.w >> INSTANCE_HIGHLIGHT_SHIFT) & RASTER_HIGHLIGHT_MASK) | (mirrored ? RASTER_FLAG_TURNED : 0u);
    output.out_instance = e.instance;
    output.out_uv = p.uv;
    output.out_uv1 = p.uv1;
    gbuffer_vertex_place_now(output, world);
    return output;
}
#endif
#endif
