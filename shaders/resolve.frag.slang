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
#include "gbuffer_output.slang"
#include "visibility.slang"
#include "decal_buffer.slang"

// program: that of the draw; detailed: as in program_tiles.comp.
struct Draw_Block { uint program; uint detailed; uint pad0; uint pad1; };
[[vk::binding(SLOT_DRAW, 0)]] ConstantBuffer<Draw_Block> draw : register(MIRAI_REGISTER(b, SLOT_DRAW), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float> depth : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS3, 0)]] StructuredBuffer<float> program_details : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);
#ifdef MIRAI_HOOK_VERTEX
[[vk::binding(SLOT_PASS2, 0)]] StructuredBuffer<Copy_Moved> moved : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
#endif

// A corner of the triangle a pixel shows, as the raster placed it.
struct Resolve_Corner {
    float4 position; // jittered clip
    float3 world;
    float3 before;   // in the world, in the frame before
    float3 normal;   // a unit, in the world
    float4 tangent;
    float2 uv, uv1;
    float4 color;    // of the vertex, with the colors of the instance
};

// What the corners of a triangle share.
struct Resolve_Copy {
    Copy copy;
    Instance inst;
    Chain chain;
    Level level;
    float morph;
    uint posed, posed_before; // INVALID: at rest
    bool mirrored;
    bool still;               // it is where it was in the frame before
    float4 before[3];         // where its unit cube (its mesh, posed) was
    float4 hook_now, hook_before;
};

Resolve_Corner resolve_corner(Resolve_Copy r, uint vertex, bool tangents) {
    Mesh_Point p = level_point(r.chain, r.level, vertex, r.morph, r.posed);
    Resolve_Corner c;
    float4 color = instance_vertex_color(r.inst, r.level.first_number + vertex, p.color);
    float3 place = r.posed != INVALID ? p.position : place_unit(r.level.word, vertex, r.morph);
    c.world = transform_point(r.copy.world, place);
    c.before = c.world;
    if (!r.still) {
        float3 was = r.posed_before != INVALID ? posed_position(r.posed_before, vertex) : place;
        c.before = transform_point(r.before, was);
    }
#ifdef MIRAI_HOOK_VERTEX
    c.world = copy_hooked(r.copy, c.world, color, r.hook_now);
    c.before = copy_hooked(r.copy, c.before, color, r.hook_before);
#endif
    c.position = copy_clip(r.copy, c.world);
    c.normal = cofactor_normal(r.copy.world, p.normal, r.mirrored);
    c.tangent = float4(0.0);
    if (tangents) c.tangent = float4(normalize(transform_vector(r.copy.world, p.tangent.xyz)), r.mirrored ? -p.tangent.w : p.tangent.w);
    c.uv = p.uv;
    c.uv1 = p.uv1;
    c.color = color;
    return c;
}

// A triangle as the raster placed it.
struct Resolve_Triangle {
    Resolve_Corner a, b, c;
    Visibility_Edges edges;
    float3 face;     // its normal in the world, as its corners wind
    float3 tint;     // of the base color: the instance's, and the color of the vertices where it tints the row
    bool tinted;
    float3 emission;
    uint surface;
    uint flags;
    uint instance;
    Instance inst;
    Material m;      // the row as the instance shows it
};

