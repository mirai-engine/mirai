// The vertex of a corner of a cluster of an instance as the G-buffer draws
// it: gbuffer.vert for a draw of one instance, raster_vertices.comp for the
// vertices the raster of the visibility target draws, vis_resolve.frag for
// the three corners of the triangle a pixel of it shows. One function, so
// all place it at the same bits. With MIRAI_BATCHES the vertex hook of the
// project (extension_vertex.slang, included before) moves the instances of
// batches: its part of a whole instance is computed once for the cluster,
// its part of a vertex for each corner. In a stage of a Surface program with
// a function vertex (MIRAI_PROGRAM_VERTEX), that function moves each vertex
// of an instance of a batch first (batch_programmed), in the space of its
// mesh, now and, for the motion, in the frame before.
#ifndef MIRAI_GBUFFER_BUILD_SLANG
#define MIRAI_GBUFFER_BUILD_SLANG
#include "gbuffer_vertex.slang"
#include "cut.slang"
#if defined(MIRAI_BATCHES) && defined(MIRAI_PROGRAM_VERTEX)
#define GBUFFER_PROGRAMMED
#endif

// The corner the resolve takes for corner `corner` of a triangle: an instance
// that mirrors its mesh would turn its winding around, so its triangles go
// the other way round and their front faces stay front.
uint gbuffer_corner(bool mirrored, uint corner) {
    uint k = corner % 3u;
    if (!mirrored || k == 0u) return corner;
    return k == 1u ? corner + 1u : corner - 1u;
}

// What a cluster of an instance gives each of its corners alike, built once
// for the three corners of a triangle: its material, whether the color of
// its vertices tints its row, the poses its vertices are read from, how far
// its vertices are on their way to the next level (chain_cut), its flags,
// whether it rests where it rested in the frame before (the vertex hook
// aside) and whether it is where it was then, whether its instance
// mirrors its mesh (instance_mirrored) and, of an instance of a batch, what
// the vertex hook moves it by and what the function vertex of its program
// reads.
struct Gbuffer_Cluster {
    uint material;
    bool tinted;
    bool mirrored;
    uint posed, previous; // INVALID: at rest
    uint first_vertex;
    float along;
    uint flags;
    bool placed; // its instance and its vertices as in the frame before: it rests where it did
    bool still;
#if defined(MIRAI_BATCHES) && defined(MIRAI_HOOK_VERTEX)
    float3 pivot;         // of the instance, in the world
    float4 moved, before; // mirai_batch_instance now and in the frame before; zero: at rest
#endif
#ifdef GBUFFER_PROGRAMMED
    bool programmed; // the function vertex of the program of the stage moves its vertices (batch_programmed), by the parameters it holds (program_parameters_hold)
    float4 custom;   // the four numbers of its instance
#endif
};

#ifdef GBUFFER_PROGRAMMED
// What the function vertex of the program reads of the cluster of an
// instance `index`, whose material k has, its parameters held once for the
// cluster and for the surface of its pixels: a function that reads the time
// moves its vertices since the frame before, wherever its instance stands.
void gbuffer_cluster_program(inout Gbuffer_Cluster k, uint index, Instance inst) {
    k.programmed = batch_programmed(index, k.material);
    k.custom = float4(0.0);
    if (!k.programmed) return;
    k.custom = instance_custom(inst);
    program_parameters_hold(k.material, inst.material_values);
    if ((materials[k.material].volume.flags & MATERIAL_PROGRAM_VERTEX_TIMED) != 0u) k.still = false;
}

// A vertex of a mesh where the function vertex puts it, in the space of the
// mesh, for its instance at `world` at a time.
Mesh_Point gbuffer_programmed(Gbuffer_Cluster k, Mesh mesh, Mesh_Point at, float4 world[3], float time) {
    Mirai_Vertex_Context ctx = vertex_context(mesh, at, world, k.custom, frame.origin.xyz, time, frame.time.y);
    Mirai_Vertex v = mirai_vertex_default(ctx);
    mirai_vertex_program(0u, program_parameters, ctx, v);
    v = vertex_finite(v, ctx);
    at.position = v.position;
    at.normal = v.normal;
    at.tangent = v.tangent;
    return at;
}
#endif

