#include "native.slang"
// The vertices of the raster of the visibility target (vis_raster.frag): a
// draw of a raster bin is indexed by the triangles listed of its clusters
// (raster_lists.slang), and a vertex is one raster_vertices.comp placed, read
// where it wrote it. tested: of the clusters whose pixels the mask map of
// their material or a fade decides, with the uv that map reads; clip: of a
// view with a clip plane, which nothing is drawn behind. The instance of a
// draw is its first triangle among those listed.
// shadow: of a round of the maps of the shadows (shadow_map.frag), into the
// square of the atlas of the map of its cluster, kept to it by the clip
// distances; shadow_tested: of those of masked
// materials, with the uv of their mask map and their row. programmed: as
// tested, of the bin of a Surface program that cuts its masked materials
// itself, with what it reads there (program_mask.slang).
//! variant clip MIRAI_CLIP_PLANE=1
//! variant tested MIRAI_VISIBILITY_TESTED=1
//! variant tested_clip MIRAI_CLIP_PLANE=1 MIRAI_VISIBILITY_TESTED=1
//! variant shadow MIRAI_RASTER_SHADOW=1
//! variant shadow_tested MIRAI_RASTER_SHADOW=1 MIRAI_SHADOW_TESTED=1
//! variant programmed MIRAI_PROGRAM_MASK=1
//! variant programmed_clip MIRAI_CLIP_PLANE=1 MIRAI_PROGRAM_MASK=1
//! variant shadow_programmed MIRAI_RASTER_SHADOW=1 MIRAI_PROGRAM_MASK=1
#define MIRAI_BATCHES
#ifndef MIRAI_RASTER_SHADOW
#define MIRAI_VISIBILITY
#endif
#include "visibility.slang"
#include "raster_lists.slang"
// The visible clusters of both phases, by raster bin (cull_bins.comp); of the
// maps, the clusters of each map (shadow_clusters.comp).
[[vk::binding(SLOT_PASS0, 0)]] StructuredBuffer<Visible_Cluster> visible : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] StructuredBuffer<Raster_Vertex> raster_vertices : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
#ifdef MIRAI_RASTER_SHADOW
#include "shadow_maps.slang"
#include "shadow_cull.slang"
#endif

#ifdef MIRAI_PROGRAM_MASK
#include "program_mask.slang"
typedef Program_Mask_Vertex Stage_Vertex;
#elif defined(MIRAI_RASTER_SHADOW)
struct Stage_Vertex {
    float4 position : SV_Position;
    float clip[4] : SV_ClipDistance0;
#ifdef MIRAI_SHADOW_TESTED
    // What the mask map of a masked material reads where it is: the uv of
    // its set, and its row and the values of the instance (shadow_map.frag).
    [[vk::location(0)]] float2 uv : UV0;
    [[vk::location(1)]] nointerpolation uint3 material : MATERIAL;
#endif
};
#elif defined(MIRAI_VISIBILITY_TESTED)
typedef Coverage_Vertex Stage_Vertex;
#else
typedef Visibility_Vertex Stage_Vertex;
#endif

[shader("vertex")]
Stage_Vertex main(uint vertex_id : SV_VulkanVertexID, uint instance_id : SV_VulkanInstanceID) {
    Stage_Vertex output = (Stage_Vertex)0;
    Raster_Vertex vertex = raster_vertices[vertex_id];
#ifdef MIRAI_PROGRAM_MASK
    float3 world = vertex.position;
    float fade;
    Visible_Cluster entry = visible[raster_source_entry(vertex.source)];
    Instance inst = scene_instance(entry.instance);
#ifdef MIRAI_RASTER_SHADOW
    Shadow_Map map = sun_level(shadow_level(entry.program));
    float4 inside;
    output.position = shadow_atlas_clip(map, float4(vertex.position, 1.0), inside);
    for (uint i = 0u; i < 4u; i++) output.clip[i] = inside[i];
    world = shadow_map_world(map, vertex.position);
    fade = max(material_values_fade(inst.material_values), float(shadow_fade(entry.program)) / 65535.0);
#else
    output.position = view_clip(world);
#ifdef MIRAI_CLIP_PLANE
    output.clip = dot(frame.clip_plane.xyz, world) + frame.clip_plane.w;
#endif
    fade = instance_fade(entry.instance, inst);
#endif
    output.first = instance_id;
    program_mask_vertex(output, entry, inst, raster_source_local(vertex.source), world, fade);
    return output;
#elif defined(MIRAI_RASTER_SHADOW)
#ifdef MIRAI_SHADOW_TESTED
    Visible_Cluster entry = visible[raster_source_entry(vertex.source)];
    uint level = shadow_level(entry.program);
#else
    uint level = vertex.source;
#endif
    float4 inside;
    output.position = shadow_atlas_clip(sun_level(level), float4(vertex.position, 1.0), inside);
    for (uint i = 0u; i < 4u; i++) output.clip[i] = inside[i];
#ifdef MIRAI_SHADOW_TESTED
    Instance inst = scene_instance(entry.instance);
    Mesh mesh = meshes[instance_mesh(inst)];
    Cluster c = cluster_at(entry.cluster);
    output.material = uint3(entry.material, inst.material_values, shadow_fade(entry.program));
    output.uv = block_uv_at(mesh, c, visible_block(mesh, c, entry), raster_source_local(vertex.source), mask_uv_set(entry.material));
#endif
    return output;
#else
#ifdef MIRAI_VISIBILITY_TESTED
    Visible_Cluster entry = visible[raster_source_entry(vertex.source)];
    Instance inst = scene_instance(entry.instance);
    Mesh mesh = meshes[instance_mesh(inst)];
    Cluster c = cluster_at(entry.cluster);
    output.out_material = uint2(entry.material, inst.material_values);
    output.out_fade = uint(saturate(instance_fade(entry.instance, inst)) * 65535.0 + 0.5);
    output.out_uv = block_uv_at(mesh, c, visible_block(mesh, c, entry), raster_source_local(vertex.source), mask_uv_set(entry.material));
#endif
    output.position = view_clip(vertex.position);
#ifdef MIRAI_CLIP_PLANE
    output.clip = dot(frame.clip_plane.xyz, vertex.position) + frame.clip_plane.w;
#endif
    output.out_first = instance_id;
    return output;
#endif
}
