#include "native.slang"
//! per surface program opaque
// The material of each pixel of the visibility target (visibility.slang), once:
// the draw of a Surface program covers the tiles that show it (resolve.vert,
// program_tiles.comp), and only its pixels write. The triangle a pixel shows
// is built again with the functions of the raster (copy.slang); its
// barycentrics at the pixel and at the next pixels along x and y give the
// inputs and their exact screen gradients, which the rows and the programs
// take (mirai_dual.slang).
//
// A pixel of the quad that is of no triangle of this program is given the
// triangle of a neighbor, at its own place, for the derivatives of the shading
// normal (specular antialiasing), which take those of the interpolated normal
// where the triangles of a quad do not continue one another.
//
// nested: the pixels of a nested view. quiet: in a frame off the feedback turn
// of the program, nothing it samples is recorded (textures_feedback_turn).
// decals: the view drew decals, which change the surface before it is packed
// (decal_buffer.slang).
//! constant nested MIRAI_NESTED_PIXELS
//! constant quiet MIRAI_TEXTURE_FEEDBACK_QUIET
//! constant decals MIRAI_DECALS
#define MIRAI_TEXTURE_FEEDBACK
#define MATERIAL_GRADIENTS
#define MIRAI_ONE_PROGRAM
#include "gbuffer_output.slang"
#include "visibility.slang"
#include "decal_buffer.slang"

// program: that of the draw; detailed: as in program_tiles.comp; filtered: the
// view has the filter target of the decals.
struct Draw_Block { uint program; uint detailed; uint filtered; uint pad; };
[[vk::binding(SLOT_DRAW, 0)]] ConstantBuffer<Draw_Block> draw : register(MIRAI_REGISTER(b, SLOT_DRAW), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float> depth : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS3, 0)]] StructuredBuffer<float> program_details : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);
#ifdef MIRAI_HOOK_VERTEX
[[vk::binding(SLOT_PASS2, 0)]] StructuredBuffer<Copy_Moved> moved : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
#endif

float2 resolve_mix(float2 a, float2 b, float2 c, float3 w) { return a * w.x + b * w.y + c * w.z; }
float3 resolve_mix(float3 a, float3 b, float3 c, float3 w) { return a * w.x + b * w.y + c * w.z; }

// A point of a triangle at a pixel, with the screen gradients of its inputs.
struct Resolve_Point {
    Raster_Input input;   // without its color, emission and surface (resolve_tints)
    float4 uv_gradients;  // of uv0: xy along x, zw along y
    float4 uv1_gradients;
    float3 world_dx, world_dy;
    float3 normal_dx, normal_dy;
    float3 face;          // the normal of the triangle in the world, as its corners wind
    float3 emission;      // of a far mesh, at its first corner
};

