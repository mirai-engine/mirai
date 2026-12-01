#include "native.slang"
// Poses a level of a chain of a skinned mesh, a thread a vertex. A vertex at
// rest is that of its level with what the morph targets add at their weights;
// the palette takes it where it is now and where it was in the frame before,
// as Posed_Vertex. On its way to the next level it goes towards where the
// vertex of the level that has its next place is posed.
#define VERTICES_WRITABLE
#define MIRAI_POSED_STORE
#include "scene.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1
struct Skin_Joint { float4 current[3]; float4 previous[3]; };
// level: its row; output, previous: where its vertices go, words of vertex_words
// (previous INVALID: nowhere); morph_step: of the positions of the morph deltas;
// morph: its way to the next level; next: 1, `nexts` says which vertex of its
// level each goes towards; 2, the vertices stay as the level has them.
struct Params_Block { uint chain; uint level; uint output; uint previous; uint morph_count; float morph_step; float morph; uint next; };
struct Morph_Range { uint first; uint count; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
// Of each vertex of the mesh by its number (asset.Skin_Vertex): eight joints in four words, eight weights of 255ths in two.
[[vk::binding(SLOT_PASS0, 0)]] StructuredBuffer<uint> influences : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] StructuredBuffer<Skin_Joint> joints : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
// Of each vertex of the mesh by its number.
[[vk::binding(SLOT_PASS2, 0)]] StructuredBuffer<Morph_Range> morph_ranges : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
// Five words a delta (render.Morph_Delta): its target; its position, then its normal, as six
// int16 two to a word, low first; its tangent as three signed 10-bit fields from bit 0.
[[vk::binding(SLOT_PASS3, 0)]] StructuredBuffer<uint> morph_deltas : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);
// Of each target, its weight now and in the frame before.
[[vk::binding(SLOT_PASS4, 0)]] StructuredBuffer<float2> morph_weights : register(MIRAI_REGISTER(t, SLOT_PASS4), space0);

// Of each vertex of the mesh by its number, the vertex of its level at its next place, two to a word.
[[vk::binding(SLOT_PASS5, 0)]] StructuredBuffer<uint> nexts : register(MIRAI_REGISTER(t, SLOT_PASS5), space0);

struct Posed { float3 now; float3 before; float3 normal; float4 tangent; };

Posed pose_of(Chain c, Level l, uint vertex) {
    uint skin = (l.first_number + vertex) * SKIN_WORDS;
    float4 rows[3] = { float4(0.0), float4(0.0), float4(0.0) };
    float4 old_rows[3] = { float4(0.0), float4(0.0), float4(0.0) };
    uint packed_weights[2] = { influences[skin + 4u], influences[skin + 5u] };
    for (uint i = 0u; i < 8u; ++i) {
        float weight = float((packed_weights[i >> 2u] >> ((i & 3u) * 8u)) & 255u) / 255.0;
        if (weight == 0.0) continue;
        uint id = (influences[skin + (i >> 1u)] >> ((i & 1u) * 16u)) & 65535u;
        Skin_Joint joint = joints[id];
        for (uint row = 0u; row < 3u; ++row) {
            rows[row] += joint.current[row] * weight;
            old_rows[row] += joint.previous[row] * weight;
        }
    }
    float3 position = c.corner + place_unit(l.word, vertex, 0.0) * c.span;
    float3 old_position = position;
    float3 n;
    float4 tangent;
    level_frame(c, l, vertex, 0.0, n, tangent);
    // The targets move the bind shape: the skin poses what they made of it.
    if (params.morph_count > 0u) {
        float3 rest = n;
        Morph_Range range = morph_ranges[l.first_number + vertex];
        float3 t = tangent.xyz;
        for (uint d = 0u; d < range.count; ++d) {
            uint at = (range.first + d) * 5u;
            uint w1 = morph_deltas[at + 1u], w2 = morph_deltas[at + 2u], w3 = morph_deltas[at + 3u], w4 = morph_deltas[at + 4u];
            float2 weight = morph_weights[morph_deltas[at]];
            float3 moved = float3(asint(uint3(w1 << 16u, w1, w2 << 16u)) >> 16) * params.morph_step;
            float3 normal = float3(asint(uint3(w2, w3 << 16u, w3)) >> 16) * (2.0 / 32767.0);
            float3 turned = float3(asint(uint3(w4 << 22u, w4 << 12u, w4 << 2u)) >> 22) * (2.0 / 511.0);
            position += moved * weight.x;
            n += normal * weight.x;
            t += turned * weight.x;
            old_position += moved * weight.y;
        }
        n = dot(n, n) > 1e-20 ? normalize(n) : rest;
        t -= n * dot(n, t);
        if (dot(t, t) > 1e-20) tangent.xyz = normalize(t);
    }
    float3 cof0 = cross(rows[1].xyz, rows[2].xyz);
    float3 cof1 = cross(rows[2].xyz, rows[0].xyz);
    float3 cof2 = cross(rows[0].xyz, rows[1].xyz);
    float determinant = dot(rows[0].xyz, cof0);
    float3 normal = float3(dot(cof0, n), dot(cof1, n), dot(cof2, n));
    if (dot(normal, normal) > 1e-20) n = normalize(normal) * (determinant < 0.0 ? -1.0 : 1.0);
    // The tangent is a direction along the surface: it goes with the rows, and
    // a reflection turns the side its bitangent is on.
    float3 t = float3(dot(rows[0].xyz, tangent.xyz), dot(rows[1].xyz, tangent.xyz), dot(rows[2].xyz, tangent.xyz));
    Posed p;
    p.now = transform_point(rows, position);
    p.before = transform_point(old_rows, old_position);
    p.normal = n;
    p.tangent = float4(dot(t, t) > 1e-20 ? normalize(t) : tangent.xyz, determinant < 0.0 ? -tangent.w : tangent.w);
    return p;
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 thread : SV_DispatchThreadID) {
    Chain c = chains[params.chain];
    Level l = levels[params.level];
    uint vertex = thread.x;
    if (vertex >= l.vertex_count) return;
    if (params.next == 2u) {
        Mesh_Point rest = level_point(c, l, vertex, params.morph, INVALID);
        Posed_Vertex at;
        at.position = rest.position;
        at.normal = packSnorm2x16(oct_encode(rest.normal));
        at.tangent = pack_tangent(rest.tangent.xyz, rest.tangent.w);
        posed_store(params.output, vertex, at);
        if (params.previous != INVALID) posed_store(params.previous, vertex, at);
        return;
    }
    Posed p = pose_of(c, l, vertex);
    if (params.morph > 0.0 && params.next != 0u) {
        uint number = l.first_number + vertex;
        uint next = (nexts[number >> 1u] >> ((number & 1u) * 16u)) & 0xffffu;
        if (next != 0xffffu && next != vertex) {
            Posed q = pose_of(c, l, next);
            p.now = lerp(p.now, q.now, params.morph);
            p.before = lerp(p.before, q.before, params.morph);
            float3 n = lerp(p.normal, q.normal, params.morph);
            if (dot(n, n) > 1e-20) p.normal = normalize(n);
        }
    }
    Posed_Vertex now, before;
    now.position = p.now;
    now.normal = packSnorm2x16(oct_encode(p.normal));
    now.tangent = pack_tangent(p.tangent.xyz, p.tangent.w);
    before = now;
    before.position = p.before;
    posed_store(params.output, vertex, now);
    posed_store(params.previous, vertex, before);
}
