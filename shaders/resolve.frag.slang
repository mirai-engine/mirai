#include "native.slang"
//! per surface program opaque
// The material of each pixel of the visibility target (visibility.slang), once:
// the draw of a class of a Surface program covers the view, at the depth that
// only the pixels of the class have (program_depth.frag). The triangle a pixel
// shows is built again with the functions of the raster (copy.slang); its
// barycentrics at the pixel and at the next pixels along x and y give the
// inputs and their exact screen gradients, which the rows and the programs
// take (mirai_dual.slang).
//
// A pixel of the quad that is of no triangle of this program is given the
// triangle of a neighbor, at its own place, for the derivatives of the shading
// normal (specular antialiasing), which take those of the interpolated normal
// where the triangles of a quad do not continue one another.
//
// plain: no pixel is of a copy that is rich (cull_copies.comp): posed, moved
// since the frame before, with a surface of its own, values of its instance
// over more than the parameters of its program or layers past the plain ones.
// swayed: with plain, some are of copies the vertex hook moves.
// nested: the pixels of a nested view. quiet: in a frame off the feedback turn
// of the program, nothing it samples is recorded (textures_feedback_turn).
// decals: the view drew decals, which change the surface before it is packed
// (decal_buffer.slang).
//! constant plain MIRAI_RESOLVE_PLAIN
//! constant swayed MIRAI_RESOLVE_SWAYED
//! constant nested MIRAI_NESTED_PIXELS
//! constant quiet MIRAI_TEXTURE_FEEDBACK_QUIET
//! constant decals MIRAI_DECALS
#define MIRAI_TEXTURE_FEEDBACK
#define MATERIAL_GRADIENTS
#define MIRAI_ONE_PROGRAM
#define MIRAI_GIVEN resolve_given
#define MIRAI_MATERIAL_PLAIN MIRAI_RESOLVE_PLAIN
// Where the words of the row of the copy a pixel shows are, as its instance shows it (Copy.given).
static uint resolve_given = 0u;
#include "gbuffer_output.slang"
#include "visibility.slang"
#include "decal_buffer.slang"

// filtered: the view has the filter target of the decals.
struct Draw_Block { uint filtered; uint pad0; uint pad1; uint pad2; };
[[vk::binding(SLOT_DRAW, 0)]] ConstantBuffer<Draw_Block> draw : register(MIRAI_REGISTER(b, SLOT_DRAW), space0);
#ifdef MIRAI_HOOK_VERTEX
[[vk::binding(SLOT_PASS2, 0)]] StructuredBuffer<Copy_Moved> moved : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
#endif

float2 resolve_mix(float2 a, float2 b, float2 c, float3 w) { return a * w.x + b * w.y + c * w.z; }
float3 resolve_mix(float3 a, float3 b, float3 c, float3 w) { return a * w.x + b * w.y + c * w.z; }

// A point of a triangle at a pixel, with the screen gradients of its inputs.
struct Resolve_Point {
    Raster_Input input;
    float4 uv_gradients;  // of uv0: xy along x, zw along y
    float4 uv1_gradients;
    float3 world_dx, world_dy;
    float3 normal_dx, normal_dy;
    float3 face;          // the normal of the triangle in the world, as its corners wind
};

float4 resolve_color(Copy copy, uint3 corner, float3 w) {
    return copy_vertex_color(copy, corner.x) * w.x + copy_vertex_color(copy, corner.y) * w.y + copy_vertex_color(copy, corner.z) * w.z;
}

