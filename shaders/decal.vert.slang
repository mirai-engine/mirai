#include "native.slang"
// The vertices of the decals (decal.frag): of a draw of an entry of the
// decals of the scene, the clusters of its slot the cut of the view takes
// that show (cluster_draws.comp, CLUSTER_PICK_DECAL). The surfaces under a
// decal were drawn at their own detail and their own triangles: its clip
// depth comes nearer the eye by DECAL_SLACK pixels of footprint, more as it
// turns away from the eye, and the place its fragment evaluates stays where
// it is.
#define MIRAI_RASTER_STILL
#include "gbuffer_draw.slang"

#define DECAL_SLACK 2.0
// The facing below which the slack grows no more.
#define DECAL_GRAZING 0.125

[shader("vertex")]
Gbuffer_Vertex main(uint vertex_id : SV_VulkanVertexID, uint instance_id : SV_VulkanInstanceID) {
    Instance inst = scene_instance(instance_id);
    Mesh mesh = meshes[instance_mesh(inst)];
    Cluster c;
    uint local;
    if (!draw_cluster_vertex(mesh, vertex_id, c, local)) return draw_vertex_none();
    Gbuffer_Vertex output = gbuffer_vertex_build(instance_id, inst, mesh, c, local, true);
    if (instance_mirrored(inst)) output.out_flags |= RASTER_FLAG_TURNED;
    float3 eye = frame.camera_position.xyz;
    float3 offset = output.out_world - eye;
    float distance = length(offset);
    float depth = dot(offset, frame.camera_forward.xyz);
    float facing = abs(dot(normalize(output.out_normal), offset / max(distance, 1e-20)));
    float slack = DECAL_SLACK * (frame.footprint.x + frame.footprint.y * max(depth, 0.0)) / max(facing, DECAL_GRAZING);
    output.position = view_clip(eye + offset * max(1.0 - slack / max(distance, 1e-20), 0.5));
    return output;
}
