#include "native.slang"
//! per surface program =opaque plain=opaque layers=opaque
// The material of each pixel of the visibility target (visibility.slang),
// once: a draw of each Surface program covers the view at the depth its
// pixels were classified at (vis_resolve.vert, vis_classify.frag), so only
// they run it. The triangle a pixel shows is built again with the function of
// the raster (gbuffer_build.slang), its barycentrics at the pixel and at the
// next pixels along x and y give the inputs and their exact screen gradients,
// and the targets are those gbuffer_output.slang writes. The stage of a
// program with a function vertex builds the corners of an instance of a batch
// where that function puts them, now and in the frame before (batch_programmed).
//
// A pixel of the quad that is not of this program (a helper) is given the
// triangle of a neighbor, at its own place, for the derivatives of the
// shading normal (specular antialiasing). A program that takes derivatives
// across the quad itself (mirai_program_derivatives: of its own uv, sampled
// by a plain uv, or ddx) gets them as the raster would: where the triangles
// of a quad do not continue one another (a silhouette, a seam of the uv) the
// quad evaluates again with the triangle of each of its pixels in all four.
// One that carries its derivatives (mirai_dual.slang), and the rows, which
// take the exact gradients of their uv, evaluate once.
//
// plain: without the reflectance target; layers: with the reflectance and the
// layers targets (as gbuffer.frag). sparse: only the draw of rows without a
// program writes layers, through a storage image. nested: a nested view.
// quiet: in a frame off the feedback turn of the program, nothing it samples
// is recorded (textures_feedback_turn). decals: the view drew decals, which
// change the surface before it is packed (decal_buffer.slang). lean: of the
// rows whose materials hold no layer but unlit (vis_classify.frag), which it
// evaluates without the code of the others: the same values.
//! variant plain MIRAI_GBUFFER_PLAIN=1
//! variant layers MIRAI_GBUFFER_LAYERS=1
//! variant sparse MIRAI_GBUFFER_LAYERS=1 MIRAI_SPARSE_LAYERS=1
//! constant nested MIRAI_NESTED_PIXELS
//! constant quiet MIRAI_TEXTURE_FEEDBACK_QUIET
//! constant decals MIRAI_DECALS
//! constant lean MIRAI_RESOLVE_LEAN
#if defined(MIRAI_GBUFFER_PLAIN)
// Without the reflectance target no instance with layers is in sight.
#define MIRAI_MATERIAL_NO_LAYERS true
#else
#define MIRAI_MATERIAL_NO_LAYERS MIRAI_RESOLVE_LEAN
#if !defined(MIRAI_GBUFFER_LAYERS)
// Without the layers target a thin diffuse transmission is the one layer in
// sight, which the reflectance target holds (gbuffer_output.slang).
#define MIRAI_MATERIAL_THIN_LAYERS
#endif
#endif
#define MIRAI_TEXTURE_FEEDBACK
#define MATERIAL_GRADIENTS
#define MIRAI_BATCHES
#include "gbuffer_output.slang"
#include "visibility.slang"
#include "decal_buffer.slang"

#ifdef MIRAI_SPARSE_LAYERS
[[vk::binding(SLOT_PASS9, 0)]] [[vk::image_format("rgba32ui")]]
RWTexture2D<uint4> resolve_layers : register(MIRAI_REGISTER(u, SLOT_PASS9), space0);
#endif

// feedback_tile: which pixels record what they sample on the feedback turn
// of the program (render.textures_feedback_tile): 0 all; else 1 + the tile
// of each 2x2 group of tiles of TEXTURE_FEEDBACK_TILE pixels that records.
struct Params_Block { uint feedback_tile; uint pad0; uint pad1; uint pad2; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);