// Of the cluster of an instance of a mesh, with its material row, how far
// its vertices are on their way to the next level and its block: a pose that
// does not hold them leaves them where they rest.
Gbuffer_Cluster gbuffer_cluster_of(uint index, Instance inst, Mesh mesh, uint material, float along, Cluster_Block b) {
    Gbuffer_Cluster k;
    k.material = material;
    // As instance_color: a program reads the color in its context.
    k.tinted = (inst.meta.w & INSTANCE_FLAG_UNIFORM_COLOR) == 0u && materials[k.material].shared.program_id == 0u;
    k.mirrored = instance_mirrored(inst);
    k.posed = INVALID;
    k.previous = INVALID;
    k.first_vertex = 0u;
    if (inst.pose_slot != INVALID && pose_holds(pose_at(inst.pose_slot), b)) {
        Pose_Slot p = pose_at(inst.pose_slot);
        k.posed = p.posed_word;
        k.previous = p.previous_word;
        k.first_vertex = p.first_vertex;
        // The part of a skinned mesh the view does not draw is drawn collapsed.
        if (p.part_word != INVALID && !view_draws_layers(p.part_layers, inst.meta.w)) {
            k.posed = p.part_word;
            k.previous = p.part_word + p.vertices_posed * POSED_WORDS;
        }
    }
    k.along = along;
    float fade = instance_fade(index, inst);
    k.flags = ((inst.meta.w >> INSTANCE_HIGHLIGHT_SHIFT) & RASTER_HIGHLIGHT_MASK)
        | (fade > 0.0 ? RASTER_FLAG_FADING | (uint(saturate(fade) * 65535.0 + 0.5) << RASTER_FADE_SHIFT) : 0u);
    k.placed = k.posed == INVALID && k.previous == INVALID
        && all(inst.world[0] == inst.prev_world[0]) && all(inst.world[1] == inst.prev_world[1]) && all(inst.world[2] == inst.prev_world[2]);
    k.still = k.placed;
#if defined(MIRAI_BATCHES) && defined(MIRAI_HOOK_VERTEX)
    k.pivot = float3(inst.world[0].w, inst.world[1].w, inst.world[2].w);
    k.moved = float4(0.0);
    k.before = float4(0.0);
#endif
#ifdef GBUFFER_PROGRAMMED
    gbuffer_cluster_program(k, index, inst);
#endif
    return k;
}

#if defined(MIRAI_BATCHES) && defined(MIRAI_HOOK_VERTEX)
// What the vertex hook moves an instance by at a time: nothing of one of the scene.
float4 gbuffer_moved(uint index, Instance inst, float time) {
    if (!instance_batched(index)) return float4(0.0);
    return mirai_batch_instance(float3(inst.world[0].w, inst.world[1].w, inst.world[2].w), batch_vertex(batch_row(batch_of(index))), time);
}

void gbuffer_cluster_moved(inout Gbuffer_Cluster k, float4 moved, float4 before) {
    k.moved = moved;
    k.before = before;
    k.still = k.still && all(moved == before);
}
#endif

// cut: the draw takes the cut of the view, whose vertices are on their way
// to the next level; else the level as it is.
Gbuffer_Cluster gbuffer_cluster(uint index, Instance inst, Mesh mesh, Cluster c, Cluster_Block b, bool cut) {
    float along = cut ? cluster_chain_cut(inst, instance_scale(inst), mesh, c).along : 0.0;
    return gbuffer_cluster_of(index, inst, mesh, material_of(inst, cluster_material(mesh, c)), along, b);
}

// Where the vertex hook puts a point of the world of an instance now, or in the frame before.
float3 gbuffer_hooked(Gbuffer_Cluster k, float3 world, float4 color, bool now) {
#if defined(MIRAI_BATCHES) && defined(MIRAI_HOOK_VERTEX)
    float4 moved = now ? k.moved : k.before;
    if (any(moved != 0.0)) return mirai_batch_vertex(world, k.pivot, color, moved);
#endif
    return world;
}

// A corner of a cluster: its vertex in the space of its mesh with the colors
// of the instance (where the function vertex of its program puts it), where
// it is in the world now and where it rests there, before the vertex hook
// moves it, and, for motion, where it was in the space of its mesh in the
// frame before.
struct Gbuffer_Corner {
    Mesh_Point v;
    float3 world, rest, previous;
};

// Whether a corner rests now where it rested in the frame before: a vertex
// program can move it even on an instance that stays in place.
bool gbuffer_keeps_rest(Gbuffer_Cluster k) {
#ifdef GBUFFER_PROGRAMMED
    if (k.programmed) return false;
#endif
    return k.placed;
}