// The places of the corners come first and give the weights of the point and
// of the next pixels along x and y; then each corner adds what it has by its
// weights, so what is held at once is a point and not three corners.
Resolve_Point resolve_point(uint2 id, float2 pixel) {
    Copy copy = copies[id.x - 1u];
    uint index = copy_index(copy);
    Chain chain = chains[copy.chain];
    Level level = levels[chain.first_level + shape_level(copy.shape)];
    float morph = shape_morph(copy.shape);
    bool mirrored = copy_mirrored(copy);
    bool posed = copy_posed(copy.shape);
    bool batched = instance_batched(index);
    uint posed_now = INVALID, posed_before = INVALID;
    if (posed) {
        Mesh mesh = meshes[instance_mesh(instances[index])];
        posed_now = chain_posed(mesh, chain);
        posed_before = chain_posed_before(mesh, chain);
        // The part of a skinned mesh the view does not draw is drawn collapsed.
        if (mesh.part_word != INVALID && !view_draws_layers(mesh.part_layers, instances[index].meta.w)) {
            posed_now = mesh.part_word + chain.first_number * POSED_WORDS;
            posed_before = posed_now + mesh.number_count * POSED_WORDS;
        }
    }
    uint at = id.y * 3u;
    uint3 corner = uint3(level_index(at), level_index(at + 1u), level_index(at + 2u));
    // What mirrors its mesh turns its triangles around: they go the other way round, and their front faces stay front.
    if (mirrored) corner = corner.xzy;

    float3 rest[3], placed[3];
    [unroll] for (uint k = 0u; k < 3u; k++) {
        rest[k] = posed ? posed_position(posed_now, corner[k]) : place_unit(level.word, corner[k], morph);
        placed[k] = transform_point(copy.world, rest[k]);
    }
#ifdef MIRAI_HOOK_VERTEX
    Copy_Moved hook;
    hook.now = float4(0.0);
    hook.before = float4(0.0);
    if (batched) hook = moved[id.x - 1u];
    bool hooked = any(hook.now != 0.0) || any(hook.before != 0.0);
    if (hooked) {
        [unroll] for (uint k = 0u; k < 3u; k++) placed[k] = copy_hooked(copy, placed[k], chain_color(chain, level, corner[k]), hook.now);
    }
#endif
    float4 clip_a = copy_clip(copy, placed[0]);
    Visibility_Edges edges = visibility_edges(clip_a, copy_clip(copy, placed[1]), copy_clip(copy, placed[2]));
    float3 w = visibility_barycentrics(edges, pixel);
    float3 wx = visibility_barycentrics(edges, pixel + float2(1.0, 0.0)) - w;
    float3 wy = visibility_barycentrics(edges, pixel + float2(0.0, 1.0)) - w;
    Resolve_Point s;
    s.face = cross(placed[1] - placed[0], placed[2] - placed[0]);
    s.input.in_world = resolve_mix(placed[0], placed[1], placed[2], w);
    s.world_dx = resolve_mix(placed[0], placed[1], placed[2], wx);
    s.world_dy = resolve_mix(placed[0], placed[1], placed[2], wy);
    s.input.in_clip = view_clip_unjittered(s.input.in_world);

    float3 normal = float3(0.0), normal_x = float3(0.0), normal_y = float3(0.0);
    float4 tangent = float4(0.0), color = float4(0.0);
    float2 uv = float2(0.0), uv_x = float2(0.0), uv_y = float2(0.0);
    float2 uv1 = float2(0.0), uv1_x = float2(0.0), uv1_y = float2(0.0);
    bool two = (chain.flags & CHAIN_FLAG_UV1) != 0u;
    uint own = batched ? 0u : instances[index].color_count;
    bool colored = own != 0u || (chain.flags & CHAIN_FLAG_COLORS) != 0u;
    [unroll] for (uint k = 0u; k < 3u; k++) {
        uint v = corner[k];
        float3 n;
        float4 t;
        if (posed) {
            uint word = posed_now + v * POSED_WORDS;
            n = unpack_normal(vertex_words[word + 3u]);
            t = unpack_tangent(vertex_words[word + 4u]);
        } else {
            level_frame(chain, level, v, morph, n, t);
        }
        normal += n * w[k];
        normal_x += n * wx[k];
        normal_y += n * wy[k];
        tangent += t * w[k];
        float2 p = level_uv(chain, level, v, morph);
        uv += p * w[k];
        uv_x += p * wx[k];
        uv_y += p * wy[k];
        if (two) {
            float2 q = level_uv1(chain, level, v, morph, p);
            uv1 += q * w[k];
            uv1_x += q * wx[k];
            uv1_y += q * wy[k];
        }
        if (colored) {
            uint number = level.first_number + v;
            color += (number < own ? unpack_rgba8(vertex_words[instances[index].colors + number]) : chain_color(chain, level, v)) * w[k];
        }
    }
    // To the world once: the lengths the interpolation left stay, which the frame of the normal maps is built with.
    float3 cofactors[3] = {cross(copy.world[1].xyz, copy.world[2].xyz), cross(copy.world[2].xyz, copy.world[0].xyz), cross(copy.world[0].xyz, copy.world[1].xyz)};
    float side = mirrored ? -1.0 : 1.0;
    normal_x = (cofactors[0] * normal_x.x + cofactors[1] * normal_x.y + cofactors[2] * normal_x.z) * side;
    normal_y = (cofactors[0] * normal_y.x + cofactors[1] * normal_y.y + cofactors[2] * normal_y.z) * side;
    float3 turned = (cofactors[0] * normal.x + cofactors[1] * normal.y + cofactors[2] * normal.z) * side;
    float shrink = length(normal) / max(length(turned), 1e-20);
    s.input.in_normal = turned * shrink;
    float3 along = transform_vector(copy.world, tangent.xyz);
    s.input.in_tangent = float4(along * (length(tangent.xyz) / max(length(along), 1e-20)), tangent.w * side);
    s.input.in_vertex_color = colored ? color : float4(1.0);
    s.input.in_uv = uv;
    s.input.in_uv1 = two ? uv1 : uv;
    s.uv_gradients = float4(uv_x, uv_y);
    s.uv1_gradients = two ? float4(uv1_x, uv1_y) : s.uv_gradients;
    float3 unit = normalize(turned);
    s.normal_dx = normalize(turned + normal_x) - unit;
    s.normal_dy = normalize(turned + normal_y) - unit;
    s.input.in_color = float3(1.0);
    s.input.in_emission = float3(0.0);
    s.input.in_surface = 0u;
    s.emission = float3(0.0);
    if ((chain.flags & CHAIN_FLAG_SURFACE) != 0u) {
        // A far mesh: its emission joins that of the instance, and its roughness
        // and metallic replace those of its material, as its first corner says.
        uint word = level_surfaces(chain, level) + corner.x * SURFACE_WORDS;
        s.input.in_surface = vertex_words[word] | MESH_SURFACE_SET;
        s.emission = surface_emission(vertex_words[word + 1u]);
    }
    s.input.in_flags = 0u;
    s.input.in_material = copy.material;
    s.input.in_instance = index;
    // Counter-clockwise on the screen is the front, as the raster takes it.
    s.input = raster_facing(s.input, visibility_counterclockwise(edges, clip_a));

    // Where the point was: what a batch holds stands still but for the hook, and
    // the others moved as their instance did.
    float3 before = resolve_mix(rest[0], rest[1], rest[2], w);
    if (posed) before = resolve_mix(posed_position(posed_before, corner.x), posed_position(posed_before, corner.y), posed_position(posed_before, corner.z), w);
    float4 from[3] = copy.world;
    if (!batched) {
        if (posed) from = instances[index].prev_world;
        else chain_world(chain, instances[index].prev_world, from);
    }
    before = transform_point(from, before);
#ifdef MIRAI_HOOK_VERTEX
    if (hooked) before = copy_hooked(copy, before, s.input.in_vertex_color, hook.before);
#endif
    s.input.in_prev_clip = view_clip_previous(before);
    return s;
}