// The places of the corners come first and give the weights of the point and
// of the next pixels along x and y; then each corner adds what it has by its
// weights, so what is held at once is a point and not three corners.
Resolve_Point resolve_point(Copy copy, uint2 id, float2 pixel) {
    uint index = copy_index(copy);
    float morph = shape_morph(copy.shape);
    bool mirrored = copy_mirrored(copy);
    bool rich = !MIRAI_RESOLVE_PLAIN;
    bool posed = rich && copy_posed(copy.shape);
    bool batched = instance_batched(index);
    Chain chain = (Chain)0;
    Level level = (Level)0;
    if (rich) {
        chain = chains[copy.chain];
        level = levels[chain.first_level + shape_level(copy.shape)];
    }
    uint at = id.y * 3u;
    uint3 corner = uint3(level_index(at), level_index(at + 1u), level_index(at + 2u));
    // What mirrors its mesh, or a nested view that mirrors the world, turns its triangles around: they go the other way
    // round, and their front faces stay front.
    if (mirrored != (MIRAI_NESTED_PIXELS && view_mirrored())) corner = corner.xzy;

    float3 rest[3], placed[3];
    [unroll] for (uint k = 0u; k < 3u; k++) {
        rest[k] = posed ? posed_position(copy.places, corner[k]) : place_unit(copy.places, corner[k], morph);
        placed[k] = transform_point(copy.world, rest[k]);
    }
#ifdef MIRAI_HOOK_VERTEX
    Copy_Moved hook = (Copy_Moved)0;
    bool hooked = (rich || MIRAI_RESOLVE_SWAYED) && copy_swayed(copy);
    if (hooked) {
        hook = moved[id.x - 1u];
        [unroll] for (uint k = 0u; k < 3u; k++) placed[k] = copy_hooked(hook, placed[k], copy_vertex_color(copy, corner[k]));
    }
#endif
    float4 clip_a = copy_clip(copy, placed[0]);
    Visibility_Edges edges = visibility_edges(clip_a, copy_clip(copy, placed[1]), copy_clip(copy, placed[2]));
    float3 w, wx, wy;
    visibility_barycentrics(edges, pixel, w, wx, wy);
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
    bool two = copy.uv1 != INVALID;
    float4 box1 = float4(0.0);
    if (two && !copy_wide(copy)) box1 = chains[copy.chain].uv1;
    uint own = !rich || batched ? 0u : instances[index].color_count;
    bool colored = copy_colored(copy);
    [unroll] for (uint k = 0u; k < 3u; k++) {
        uint v = corner[k];
        float3 n;
        float4 t;
        float2 p;
        if (!rich) {
            bool wide = copy_wide(copy);
            uint word = copy.attributes + v * (wide ? ATTRIBUTE_WORDS_WIDE : ATTRIBUTE_WORDS);
            frame_unpack(vertex_words[word], vertex_words[word + 1u], morph, n, t);
            uint2 near_uv = uint2(vertex_words[word + 2u], vertex_words[word + 3u]);
            if (wide) p = lerp(asfloat(near_uv), asfloat(uint2(vertex_words[word + 4u], vertex_words[word + 5u])), morph);
            else p = uv_narrow(near_uv.x, near_uv.y, copy.uv, morph);
        } else {
            if (posed) {
                uint word = copy.places + v * POSED_WORDS;
                n = unpack_normal(vertex_words[word + 3u]);
                t = unpack_tangent(vertex_words[word + 4u]);
            } else {
                level_frame(chain, level, v, morph, n, t);
            }
            p = level_uv(chain, level, v, morph);
        }
        normal += n * w[k];
        normal_x += n * wx[k];
        normal_y += n * wy[k];
        tangent += t * w[k];
        uv += p * w[k];
        uv_x += p * wx[k];
        uv_y += p * wy[k];
        if (two) {
            uint word = copy.uv1 + v * (copy_wide(copy) ? UV1_WORDS_WIDE : UV1_WORDS);
            float2 q = copy_wide(copy) ? uv_wide(word, morph) : uv_narrow(vertex_words[word], vertex_words[word + 1u], box1, morph);
            uv1 += q * w[k];
            uv1_x += q * wx[k];
            uv1_y += q * wy[k];
        }
        if (colored) {
            uint number = level.first_number + v;
            float4 c = float4(1.0);
            if (number < own) c = unpack_rgba8(vertex_words[instances[index].colors + number]);
            else c = copy_vertex_color(copy, v);
            color += c * w[k];
        }
    }
    // To the world once: the lengths the interpolation left stay, which the frame of the normal maps is built with.
    float3 cofactors[3] = {cross(copy.world[1].xyz, copy.world[2].xyz), cross(copy.world[2].xyz, copy.world[0].xyz), cross(copy.world[0].xyz, copy.world[1].xyz)};
    float side = mirrored ? -1.0 : 1.0;
    normal_x = float3(dot(cofactors[0], normal_x), dot(cofactors[1], normal_x), dot(cofactors[2], normal_x)) * side;
    normal_y = float3(dot(cofactors[0], normal_y), dot(cofactors[1], normal_y), dot(cofactors[2], normal_y)) * side;
    float3 turned = float3(dot(cofactors[0], normal), dot(cofactors[1], normal), dot(cofactors[2], normal)) * side;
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
    // What multiplies the base color: the instance, and the colors of the vertices, which a program reads in its context.
    s.input.in_color = unpack_rgb9e5(copy.tint);
    if (!mirai_surface_program && colored) s.input.in_color *= color.rgb;
    s.input.in_emission = unpack_rgb9e5(copy.emission);
    s.input.in_surface = 0u;
    if (rich && (chain.flags & CHAIN_FLAG_SURFACE) != 0u) {
        // A far mesh: its emission joins that of the instance, and its roughness
        // and metallic replace those of its material, as its first corner says.
        uint word = level_surfaces(chain, level) + corner.x * SURFACE_WORDS;
        s.input.in_surface = vertex_words[word] | MESH_SURFACE_SET;
        s.input.in_emission += unpack_rgb9e5(vertex_words[word + 1u]);
    }
    s.input.in_flags = 0u;
    s.input.in_material = copy.material;
    s.input.in_instance = index;
    // Counter-clockwise on the screen is the front, as the raster takes it.
    s.input = raster_facing(s.input, visibility_counterclockwise(edges, clip_a));

    // Where the point was: what is plain stands still.
    float3 before = s.input.in_world;
#ifdef MIRAI_HOOK_VERTEX
    bool stood = !rich && !hooked;
#else
    bool stood = !rich;
#endif
    if (!stood) {
        before = resolve_mix(rest[0], rest[1], rest[2], w);
        if (posed) {
            uint was = chain_posed_words(meshes[instance_mesh(instances[index])], chain, instances[index].meta.w).y;
            before = resolve_mix(posed_position(was, corner.x), posed_position(was, corner.y), posed_position(was, corner.z), w);
        }
        float4 from[3] = copy.world;
        if (rich && !batched) {
            if (posed) from = instances[index].prev_world;
            else chain_world(chain, instances[index].prev_world, from);
        }
        before = transform_point(from, before);
#ifdef MIRAI_HOOK_VERTEX
        if (hooked) before = copy_hooked_before(hook, before, resolve_color(copy, corner, w));
#endif
    }
    s.input.in_prev_clip = view_clip_previous(before);
    return s;
}

