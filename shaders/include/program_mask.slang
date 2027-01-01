// The masked materials their Surface program cuts, by the alpha it evaluates
// (mask_program_slot): what the rasters of the view and of the maps of the
// shadows give it, and whether a fragment is there. Both build the context
// from the same place of the world and the same eye, so a shadow has the
// holes the view shows. It holds the interpolated normal without the normal
// map, and a tangent of no mesh.
#ifndef MIRAI_PROGRAM_MASK_SLANG
#define MIRAI_PROGRAM_MASK_SLANG
#include "visibility.slang"

struct Program_Mask_Vertex {
    float4 position : SV_Position;
    [[vk::location(0)]] nointerpolation uint first : TEXCOORD0;     // as Visibility_Vertex.out_first
    [[vk::location(1)]] nointerpolation uint3 material : TEXCOORD1; // its row, its instance and what that fades out, unorm16
    [[vk::location(2)]] float3 world : TEXCOORD2;
    [[vk::location(3)]] float3 normal : TEXCOORD3;
    [[vk::location(4)]] float4 uv : TEXCOORD4; // uv0, then uv1
    [[vk::location(5)]] float4 color : TEXCOORD5;
#ifdef MIRAI_RASTER_SHADOW
    float clip[4] : SV_ClipDistance0;
#elif defined(MIRAI_CLIP_PLANE)
    float clip : SV_ClipDistance0;
#endif
};

void program_mask_vertex(inout Program_Mask_Vertex v, Visible_Cluster entry, Instance inst, uint local, float3 world, float fade) {
    Mesh mesh = meshes[instance_mesh(inst)];
    Cluster c = cluster_at(entry.cluster);
    uint posed = INVALID, first = 0u;
    if (inst.pose_slot != INVALID) {
        Pose_Slot pose = pose_at(inst.pose_slot);
        posed = pose.posed_word;
        first = pose.first_vertex;
    }
    Mesh_Point p = block_point_at(mesh, c, visible_block(mesh, c, entry), local, posed, first, false);
    v.material = uint3(entry.material, entry.instance, uint(saturate(fade) * 65535.0 + 0.5));
    v.world = world;
    v.normal = transform_normal(inst.world_inv, p.normal);
    v.uv = float4(p.uv, p.uv1);
    v.color = instance_vertex_color(inst, c.vertex_first + local, p.color);
}

#ifdef MATERIAL_RASTER
// The fade aside. lod: the bias of what the program samples.
bool program_mask_covers(Program_Mask_Vertex v, bool front, float lod) {
    Instance inst = scene_instance(v.material.y);
    Material m = material_row(v.material.x, inst.material_values);
#ifndef MIRAI_SHADOW_TESTED
    // The bin draws both faces.
    if (!front && m.two_sided == 0u) return false;
#endif
    float3 normal = normalize(v.normal);
    float3 view = to_eye(v.world);
    if (m.two_sided != 0u && dot(normal, view) < 0.0) normal = -normal;
    else normal = fragment_facing(normal, view);
    Mirai_Surface_Context ctx = material_context_instance(material_context(v.world, normal, v.uv.xy, v.uv.zw, float2(lod), false), inst, v.color);
    ctx.position_dx = ddx(v.world);
    ctx.position_dy = ddy(v.world);
    return material_covers(m, material_alpha(m, ctx, float3(1.0), float3(0.0)));
}
#endif
#endif
