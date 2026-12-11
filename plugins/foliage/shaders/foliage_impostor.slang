//! mirai constant IMPOSTOR_NONE uint ../runtime/far.odin
// The far foliage drawn as octahedral impostors (foliage.Impostor_Row and
// Impostor_Instance; render.impostor_capture made their frames), in the
// Gbuffer stage. A dispatch keeps the instances a view sees
// (foliage_impostor_cull.comp), and one draw puts each on a quad that faces
// the eye and holds the sphere of its type; the fragment blends the three
// frames nearest the direction it is seen from, each moved by the depth it
// keeps (Ryan Brucks, shaderbits 2018), and writes the surface it finds
// where the leaves are.
#ifndef FOLIAGE_IMPOSTOR_SLANG
#define FOLIAGE_IMPOSTOR_SLANG
#include "native.slang"
#include "scene.slang"
#include "foliage_sway.slang"
#include <constants/plugins/foliage.slang>

// A type of foliage of a Foliage seen as an impostor: its frames and where
// its mesh gives way to them, which fades them in with the pattern of the
// batches (box_faded over the same box), and where they fade out.
struct Impostor_Row {
    float4 sphere;       // the centre of the frames in the space of the type, and their radius
    float4 low;          // xyz: the box of its mesh; w: from the eye, where its mesh starts to fade out
    float4 high;         // xyz; w: where its mesh is gone
    uint4 frames;        // the textures (texture_index) x: of color and coverage, y: of normal and depth, z: of roughness, metallic, occlusion and diffuse transmission; w: frames a side | pixels a side of a frame << 16
    float4 far;          // x: where the impostor starts to fade out, y: where it is gone (0: never); z: the sway of its type (foliage.sway_amount)
    float4 transmission; // rgb: the color of the light its leaves let through
};

// An instance, as a Batch_Instance holds it, relative to the anchor of the
// instances, and its row: the slot of its Foliage << 16 | its type.
struct Impostor_Instance {
    float3 position;
    uint rotation;
    uint2 scale;
    uint row;
    uint color; // its tint and wetness (render.batch_color)
};

struct Impostor_Params {
    float4 anchor; // xyz: where the positions of the instances are from, relative to the origin
    uint4 count;   // x: the instances of the buffer; of the cull, y: its phase, z: the levels of the depth pyramids, w: 1 the pyramid of this frame is there, 2 that of the frame before
};

// What the vertices of an instance give its fragments, in the space of its type.
struct Impostor_Varyings {
    float4 position : SV_Position;
    [[vk::location(0)]] float3 local : TEXCOORD0;                   // the point of the quad
    [[vk::location(1)]] nointerpolation float4 eye : TEXCOORD1;     // w 1: the eye; w 0: the direction a parallel view looks along
    [[vk::location(2)]] nointerpolation uint4 frames : TEXCOORD2;   // xyz: the three frames, x | y << 16; w: the row
    [[vk::location(3)]] nointerpolation float4 weights : TEXCOORD3; // xyz: of each frame; w: the level of the textures
    [[vk::location(4)]] nointerpolation float2 fades : TEXCOORD4;   // x: how much of it shows where its mesh fades out; y: how much of it fades out far
    [[vk::location(5)]] nointerpolation float4 world0 : TEXCOORD5;  // its transform
    [[vk::location(6)]] nointerpolation float4 world1 : TEXCOORD6;
    [[vk::location(7)]] nointerpolation float4 world2 : TEXCOORD7;
    [[vk::location(8)]] nointerpolation uint color : TEXCOORD8;     // its tint and wetness (render.batch_color)
    [[vk::location(9)]] nointerpolation float2 lean : TEXCOORD9;    // how it leans in the wind about where it stands (impostor_lean)
};

[[vk::binding(SLOT_PASS0, 0)]] StructuredBuffer<Impostor_Instance> impostor_instances : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS3, 0)]] StructuredBuffer<Impostor_Row> impostor_rows : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);
// The first row of each slot of a Foliage.
[[vk::binding(SLOT_PASS4, 0)]] StructuredBuffer<uint> impostor_bases : register(MIRAI_REGISTER(t, SLOT_PASS4), space0);
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Impostor_Params> impostor_params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);

uint impostor_row_index(uint row) { return impostor_bases[row >> 16u] + (row & 0xffffu); }

// Where an instance is drawn, and how much of it shows.
struct Impostor_Shape {
    float4 world[3];
    float4 inverse[3];
    float3 center; // of its sphere
    float radius;
    float appear;  // where its mesh fades out, by its distance or its size on the screen, as the mesh does
    float gone;    // where it fades out far
};

