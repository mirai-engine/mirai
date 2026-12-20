#include "native.slang"
//! per vertex program only
// Moves the vertices of the pose of one instance by the function vertex of
// one Surface program (`//! vertex`, render/displace.odin): a group a cluster
// of those it poses, a thread a vertex of it. Only the clusters whose
// material in the instance has this program move; the others keep what they
// have. A vertex comes from its rest (input INVALID) or from where its skin
// posed it, and goes to output; before says what it writes at output_before:
// nothing (0), the same (1, a pose written for the first time), or the
// vertex of input_before at the time and place of the frame before (2, the
// previous vertices its skin wrote).
#define VERTICES_WRITABLE
#define MIRAI_POSED_STORE
#include "scene.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

struct Params_Block {
    uint mesh; uint clusters; uint instance; uint program;
    uint input; uint output; uint input_before; uint output_before;
    uint before; float time; float previous_time; uint first_cluster;
    int4 origin;
    uint first_vertex; uint pad0; uint pad1; uint pad2;
};
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);

Mirai_Vertex vertex_moved(Mesh mesh, Instance inst, Mesh_Point rest, Posed_Vertex at, bool posed, float4 world[3], float time, float4 parameters[16]) {
    Mesh_Point from = rest;
    if (posed) {
        from.position = at.position;
        from.normal = unpack_normal(at.normal);
        from.tangent = unpack_tangent(at.tangent);
    }
    Mirai_Vertex_Context ctx = vertex_context(mesh, from, world, instance_custom(inst), params.origin.xyz, time, params.previous_time);
    Mirai_Vertex moved = mirai_vertex_default(ctx);
    mirai_vertex_program(params.program, parameters, ctx, moved);
    return vertex_finite(moved, ctx);
}

Posed_Vertex vertex_packed(Mirai_Vertex v) {
    Posed_Vertex p;
    p.position = v.position;
    p.normal = packSnorm2x16(oct_encode(v.normal));
    p.tangent = pack_tangent(v.tangent.xyz, v.tangent.w);
    return p;
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 lane : SV_GroupThreadID) {
    if (group.x >= params.clusters) return;
    Mesh mesh = meshes[params.mesh];
    Cluster c = mesh_cluster(mesh, params.first_cluster + group.x);
    if (!cluster_resident(mesh, c)) return;
    Instance inst = instances[params.instance];
    uint row = material_of(inst, cluster_material(mesh, c));
    if (materials[row].shared.program_id != params.program) return;
    bool posed = params.input != INVALID;
    float4 parameters[16];
    material_parameters(row, inst.material_values, parameters);
    Cluster_Block block = cluster_block(mesh, c);
    for (uint local = lane.x; local < cluster_vertex_count(c); local += MIRAI_GROUP_X) {
        uint index = block_number(block, local);
        uint out_index = index - params.first_vertex;
        Mesh_Point rest = block_point_at(mesh, c, block, local, INVALID, 0u);
        rest.color = instance_vertex_color(inst, index, rest.color);
        Posed_Vertex at = posed ? posed_load(params.input, out_index) : (Posed_Vertex)0;
        Posed_Vertex now = vertex_packed(vertex_moved(mesh, inst, rest, at, posed, inst.world, params.time, parameters));
        if (params.before == 2u) {
            Posed_Vertex then = posed_load(params.input_before, out_index);
            posed_store(params.output_before, out_index, vertex_packed(vertex_moved(mesh, inst, rest, then, true, inst.prev_world, params.previous_time, parameters)));
        }
        posed_store(params.output, out_index, now);
        if (params.before == 1u) posed_store(params.output_before, out_index, now);
    }
}