// The visible clusters (cull_bins.comp).
[[vk::binding(SLOT_PASS0, 0)]] StructuredBuffer<Visible_Cluster> visible : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<uint> visibility : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
#include "cull_stats.slang"
[[vk::binding(SLOT_PASS2, 0)]] RWStructuredBuffer<Stats_Block> resolve_stats : register(MIRAI_REGISTER(u, SLOT_PASS2), space0);
#include <extension_vertex.slang>
#ifdef MIRAI_HOOK_VERTEX
// What the vertex hook moves the instance of each visible cluster by (cull_bins.comp).
[[vk::binding(SLOT_PASS4, 0)]] StructuredBuffer<float4> visible_moved : register(MIRAI_REGISTER(t, SLOT_PASS4), space0);
#endif
#include "gbuffer_build.slang"

// A point of the triangle a pixel shows, at the pixel, with the screen
// gradients of its inputs.
struct Resolve_Point {
    Raster_Input input;
    float4 uv_gradients;  // of uv0: xy along x, zw along y
    float4 uv1_gradients;
    float3 world_dx, world_dy;
    float3 normal_x, normal_y; // the interpolated normal at the next pixels along x and y
};

// The point of the triangle `id` names at a pixel, with its instance, decoded
// once (scene_instance), and its row as the instance shows it. The places of
// the corners come first and give the weights of the point and of the next
// pixels along x and y; then each corner adds what it has by those weights,
// so what is held at once is a point and not three corners.
Resolve_Point resolve_point(uint id, float2 pixel, out Instance inst, out Material m) {
    uint e = visibility_entry(id);
    Visible_Cluster entry = visible[e];
    inst = scene_instance(entry.instance);
    m = material_row(entry.material, inst.material_values);
    Mesh mesh = meshes[instance_mesh(inst)];
    Cluster cluster = cluster_at(entry.cluster);
    Cluster_Block block = visible_block(mesh, cluster, entry);
    Gbuffer_Cluster k = gbuffer_cluster_of(entry.instance, inst, mesh, entry.material, entry.along);
#ifdef MIRAI_HOOK_VERTEX
    if (instance_batched(entry.instance)) gbuffer_cluster_moved(k, visible_moved[e * 2u], visible_moved[e * 2u + 1u]);
#endif
    uint first = visibility_triangle(id) * 3u;
    bool tangents = material_tangents(m);
    Gbuffer_Corner corners[3];
    float4 clip[3];
    [unroll] for (uint c = 0u; c < 3u; c++) {
        corners[c] = gbuffer_corner_place(inst, mesh, cluster, block, k, first + c);
        clip[c] = view_clip(corners[c].world);
    }
    Visibility_Edges edges = visibility_edges(clip[0], clip[1], clip[2]);
    // Counter-clockwise on the screen is the front, as the raster takes it.
    bool front = visibility_counterclockwise(edges, clip[0]);
    float3 w = visibility_barycentrics(edges, pixel);
    float3 wx = visibility_barycentrics(edges, pixel + float2(1.0, 0.0));
    float3 wy = visibility_barycentrics(edges, pixel + float2(0.0, 1.0));
    Resolve_Point s;
    s.input.in_world = corners[0].world * w.x + corners[1].world * w.y + corners[2].world * w.z;
    s.world_dx = corners[0].world * wx.x + corners[1].world * wx.y + corners[2].world * wx.z - s.input.in_world;
    s.world_dy = corners[0].world * wy.x + corners[1].world * wy.y + corners[2].world * wy.z - s.input.in_world;

    float3 normal = float3(0.0), normal_x = float3(0.0), normal_y = float3(0.0), before = float3(0.0);
    float4 color = float4(0.0), tangent = float4(0.0);
    float2 uv = float2(0.0), uv_x = float2(0.0), uv_y = float2(0.0);
    float2 uv1 = float2(0.0), uv1_x = float2(0.0), uv1_y = float2(0.0);
    [unroll] for (uint c = 0u; c < 3u; c++) {
        Gbuffer_Corner p = corners[c];
        float3 n = transform_normal(inst.world_inv, p.v.normal);
        normal += n * w[c];
        normal_x += n * wx[c];
        normal_y += n * wy[c];
        color += p.v.color * w[c];
        if (tangents) tangent += instance_tangent(inst, k.mirrored, p.v.tangent) * w[c];
        uv += p.v.uv * w[c];
        uv_x += p.v.uv * wx[c];
        uv_y += p.v.uv * wy[c];
        uv1 += p.v.uv1 * w[c];
        uv1_x += p.v.uv1 * wx[c];
        uv1_y += p.v.uv1 * wy[c];
        // The point in the frame before: where the hook put each corner then,
        // with the color of that corner, which a hook may read as a number of
        // its own (the corner of a billboard), not one blended across the
        // triangle. Once a corner, and only while something moves.
        if (!k.still) before += gbuffer_corner_world_previous(inst, mesh, cluster, block, k, p) * w[c];
    }
    uint2 surface = corners[0].v.surface;
    s.input.in_normal = normal;
    s.input.in_vertex_color = color;
    s.input.in_color = (k.tinted ? color.rgb : float3(1.0)) * instance_tint(entry.instance, inst);
    // A far mesh: its emission joins that of the instance, and its roughness
    // and metallic replace those of its material.
    s.input.in_emission = instance_emission(inst) + ((surface.x & MESH_SURFACE_SET) != 0u ? surface_emission(surface.y) : float3(0.0));
    s.input.in_surface = surface.x;
    // What is linear in the triangle is taken to the clip spaces once.
    s.input.in_clip = view_clip_unjittered(s.input.in_world);
    s.input.in_prev_clip = view_clip_previous(k.still ? s.input.in_world : before);
    s.input.in_flags = k.flags;
    // A two-sided card may carry the normal of the plant it represents.
    // When it points more along the card than out of it, crossing its horizon
    // must not turn the whole plant upside down. Use the plane before sway.
    if (m.two_sided != 0u) {
        float3 face = cross(corners[1].rest - corners[0].rest, corners[2].rest - corners[0].rest);
        float along = dot(normal, face);
        if (2.0 * along * along < dot(face, face) * dot(normal, normal)) s.input.in_flags |= RASTER_FLAG_TANGENTIAL;
    }
    s.input.in_uv = uv;
    s.input.in_material = k.material;
    s.input.in_instance = entry.instance;
    s.input.in_uv1 = uv1;
    s.input.in_tangent = tangent;
    s.input = raster_facing(s.input, front);
    s.uv_gradients = float4(uv_x - uv, uv_y - uv);
    s.uv1_gradients = float4(uv1_x - uv1, uv1_y - uv1);
    s.normal_x = normal_x;
    s.normal_y = normal_y;
    return s;
}