// The same of the vertex `local` of the cluster. b: where the streams of the
// cluster start (cluster_block). tangents: false for a material that reads
// none; motion: where it was in the frame before too, while the vertex and
// the streams of its cluster are in hand.
Gbuffer_Corner gbuffer_local_place(Instance inst, Mesh mesh, Cluster c, Cluster_Block b, Gbuffer_Cluster k, uint local, bool tangents = true, bool motion = false) {
    Gbuffer_Corner p;
#ifdef GBUFFER_PROGRAMMED
    // A vertex program sees the whole frame before the material does.
    tangents = tangents || k.programmed;
#endif
    p.v = block_point_at(mesh, c, b, local, k.posed, k.first_vertex, k.along, tangents);
    p.v.color = instance_vertex_color(inst, block_number(b, local), p.v.color);
#ifdef GBUFFER_PROGRAMMED
    float3 normal = p.v.normal;
    float4 tangent = p.v.tangent;
    if (k.programmed) p.v = gbuffer_programmed(k, mesh, p.v, inst.world, frame.time.x);
#endif
    p.rest = transform_point(inst.world, p.v.position);
    p.world = gbuffer_hooked(k, p.rest, p.v.color, true);
    p.previous = float3(0.0);
    if (motion && !k.still && !gbuffer_keeps_rest(k)) {
        float3 at = block_position_previous(mesh, c, b, local, k.previous, k.first_vertex, k.along);
#ifdef GBUFFER_PROGRAMMED
        if (k.programmed) {
            Mesh_Point then = p.v;
            then.position = at;
            then.normal = normal;
            then.tangent = tangent;
            at = gbuffer_programmed(k, mesh, then, inst.prev_world, frame.time.y).position;
        }
#endif
        p.previous = at;
    }
    return p;
}
Gbuffer_Corner gbuffer_corner_place(Instance inst, Mesh mesh, Cluster c, Cluster_Block b, Gbuffer_Cluster k, uint corner, bool tangents = true, bool motion = false) {
    return gbuffer_local_place(inst, mesh, c, b, k, block_corner(b, gbuffer_corner(k.mirrored, corner)), tangents, motion);
}

// Where the vertex hook puts a corner of an instance in the frame before, in
// the world: motion vectors see what the hook moves since then. The corner
// was placed with motion.
float3 gbuffer_corner_world_previous(Instance inst, Gbuffer_Cluster k, Gbuffer_Corner p) {
    if (k.still) return p.world;
    float3 place = gbuffer_keeps_rest(k) ? p.rest : transform_point(inst.prev_world, p.previous);
    return gbuffer_hooked(k, place, p.v.color, false);
}

Gbuffer_Vertex gbuffer_local_build(uint index, Instance inst, Mesh mesh, Cluster c, Cluster_Block b, Gbuffer_Cluster k, uint local) {
    Gbuffer_Vertex output = (Gbuffer_Vertex)0;
#ifdef MIRAI_RASTER_STILL
    const bool motion = false;
#else
    const bool motion = true;
#endif
    Gbuffer_Corner p = gbuffer_local_place(inst, mesh, c, b, k, local, true, motion);
    Mesh_Point v = p.v;
    output.out_normal = transform_normal(inst.world_inv, v.normal);
    output.out_tangent = instance_tangent(inst, k.mirrored, v.tangent);
    output.out_material = k.material;
    output.out_color = (k.tinted ? v.color.rgb : float3(1.0)) * instance_tint(index, inst);
    output.out_vertex_color = v.color;
    // A far mesh: its emission joins that of the instance, and its roughness
    // and metallic replace those of its material.
    output.out_emission = instance_emission(inst) + ((v.surface.x & MESH_SURFACE_SET) != 0u ? surface_emission(v.surface.y) : float3(0.0));
    output.out_surface = v.surface.x;
    output.out_flags = k.flags;
    output.out_instance = index;
    output.out_uv = v.uv;
    output.out_uv1 = v.uv1;
#ifdef MIRAI_RASTER_STILL
    gbuffer_vertex_place_now(output, p.world);
#else
    gbuffer_vertex_place(output, p.world, gbuffer_corner_world_previous(inst, k, p));
#endif
    return output;
}

// The vertex `local` of a cluster of an instance, as a draw of the instance takes it.
Gbuffer_Vertex gbuffer_vertex_build(uint index, Instance inst, Mesh mesh, Cluster c, uint local, bool cut) {
    Cluster_Block b = cluster_block(mesh, c);
    return gbuffer_local_build(index, inst, mesh, c, b, gbuffer_cluster(index, inst, mesh, c, b, cut), local);
}
#endif