// The instance of a copy, whose place the cull made.
Instance resolve_instance(Copy copy, uint index) {
    if (!instance_batched(index)) return instances[index];
    Instance inst = batch_row(batch_of(index));
    inst.wet = copy_wet(copy);
    Chain chain = chains[copy.chain];
    float3 corner = chain.corner / chain.span;
    for (uint row = 0u; row < 3u; row++) inst.world[row] = float4(copy.world[row].xyz / chain.span, copy.world[row].w - dot(copy.world[row].xyz, corner));
    return inst;
}

static const float STEADY_LEAST = 0.9; // cosine between the interpolated normals of two pixels of one surface

[shader("fragment")]
[earlydepthstencil]
Stage_Output main(float4 pixel : SV_Position) {
    int2 at = int2(pixel.xy);
    bool helper = IsHelperLane();
    uint2 own = helper ? uint2(0u, 0u) : visibility.Load(int3(at, 0));
    uint2 across_x = QuadReadAcrossX(own), across_y = QuadReadAcrossY(own), across_d = QuadReadAcrossDiagonal(own);
    uint2 id = own.x != 0u ? own : across_x.x != 0u ? across_x : across_y.x != 0u ? across_y : across_d;
    if (id.x == 0u) return (Stage_Output)0;
    Copy copy = copies[id.x - 1u];
    Resolve_Point s = resolve_point(copy, id, pixel.xy);

    // Along each axis, whether the neighbor of the quad shows the same copy and its surface goes on: not past a hard edge.
    float3 smooth = normalize(s.input.in_normal);
    bool2 steady = bool2(QuadReadAcrossX(id.x) == id.x && dot(QuadReadAcrossX(smooth), smooth) > STEADY_LEAST, QuadReadAcrossY(id.x) == id.x && dot(QuadReadAcrossY(smooth), smooth) > STEADY_LEAST);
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
    resolve_given = copy.given;
    Material m = material_row_given(s.input.in_material, MIRAI_RESOLVE_PLAIN ? 0u : copy.given);
    Mirai_Surface_Context ctx = fragment_surface_context(s.input, m, to_camera, n);
    ctx = fragment_footprint(ctx, s.input);
    if (mirai_surface_program) {
        ctx = material_context_instance(ctx, resolve_instance(copy, s.input.in_instance), s.input.in_vertex_color);
    } else {
        ctx.vertex_color = s.input.in_vertex_color;
        ctx.wet = copy_wet(copy);
    }
    Fragment f = fragment_evaluate(s.input, m, to_camera, ctx, n);
    if (MIRAI_DECALS) {
        decal_apply(f, at, fragment_turned(s.input, to_camera) ? -smooth : smooth, draw.filtered != 0u);
    }
    float face_length2 = dot(s.face, s.face);
    float3 face = face_length2 > 1e-30 ? s.face * rsqrt(face_length2) : f.normal;
    Stage_Output output = gbuffer_output(s.input, f, dot(face, to_camera) < 0.0 ? -face : face);
    if (MIRAI_NESTED_PIXELS) output = gbuffer_output_nested(output);
    return output;
}