// Whether the point a neighbor of the quad shows, `step` pixels along an
// axis, continues the surface of this one (of the same material): its place
// and uv are within half a step of where the plane of this triangle puts
// them, for what the bend of a smooth surface moves in a pixel. False across
// a silhouette or a seam of the uv.
bool resolve_continues(Resolve_Point s, float step, float3 world_d, float2 uv_d, float2 uv1_d, float3 world, float2 uv, float2 uv1) {
    float3 off_world = world - (s.input.in_world + world_d * step);
    float2 off_uv = uv - (s.input.in_uv + uv_d * step), off_uv1 = uv1 - (s.input.in_uv1 + uv1_d * step);
    float slack = 1e-6 * fragment_depth(s.input);
    return dot(off_world, off_world) <= 0.25 * dot(world_d, world_d) + slack * slack
        && dot(off_uv, off_uv) <= 0.25 * dot(uv_d, uv_d) + 1e-14 && dot(off_uv1, off_uv1) <= 0.25 * dot(uv1_d, uv1_d) + 1e-14;
}

// Counts what the resolve shades (Stats_Block.resolved), in a frame that asks
// for it (FRAME_FLAG_RESOLVE_COUNTED): the pixels, and of each quad, by its
// first pixel that is not a helper, its helpers and whether it evaluates
// again; one atomic of each per wave.
void resolve_count(bool helper, uint2 odd, bool again) {
    uint live = helper ? 0u : 1u;
    uint lives = QuadReadLaneAt(live, 0u) | (QuadReadLaneAt(live, 1u) << 1u) | (QuadReadLaneAt(live, 2u) << 2u) | (QuadReadLaneAt(live, 3u) << 3u);
    if (helper) return;
    bool first = firstbitlow(lives) == odd.y * 2u + odd.x;
    uint3 counted = WaveActiveSum(uint3(1u, first ? 4u - countbits(lives) : 0u, first && again ? 1u : 0u));
    if (WaveIsFirstLane()) {
        InterlockedAdd(resolve_stats[0].resolved[0], counted.x);
        if (counted.y != 0u) InterlockedAdd(resolve_stats[0].resolved[1], counted.y);
        if (counted.z != 0u) InterlockedAdd(resolve_stats[0].resolved[2], counted.z);
    }
}