// A placement turned about its place so that its up leans by `lean`, radians
// along x and z of the world; by -lean, back to where it stands.
void impostor_lean(float2 lean, inout float4 world[3], inout float4 inverse[3]) {
    float angle = length(lean);
    if (!(angle > 1e-5)) return;
    float3 k = float3(lean.y, 0.0, -lean.x) / angle;
    float c = cos(angle), s = sin(angle), t = 1.0 - c;
    float3x3 r = float3x3(t * k.x * k.x + c, t * k.x * k.y - s * k.z, t * k.x * k.z + s * k.y,
                          t * k.x * k.y + s * k.z, t * k.y * k.y + c, t * k.y * k.z - s * k.x,
                          t * k.x * k.z - s * k.y, t * k.y * k.z + s * k.x, t * k.z * k.z + c);
    float3 a0 = world[0].xyz, a1 = world[1].xyz, a2 = world[2].xyz;
    world[0].xyz = r[0].x * a0 + r[0].y * a1 + r[0].z * a2;
    world[1].xyz = r[1].x * a0 + r[1].y * a1 + r[1].z * a2;
    world[2].xyz = r[2].x * a0 + r[2].y * a1 + r[2].z * a2;
    float3 place = float3(world[0].w, world[1].w, world[2].w);
    for (uint i = 0u; i < 3u; i++) {
        inverse[i].xyz = mul(r, inverse[i].xyz);
        inverse[i].w = -dot(inverse[i].xyz, place);
    }
}

// Where a point of an instance standing at pivot and leaned by `lean` rests.
float3 impostor_rest(float3 place, float3 pivot, float2 lean) {
    float4 world[3] = {float4(1.0, 0.0, 0.0, pivot.x), float4(0.0, 1.0, 0.0, pivot.y), float4(0.0, 0.0, 1.0, pivot.z)};
    float4 inverse[3] = world;
    impostor_lean(-lean, world, inverse);
    return transform_point(world, place - pivot);
}

// The shape of an instance; false where nothing of it is drawn: its mesh is
// whole there, or it is gone, or its type has no frames. It leans whole about
// where it stands by `lean`, as the top of its mesh leans in the wind there,
// for the cull and the draw alike.
bool impostor_shape(Impostor_Instance inst, Impostor_Row row, out Impostor_Shape s, out float2 lean) {
    lean = float2(0.0);
    batch_instance_placement(inst.position + impostor_params.anchor.xyz, inst.rotation, inst.scale, s.world, s.inverse);
    float3 low, high;
    box_transformed(s.world, row.low.xyz, row.high.xyz, low, high);
    s.appear = max(box_faded(low, high, row.low.w, row.high.w), box_small_faded(low, high));
    s.gone = box_faded(low, high, row.far.x, row.far.y);
    float3 pivot = float3(s.world[0].w, s.world[1].w, s.world[2].w);
    float fade = row.far.z > 0.0 ? foliage_wind_fade(pivot) : 0.0;
    if (fade > 0.0) {
        float4 wind = wind_at(frame.foliage_wind.wind, pivot);
        lean = foliage_wind_lean(wind.xyz, foliage_gust(wind.w, foliage_wave(pivot, frame.origin.xyz), frame.time.x), fade, row.far.z);
        impostor_lean(lean, s.world, s.inverse);
    }
    s.center = transform_point(s.world, row.sphere.xyz);
    float scale = max(max(length(float3(s.world[0].x, s.world[1].x, s.world[2].x)), length(float3(s.world[0].y, s.world[1].y, s.world[2].y))), length(float3(s.world[0].z, s.world[1].z, s.world[2].z)));
    s.radius = row.sphere.w * scale;
    return (row.frames.w & 0xffffu) >= 2u && s.appear > 0.0 && s.gone < 1.0;
}

// The frames, as render.impostor_unfold, impostor_fold and impostor_axes
// make them: the square of the grid, corner to corner from -1 to 1, folded on
// the upper hemisphere (y up).
float3 impostor_unfold(float2 e) {
    float2 p = float2(e.x + e.y, e.x - e.y) * 0.5;
    return normalize(float3(p.x, 1.0 - abs(p.x) - abs(p.y), p.y));
}
float2 impostor_fold(float3 d) {
    d.y = max(d.y, 0.0);
    float sum = abs(d.x) + d.y + abs(d.z);
    if (sum < 1e-12) return float2(0.0);
    float2 p = d.xz / sum;
    return float2(p.x + p.y, p.x - p.y);
}
float3 impostor_direction(uint n, uint2 at) {
    float steps = float(max(n, 2u) - 1u);
    return impostor_unfold(float2(at) / steps * 2.0 - 1.0);
}
void impostor_axes(float3 d, out float3 right, out float3 up) {
    float3 reference = abs(d.y) > 0.999 ? float3(0.0, 0.0, -1.0) : float3(0.0, 1.0, 0.0);
    right = normalize(cross(reference, d));
    up = cross(d, right);
}
#endif