// The color, the emission and the surface a point takes from its instance.
void resolve_tints(inout Resolve_Point s, Instance inst, Material m) {
    s.input.in_color = instance_tint(s.input.in_instance, inst);
    // A program reads the color of the vertices in its context.
    if ((inst.meta.w & INSTANCE_FLAG_UNIFORM_COLOR) == 0u && m.program_id == 0u) s.input.in_color *= s.input.in_vertex_color.rgb;
    s.input.in_emission = instance_emission(inst) + s.emission;
}

// The instance of a copy, whose place the cull made.
Instance resolve_instance(Copy copy, uint index) {
    if (!instance_batched(index)) return instances[index];
    Instance inst = batch_row(batch_of(index));
    uint colors = batch_colors(inst);
    if (colors != 0u) inst.wet = float(value_word(colors - 1u + index - frame.instance_count - batch_first(inst)) >> 24u) / 255.0;
    Chain chain = chains[copy.chain];
    float3 corner = chain.corner / chain.span;
    for (uint row = 0u; row < 3u; row++) inst.world[row] = float4(copy.world[row].xyz / chain.span, copy.world[row].w - dot(copy.world[row].xyz, corner));
    return inst;
}

[shader("fragment")]
Stage_Output main(float4 pixel : SV_Position) {
    int2 at = int2(pixel.xy);
    uint2 own = IsHelperLane() ? uint2(0u, 0u) : visibility.Load(int3(at, 0));
    if (own.x != 0u) {
        uint program = materials[copies[own.x - 1u].material].shared.program_id;
        float detail = draw.detailed != 0u && program != 0u ? program_details[program] : 0.0;
        float span = detail > 0.0 ? pixel_span(pixel.xy, depth.Load(int3(at, 0))) : 0.0;
        // A pixel of another program is a helper of its quad.
        if (pixel_program(program, detail, uint2(at), span) != draw.program) own = uint2(0u, 0u);
    }
    bool helper = own.x == 0u;
    uint2 across_x = QuadReadAcrossX(own), across_y = QuadReadAcrossY(own), across_d = QuadReadAcrossDiagonal(own);
    uint2 id = own.x != 0u ? own : across_x.x != 0u ? across_x : across_y.x != 0u ? across_y : across_d;
    // No pixel of the quad shows a triangle of this program.
    if (id.x == 0u) {
        discard;
        return (Stage_Output)0;
    }
    Resolve_Point s = resolve_point(id, pixel.xy);

    // Along each axis, whether the neighbor of the quad shows the same copy, whose surface goes on.
    bool2 steady = bool2(QuadReadAcrossX(id.x) == id.x, QuadReadAcrossY(id.x) == id.x);
    // One pixel of each 4x4 records what it samples, another each frame.
    uint turn = frame.frame_index;
    texture_feedback_quiet = helper || any((uint2(at) & 3u) != (uint2(turn, turn >> 2u) & 3u));
    material_uv_gradients[0] = s.uv_gradients;
    material_uv_gradients[1] = s.uv1_gradients;
    material_world_gradients[0] = s.world_dx;
    material_world_gradients[1] = s.world_dy;
    material_normal_gradients[0] = s.normal_dx;
    material_normal_gradients[1] = s.normal_dy;
    material_steady = steady;
    float3 to_camera = to_eye(s.input.in_world);
    float3 n;
    Instance inst = resolve_instance(copies[id.x - 1u], s.input.in_instance);
    Material m = material_row(s.input.in_material, inst.material_values);
    resolve_tints(s, inst, m);
    Mirai_Surface_Context ctx = fragment_context(s.input, inst, m, to_camera, n);
    Fragment f = fragment_evaluate(s.input, m, to_camera, ctx, n);
    if (MIRAI_DECALS) {
        float3 smooth = normalize(s.input.in_normal);
        decal_apply(f, at, fragment_turned(s.input, to_camera) ? -smooth : smooth, draw.filtered != 0u);
    }
    if (helper) discard;
    float face_length2 = dot(s.face, s.face);
    float3 face = face_length2 > 1e-30 ? s.face * rsqrt(face_length2) : f.normal;
    Stage_Output output = gbuffer_output(s.input, f, dot(face, to_camera) < 0.0 ? -face : face);
    if (MIRAI_NESTED_PIXELS) output = gbuffer_output_nested(output);
    return output;
}