Resolve_Triangle resolve_triangle(uint2 id) {
    Resolve_Copy r;
    r.copy = copies[id.x - 1u];
    uint index = copy_index(r.copy);
    r.inst = scene_instance(index);
    r.chain = chains[r.copy.chain];
    r.level = levels[r.chain.first_level + shape_level(r.copy.shape)];
    r.morph = shape_morph(r.copy.shape);
    r.mirrored = copy_mirrored(r.copy);
    bool posed = copy_posed(r.copy.shape);
    r.posed = INVALID;
    r.posed_before = INVALID;
    if (posed) {
        Mesh mesh = meshes[instance_mesh(r.inst)];
        r.posed = chain_posed(mesh, r.chain);
        r.posed_before = chain_posed_before(mesh, r.chain);
        // The part of a skinned mesh the view does not draw is drawn collapsed.
        if (mesh.part_word != INVALID && !view_draws_layers(mesh.part_layers, r.inst.meta.w)) {
            r.posed = mesh.part_word + r.chain.first_number * POSED_WORDS;
            r.posed_before = r.posed + mesh.number_count * POSED_WORDS;
        }
    }
    r.still = r.posed_before == INVALID
        && all(r.inst.world[0] == r.inst.prev_world[0]) && all(r.inst.world[1] == r.inst.prev_world[1]) && all(r.inst.world[2] == r.inst.prev_world[2]);
    r.before = r.copy.world;
    if (!r.still) {
        if (posed) r.before = r.inst.prev_world;
        else chain_world(r.chain, r.inst.prev_world, r.before);
    }
    r.hook_now = float4(0.0);
    r.hook_before = float4(0.0);
#ifdef MIRAI_HOOK_VERTEX
    if (instance_batched(index)) {
        Copy_Moved hook = moved[id.x - 1u];
        r.hook_now = hook.now;
        r.hook_before = hook.before;
    }
#endif
    Resolve_Triangle t;
    t.inst = r.inst;
    t.m = material_row(r.copy.material, r.inst.material_values);
    bool tangents = material_tangents(t.m);
    uint at = id.y * 3u;
    uint3 corner = uint3(level_index(at), level_index(at + 1u), level_index(at + 2u));
    // What mirrors its mesh turns its triangles around: they go the other way round, and their front faces stay front.
    if (r.mirrored) corner = corner.xzy;
    t.a = resolve_corner(r, corner.x, tangents);
    t.b = resolve_corner(r, corner.y, tangents);
    t.c = resolve_corner(r, corner.z, tangents);
    t.edges = visibility_edges(t.a.position, t.b.position, t.c.position);
    t.face = cross(t.b.world - t.a.world, t.c.world - t.a.world);
    t.tint = instance_tint(index, r.inst);
    // A program reads the color in its context.
    t.tinted = (r.inst.meta.w & INSTANCE_FLAG_UNIFORM_COLOR) == 0u && t.m.program_id == 0u;
    t.emission = instance_emission(r.inst);
    t.surface = 0u;
    if ((r.chain.flags & CHAIN_FLAG_SURFACE) != 0u) {
        // A far mesh: its emission joins that of the instance, and its roughness
        // and metallic replace those of its material, as its first corner says.
        uint word = level_surfaces(r.chain, r.level) + corner.x * SURFACE_WORDS;
        t.surface = vertex_words[word] | MESH_SURFACE_SET;
        t.emission += surface_emission(vertex_words[word + 1u]);
    }
    t.flags = 0u;
    t.instance = index;
    return t;
}

float2 resolve_mix(float2 a, float2 b, float2 c, float3 w) { return a * w.x + b * w.y + c * w.z; }
float3 resolve_mix(float3 a, float3 b, float3 c, float3 w) { return a * w.x + b * w.y + c * w.z; }
float4 resolve_mix(float4 a, float4 b, float4 c, float3 w) { return a * w.x + b * w.y + c * w.z; }

// A point of a triangle at a pixel, with the screen gradients of its inputs.
struct Resolve_Point {
    Raster_Input input;
    float4 uv_gradients;  // of uv0: xy along x, zw along y
    float4 uv1_gradients;
    float3 world_dx, world_dy;
    float3 normal_dx, normal_dy;
};