// Whether what a pixel samples is recorded (Params_Block.feedback_tile): a
// tile is whole waves, which then skip the recording together.
bool resolve_records(uint2 pixel) {
    if (params.feedback_tile == 0u) return true;
    uint2 group = (pixel / TEXTURE_FEEDBACK_TILE) & 1u;
    return group.x + group.y * 2u + 1u == params.feedback_tile;
}

// The first nonzero value of the four pixels of a quad, the same in all four.
uint quad_first(uint value) {
    uint l0 = QuadReadLaneAt(value, 0u), l1 = QuadReadLaneAt(value, 1u), l2 = QuadReadLaneAt(value, 2u), l3 = QuadReadLaneAt(value, 3u);
    return l0 != 0u ? l0 : l1 != 0u ? l1 : l2 != 0u ? l2 : l3;
}

Stage_Output resolve_shade(Instance inst, Material m, Resolve_Point s, bool2 steady, int2 pixel, bool owns) {
    material_uv_gradients[0] = s.uv_gradients;
    material_uv_gradients[1] = s.uv1_gradients;
    material_world_gradients[0] = s.world_dx;
    material_world_gradients[1] = s.world_dy;
    // Of the normal, normalized, where specular antialiasing (an axis that is
    // not steady) or a program (mirai_vertex_normal) reads them.
    material_normal_gradients[0] = float3(0.0);
    material_normal_gradients[1] = float3(0.0);
    if (!all(steady) || m.program_id != 0u) {
        float3 n = normalize(s.input.in_normal);
        material_normal_gradients[0] = normalize(s.normal_x) - n;
        material_normal_gradients[1] = normalize(s.normal_y) - n;
    }
    material_steady = steady;
    float3 to_camera = to_eye(s.input.in_world);
    float3 n;
    Mirai_Surface_Context ctx = fragment_context(s.input, inst, m, to_camera, n);
    Fragment f = fragment_evaluate(s.input, m, to_camera, ctx, n);
    if (MIRAI_DECALS) {
        float3 smooth = normalize(s.input.in_normal);
        decal_apply(f, pixel, fragment_turned(s.input, to_camera) ? -smooth : smooth);
    }
#ifdef MIRAI_SPARSE_LAYERS
    // Only the winning program reaches this pixel. Its normal bits guard every
    // layer read, so a surface with no layers need not erase the last one.
    if (owns && (f.values.layers.bits & MATERIAL_LAYERS_HELD) != 0u)
        resolve_layers[pixel] = gbuffer_layers_pack(f.values.layers);
#endif
    Stage_Output output = gbuffer_output(s.input, f);
    if (MIRAI_NESTED_PIXELS) output = gbuffer_output_nested(output);
    return output;
}

// The least cosine between the interpolated normals of two pixels of a quad
// that continue one surface: below it they are across a hard edge.
static const float RESOLVE_STEADY_LEAST = 0.9;

