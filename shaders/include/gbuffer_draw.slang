// A draw of the clusters of an instance of the scene that a pass lists for
// itself (render/cluster_draws.odin: cluster_draw.vert for glass, overlays,
// highlights and forward blends, decal.vert): of the
// cluster of each run of CLUSTER_DRAW_VERTICES vertices, the corners of its
// triangles in order, then nothing past them. The instance of the draw is
// that of the scene. The list holds only the clusters the draw takes, of the
// materials of one Surface program (cluster_draws.comp).
#ifndef MIRAI_GBUFFER_DRAW_SLANG
#define MIRAI_GBUFFER_DRAW_SLANG
#include "gbuffer_vertex.slang"
#include "gbuffer_build.slang"
// The clusters the draws take, among those of the mesh of their instance.
[[vk::binding(SLOT_DRAW_CLUSTERS, 0)]] StructuredBuffer<uint> draw_clusters : register(MIRAI_REGISTER(t, SLOT_DRAW_CLUSTERS), space0);

// The cluster of a vertex of a draw, and the vertex of it: false past the
// triangles of the cluster.
bool draw_cluster_vertex(Mesh mesh, uint vertex_id, out Cluster c, out uint local) {
    c = mesh_cluster(mesh, draw_clusters[vertex_id / CLUSTER_DRAW_VERTICES]);
    uint corner = vertex_id % CLUSTER_DRAW_VERTICES;
    local = 0u;
    if (corner / 3u >= cluster_triangle_count(c)) return false;
    local = cluster_corner(mesh, c, corner);
    return true;
}

// Outside the volume of the view: the triangle has no area to raster.
Gbuffer_Vertex draw_vertex_none() {
    Gbuffer_Vertex output = (Gbuffer_Vertex)0;
    output.position = float4(2.0, 2.0, 2.0, 1.0);
    return output;
}

// highlight: the mask of the editor's highlight, which draws level 0 as it
// is, out of any cut.
Gbuffer_Vertex gbuffer_draw_vertex(uint vertex_id, uint index, bool highlight) {
    Instance inst = scene_instance<true>(index);
    Mesh mesh = meshes[instance_mesh(inst)];
    Cluster c;
    uint local;
    if (!draw_cluster_vertex(mesh, vertex_id, c, local)) return draw_vertex_none();
    Gbuffer_Vertex output = gbuffer_vertex_build(index, inst, mesh, c, local, !highlight);
    // The clusters have their triangles in the order of the mesh, which an instance that mirrors it turns.
    if (highlight) output.position = view_clip_unjittered(output.out_world);
    if (instance_mirrored(inst)) output.out_flags |= RASTER_FLAG_TURNED;
    return output;
}
#endif
