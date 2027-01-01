#include "visibility.slang"
#include "decal_buffer.slang"
#ifdef VIS_BIN_SLOT
#include "projected_decals.slang"
#endif

// The visible clusters (cull_bins.comp).
[[vk::binding(SLOT_PASS0, 0)]] StructuredBuffer<Visible_Cluster> visible : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<uint> visibility : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
#include <extension_vertex.slang>
#ifdef MIRAI_HOOK_VERTEX
#define MIRAI_READ_MOVED
[[vk::binding(SLOT_PASS4, 0)]] StructuredBuffer<uint> visible_moved : register(MIRAI_REGISTER(t, SLOT_PASS4), space0);
#endif
#include "gbuffer_build.slang"

// Interpolate each corner once for the pixel and its two footprint axes.
// All three positions use this triangle, including at seams and silhouettes.
// plane: the unit normal of the triangle, of either side.
// The stage widens its roughness (fragment_widen).
Fragment visibility_surface(uint id, float2 pixel, out Raster_Input input, out float3 plane) {
    uint e = visibility_entry(id);
    Visible_Cluster entry = visible[e];
    Instance inst = scene_instance<true>(entry.instance);
    if (MIRAI_SIMPLE_INPUTS) inst.pose_slot = INVALID;
    Mesh mesh = meshes[instance_mesh(inst)];
    Cluster cluster = cluster_at(entry.cluster);
    Cluster_Block block = visible_block(mesh, cluster, entry);
    Gbuffer_Cluster k = gbuffer_cluster_of(entry.instance, inst, mesh, entry.material, entry.along);
#ifdef MIRAI_HOOK_VERTEX
    if (instance_batched(entry.instance)) gbuffer_visible_moved(k, e);
#endif
    uint3 local = block_triangle(block, visibility_triangle(id));
    if (k.mirrored) local = local.xzy;
    bool mapped = !MIRAI_SIMPLE_INPUTS && (entry.program & VISIBLE_TANGENTS) != 0u;
    bool tangents = mapped;
#ifdef MIRAI_HAS_SURFACE_PROGRAM
    tangents = tangents || mirai_program_tangent;
#endif
#ifdef MIRAI_VIS_SHADE
    bool motion = (frame.flags & FRAME_FLAG_MOTION) != 0u && params.output < 2u;
#else
    const bool motion = false;
#endif
    bool two_sided = (entry.program & VISIBLE_TWO_SIDED) != 0u;
    float3 world[3], rest[3], previous[3];
#ifdef GBUFFER_PROGRAMMED
    // A vertex program can change its frame. Keep those outputs without running it twice.
    float3 vertex_normal[3];
    float4 vertex_tangent[3];
#endif
    [ForceUnroll] for (uint c = 0u; c < 3u; c++) {
        Gbuffer_Corner p = gbuffer_local_place(inst, mesh, cluster, block, k, local[c],
                                               tangents, motion);
        world[c] = p.world;
        rest[c] = p.rest;
        if (motion && !k.still) previous[c] = gbuffer_corner_world_previous(inst, k, p);
#ifdef GBUFFER_PROGRAMMED
        vertex_normal[c] = p.v.normal;
        vertex_tangent[c] = p.v.tangent;
#endif
    }
    // Two-sided cards use their plane before sway.
    float3 face = two_sided ? cross(rest[1] - rest[0], rest[2] - rest[0]) : float3(0.0);
    plane = cross(world[1] - world[0], world[2] - world[0]);
    plane *= rsqrt(max(dot(plane, plane), 1e-30));
    float4 clip[3];
    [ForceUnroll] for (uint c = 0u; c < 3u; c++) clip[c] = view_clip(world[c]);
    Visibility_Edges edges = visibility_edges(clip[0], clip[1], clip[2]);
    // Counter-clockwise on the screen is the front, as the raster takes it.
    bool front = visibility_counterclockwise(edges, clip[0]);
    // Edge functions are linear before the perspective divide.
    float3 at = visibility_weights(edges, pixel);
    float3 w = visibility_barycentrics(at);
    float3 position = world[0] * w.x + world[1] * w.y + world[2] * w.z;
    input.in_world = position;
    float3 wx = visibility_barycentrics(at + float3(edges.a.x, edges.b.x, edges.c.x) * (2.0 * frame.inv_resolution.x));
    float3 wy = visibility_barycentrics(at - float3(edges.a.y, edges.b.y, edges.c.y) * (2.0 * frame.inv_resolution.y));
    if (mirai_program_position_gradients || MIRAI_DECALS) {
        material_world_gradients[0] =
            world[0] * wx.x + world[1] * wx.y + world[2] * wx.z - position;
        material_world_gradients[1] =
            world[0] * wy.x + world[1] * wy.y + world[2] * wy.z - position;
    } else {
        material_world_gradients[0] = material_world_gradients[1] = float3(0.0);
    }

    input.in_clip = input.in_prev_clip = float4(0.0);
#ifdef MIRAI_VIS_SHADE
    if (motion) {
        float3 before = position;
        if (!k.still) before = previous[0] * w.x + previous[1] * w.y + previous[2] * w.z;
        input.in_clip = view_clip_unjittered(position);
        input.in_prev_clip = view_clip_previous(before);
        motion_out[int2(pixel)] = visibility_motion(input.in_clip, input.in_prev_clip);
    }
#endif

    // Decode attributes only after projection and consume one corner at a time.
    uint2 surface = uint2(0u);
    float3 normal = float3(0.0), normal_x = float3(0.0), normal_y = float3(0.0);
    float4 color = float4(0.0), tangent = float4(0.0);
    float2 uv = float2(0.0), uv_x = float2(0.0), uv_y = float2(0.0);
    float2 uv1 = float2(0.0), uv1_x = float2(0.0), uv1_y = float2(0.0);
    [ForceUnroll] for (uint c = 0u; c < 3u; c++) {
        Mesh_Point v = block_point_at(mesh, cluster, block, local[c], k.posed,
                                      k.first_vertex, tangents);
        v.color = instance_vertex_color(inst, cluster.vertex_first + local[c], v.color);
#ifdef GBUFFER_PROGRAMMED
        v.normal = vertex_normal[c];
        v.tangent = vertex_tangent[c];
#endif
        if (c == 0u && !MIRAI_SIMPLE_INPUTS) surface = v.surface;
        float3 n = transform_normal(inst.world_inv, v.normal);
        normal += n * w[c];
        normal_x += n * wx[c];
        normal_y += n * wy[c];
        color += v.color * w[c];
        if (tangents) tangent += instance_tangent(inst, k.mirrored, v.tangent) * w[c];
        if (mirai_program_uv0 || mapped) {
            uv += v.uv * w[c];
            uv_x += v.uv * wx[c];
            uv_y += v.uv * wy[c];
        }
        if (mirai_program_uv1 || mapped) {
            uv1 += v.uv1 * w[c];
            uv1_x += v.uv1 * wx[c];
            uv1_y += v.uv1 * wy[c];
        }
    }
    input.in_normal = normal;
    input.in_vertex_color = color;
    input.in_color = (k.tinted ? color.rgb : float3(1.0)) * instance_tint(entry.instance, inst);
    // A far mesh: its emission joins that of the instance, and its roughness
    // and metallic replace those of its material.
    input.in_emission = instance_emission(inst) + ((surface.x & MESH_SURFACE_SET) != 0u ? surface_emission(surface.y) : float3(0.0));
    input.in_surface = surface.x;
    input.in_flags = k.flags;
    // A two-sided card may carry the normal of the plant it represents.
    // When it points more along the card than out of it, crossing its horizon
    // must not turn the whole plant upside down. Use the plane before sway.
    if (two_sided) {
        float along = dot(normal, face);
        if (2.0 * along * along < dot(face, face) * dot(normal, normal)) input.in_flags |= RASTER_FLAG_TANGENTIAL;
    }
    input.in_uv = uv;
    input.in_material = k.material;
    input.in_instance = entry.instance;
    input.in_uv1 = uv1;
    input.in_tangent = tangent;
    input = raster_facing(input, front);
    material_uv_gradients[0] = float4(uv_x - uv, uv_y - uv);
    material_uv_gradients[1] = float4(uv1_x - uv1, uv1_y - uv1);
    float3 interpolated = normalize(input.in_normal);
    material_normal_gradients[0] = normalize(normal_x) - interpolated;
    material_normal_gradients[1] = normalize(normal_y) - interpolated;

    uint offset = entry.program >> VISIBLE_OVERRIDE_SHIFT;
    uint given = MIRAI_SIMPLE_INPUTS || offset == 0u ? 0u : inst.material_values + offset;
    Material m = material_row_at(input.in_material, inst.material_values, given);
    if (MIRAI_SIMPLE_INPUTS) m.textures[MATERIAL_MAP_NORMAL] = INVALID;
    if (MIRAI_VIS_SIMPLE_LAYERS) m.layers &= MATERIAL_LAYER_COAT | MATERIAL_LAYER_UNLIT | MATERIAL_LAYER_STYLIZED;
    texture_feedback_quiet = params.quiet != 0u;
    float3 to_camera = to_eye(input.in_world);
    float3 n;
    Mirai_Surface_Context ctx = fragment_context(input, inst, m, to_camera, n);
    Fragment f = fragment_evaluate(input, m, to_camera, ctx, n, given);
    if (MIRAI_DECALS) {
        float3 smooth = fragment_turned(input, m, to_camera) ? -interpolated : interpolated;
        Decal_Layers layers = decal_layers(int2(pixel));
#ifdef VIS_BIN_SLOT
        projected_decals_blend(layers, uint2(pixel), input.in_world, smooth, to_camera);
#endif
        decal_apply(f, layers, smooth);
    }
    return f;
}