// The tests of the program depth run before the fragment: a pixel of
// another program fails them, and is a helper of its quad.
[shader("fragment")]
[earlydepthstencil]
Stage_Output main(float4 pixel : SV_Position) {
    // A helper is a pixel of the quad that is not of this program: it gives
    // the others its derivatives and writes nothing, nor reports what it samples.
    bool helper = IsHelperLane();
    uint own = helper ? 0u : visibility.Load(int3(int2(pixel.xy), 0));
    uint across_x = QuadReadAcrossX(own), across_y = QuadReadAcrossY(own), across_d = QuadReadAcrossDiagonal(own);
    uint id = own != 0u ? own : across_x != 0u ? across_x : across_y != 0u ? across_y : across_d;
    // No pixel of the quad shows a triangle of this program (the same in all
    // four): nothing is built, nor read through an id that names none.
    if (id == 0u) return (Stage_Output)0;
    Instance inst;
    Material m;
    Resolve_Point s = resolve_point(id, pixel.xy, inst, m);

    // What each neighbor shows, against what this triangle says it shows.
    uint2 odd = uint2(pixel.xy) & 1u;
    float2 step = float2(odd.x == 0u ? 1.0 : -1.0, odd.y == 0u ? 1.0 : -1.0);
    float3 world = s.input.in_world;
    float2 uv = s.input.in_uv, uv1 = s.input.in_uv1;
    uint material = s.input.in_material;
    bool2 steady;
    steady.x = QuadReadAcrossX(material) == material && resolve_continues(s, step.x, s.world_dx, s.uv_gradients.xy, s.uv1_gradients.xy, QuadReadAcrossX(world), QuadReadAcrossX(uv), QuadReadAcrossX(uv1));
    steady.y = QuadReadAcrossY(material) == material && resolve_continues(s, step.y, s.world_dy, s.uv_gradients.zw, s.uv1_gradients.zw, QuadReadAcrossY(world), QuadReadAcrossY(uv), QuadReadAcrossY(uv1));
    uint broken = all(steady) ? 0u : 1u;
    // The spread of the normal for specular antialiasing stops at a hard
    // edge, where the place and the uv go on but the normal turns: there the
    // interpolated normal of the triangle gives it. The derivatives of a
    // program, which take uv and place, still hold across it.
    float3 smooth = normalize(s.input.in_normal);
    steady.x = steady.x && dot(QuadReadAcrossX(smooth), smooth) > RESOLVE_STEADY_LEAST;
    steady.y = steady.y && dot(QuadReadAcrossY(smooth), smooth) > RESOLVE_STEADY_LEAST;
    broken |= QuadReadAcrossX(broken) | QuadReadAcrossY(broken) | QuadReadAcrossDiagonal(broken);

    bool again = broken != 0u && mirai_program_derivatives;
    if ((frame.flags & FRAME_FLAG_RESOLVE_COUNTED) != 0u) resolve_count(helper, odd, again);
    // Once, or, where the quad evaluates again, once a triangle of its pixels,
    // each pixel keeping the round of its own: the material is inlined once.
    Stage_Output output = (Stage_Output)0;
    uint pending = own, built = id;
    bool silent = helper || !resolve_records(uint2(pixel.xy));
    texture_feedback_quiet = silent;
    for (uint round = 0u; round < 4u; round++) {
        uint leader = id;
        if (again) {
            leader = quad_first(pending);
            if (leader == 0u) break;
            texture_feedback_quiet = silent || pending != leader;
            // A triangle already built is not built again.
            if (leader != built) {
                s = resolve_point(leader, pixel.xy, inst, m);
                built = leader;
            }
            steady = bool2(true, true);
        }
        bool owns = !helper && (!again || pending == leader);
        Stage_Output shaded = resolve_shade(inst, m, s, steady, int2(pixel.xy), owns);
        if (!again) return shaded;
        if (pending == leader) {
            output = shaded;
            pending = 0u;
        }
    }
    texture_feedback_quiet = false;
    return output;
}