Resolve_Point resolve_point(Resolve_Triangle t, float2 pixel) {
    float3 w = visibility_barycentrics(t.edges, pixel);
    float3 wx = visibility_barycentrics(t.edges, pixel + float2(1.0, 0.0));
    float3 wy = visibility_barycentrics(t.edges, pixel + float2(0.0, 1.0));
    Resolve_Point s;
    s.input.in_normal = resolve_mix(t.a.normal, t.b.normal, t.c.normal, w);
    s.input.in_vertex_color = resolve_mix(t.a.color, t.b.color, t.c.color, w);
    s.input.in_color = (t.tinted ? s.input.in_vertex_color.rgb : float3(1.0)) * t.tint;
    s.input.in_emission = t.emission;
    s.input.in_surface = t.surface;
    s.input.in_world = resolve_mix(t.a.world, t.b.world, t.c.world, w);
    // What is linear in the triangle is taken to the clip spaces once.
    s.input.in_clip = view_clip_unjittered(s.input.in_world);
    s.input.in_prev_clip = view_clip_previous(resolve_mix(t.a.before, t.b.before, t.c.before, w));
    s.input.in_flags = t.flags;
    s.input.in_uv = resolve_mix(t.a.uv, t.b.uv, t.c.uv, w);
    s.input.in_material = t.m.row;
    s.input.in_instance = t.instance;
    s.input.in_uv1 = resolve_mix(t.a.uv1, t.b.uv1, t.c.uv1, w);
    s.input.in_tangent = resolve_mix(t.a.tangent, t.b.tangent, t.c.tangent, w);
    // Counter-clockwise on the screen is the front, as the raster takes it.
    s.input = raster_facing(s.input, visibility_counterclockwise(t.edges, t.a.position));
    s.uv_gradients = float4(resolve_mix(t.a.uv, t.b.uv, t.c.uv, wx) - s.input.in_uv, resolve_mix(t.a.uv, t.b.uv, t.c.uv, wy) - s.input.in_uv);
    s.uv1_gradients = float4(resolve_mix(t.a.uv1, t.b.uv1, t.c.uv1, wx) - s.input.in_uv1, resolve_mix(t.a.uv1, t.b.uv1, t.c.uv1, wy) - s.input.in_uv1);
    s.world_dx = resolve_mix(t.a.world, t.b.world, t.c.world, wx) - s.input.in_world;
    s.world_dy = resolve_mix(t.a.world, t.b.world, t.c.world, wy) - s.input.in_world;
    float3 n = normalize(s.input.in_normal);
    s.normal_dx = normalize(resolve_mix(t.a.normal, t.b.normal, t.c.normal, wx)) - n;
    s.normal_dy = normalize(resolve_mix(t.a.normal, t.b.normal, t.c.normal, wy)) - n;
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

[shader("fragment")]
Stage_Output main(float4 pixel : SV_Position) {
    int2 at = int2(pixel.xy);
    uint2 own = IsHelperLane() ? uint2(0u, 0u) : visibility.Load(int3(at, 0));
    if (own.x != 0u) {
        Material m = materials[copies[own.x - 1u].material].shared;
        float detail = draw.detailed != 0u && m.program_id != 0u ? program_details[m.program_id] : 0.0;
        float span = detail > 0.0 ? pixel_span(pixel.xy, depth.Load(int3(at, 0))) : 0.0;
        // A pixel of another program is a helper of its quad.
        if (pixel_program(m, detail, uint2(at), span) != draw.program) own = uint2(0u, 0u);
    }
    bool helper = own.x == 0u;
    uint2 across_x = QuadReadAcrossX(own), across_y = QuadReadAcrossY(own), across_d = QuadReadAcrossDiagonal(own);
    uint2 id = own.x != 0u ? own : across_x.x != 0u ? across_x : across_y.x != 0u ? across_y : across_d;
    // No pixel of the quad shows a triangle of this program.
    if (id.x == 0u) {
        discard;
        return (Stage_Output)0;
    }
    Resolve_Triangle t = resolve_triangle(id);
    Resolve_Point s = resolve_point(t, pixel.xy);

    // What each neighbor shows, against what this triangle says it shows.
    uint2 odd = uint2(pixel.xy) & 1u;
    float2 step = float2(odd.x == 0u ? 1.0 : -1.0, odd.y == 0u ? 1.0 : -1.0);
    float3 world = s.input.in_world;
    float2 uv = s.input.in_uv, uv1 = s.input.in_uv1;
    uint material = s.input.in_material;
    bool2 steady;
    steady.x = QuadReadAcrossX(material) == material && resolve_continues(s, step.x, s.world_dx, s.uv_gradients.xy, s.uv1_gradients.xy, QuadReadAcrossX(world), QuadReadAcrossX(uv), QuadReadAcrossX(uv1));
    steady.y = QuadReadAcrossY(material) == material && resolve_continues(s, step.y, s.world_dy, s.uv_gradients.zw, s.uv1_gradients.zw, QuadReadAcrossY(world), QuadReadAcrossY(uv), QuadReadAcrossY(uv1));
    texture_feedback_quiet = helper;
    material_uv_gradients[0] = s.uv_gradients;
    material_uv_gradients[1] = s.uv1_gradients;
    material_world_gradients[0] = s.world_dx;
    material_world_gradients[1] = s.world_dy;
    material_normal_gradients[0] = s.normal_dx;
    material_normal_gradients[1] = s.normal_dy;
    material_steady = steady;
    float3 to_camera = to_eye(s.input.in_world);
    float3 n;
    Mirai_Surface_Context ctx = fragment_context(s.input, t.inst, t.m, to_camera, n);
    Fragment f = fragment_evaluate(s.input, t.m, to_camera, ctx, n);
    if (MIRAI_DECALS) {
        float3 smooth = normalize(s.input.in_normal);
        decal_apply(f, at, fragment_turned(s.input, to_camera) ? -smooth : smooth);
    }
    if (helper) discard;
    float face_length2 = dot(t.face, t.face);
    float3 face = face_length2 > 1e-30 ? t.face * rsqrt(face_length2) : f.normal;
    Stage_Output output = gbuffer_output(s.input, f, dot(face, to_camera) < 0.0 ? -face : face);
    if (MIRAI_NESTED_PIXELS) output = gbuffer_output_nested(output);
    return output;
}
