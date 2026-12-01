#include "native.slang"
// The parts of the large picks of the maps (cull_map_copies.comp) that meet
// their face, a thread PARTS_LARGE parts of a pick at most: those one after the
// other are a draw, of a list of one.
#define MIRAI_CULL_MAPS
#include "cull.slang"

[[vk::binding(SLOT_PASS1, 0)]] StructuredBuffer<Cull_Draw> draws : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] StructuredBuffer<Large_Pick> larges : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS3, 0)]] RWStructuredBuffer<Listed> lists : register(MIRAI_REGISTER(u, SLOT_PASS3), space0);
[[vk::binding(SLOT_PASS4, 0)]] RWStructuredBuffer<uint> arguments : register(MIRAI_REGISTER(u, SLOT_PASS4), space0);
[[vk::binding(SLOT_PASS5, 0)]] StructuredBuffer<Map_Face> faces : register(MIRAI_REGISTER(t, SLOT_PASS5), space0);

#ifdef MIRAI_HOOK_VERTEX
[[vk::binding(SLOT_PASS8, 0)]] StructuredBuffer<Copy_Moved> moved : register(MIRAI_REGISTER(t, SLOT_PASS8), space0);
#endif

static const uint PART_INDICES = 3u * PART_TRIANGLES;
static const uint PART_HOLE = 1u; // parts a draw takes that meet nothing, rather than two draws
static float4 planes[12];         // in the unit space of the copy: what is behind one is out
static uint plane_count;
static float moves; // metres the vertex hook moves what the copy draws at most

void plane_add(Copy c, float3 n, float d) {
    planes[plane_count++] = float4(c.world[0].xyz * n.x + c.world[1].xyz * n.y + c.world[2].xyz * n.z, d + moves * length(n) + n.x * c.world[0].w + n.y * c.world[1].w + n.z * c.world[2].w);
}

bool part_meets(float4 plane, float3 center, float3 half_size) { return dot(plane.xyz, center) + plane.w + dot(abs(plane.xyz), half_size) >= 0.0; }

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 local : SV_GroupThreadID) {
    uint at = dispatch_thread(group, local, CULL_GROUP);
    if (at >= min(cull_state[CULL_LARGES], params.capacity)) return;
    Large_Pick large = larges[at];
    uint target = large.draw / params.draws, face = large.face & ((1u << PART_FACE_BITS) - 1u);
    Cull_Draw d = draws[large.draw % params.draws];
    Level l = levels[d.level];
    Copy c = copies[large.copy];
    Map_Face f = faces[face];
    plane_count = 0u;
    moves = 0.0;
#ifdef MIRAI_HOOK_VERTEX
    // As far as it moves the corners of the copy now, and somewhat more.
    if (copy_swayed(c)) {
        Copy_Moved hook = moved[large.copy];
        for (uint k = 0u; k < 8u; k++) {
            float3 corner = transform_point(c.world, float3(float(k & 1u), float(k >> 1u & 1u), float(k >> 2u)));
            moves = max(moves, length(copy_hooked(hook, corner, float4(1.0)) - corner));
        }
        moves = min(1.25 * moves, instances[frame.instance_count + batch_of(copy_index(c))].world_inv[1].w);
    }
#endif
    for (uint side = 0u; side < 4u; side++) {
        float4 row = (side < 2u ? f.x : f.y) * ((side & 1u) != 0u ? -1.0 : 1.0);
        plane_add(c, f.w.xyz + row.xyz, f.w.w + row.w - dot(f.w.xyz + row.xyz, f.eye.xyz));
    }
    plane_add(c, f.w.xyz, f.w.w - dot(f.w.xyz, f.eye.xyz));
    if (large.range.y < 1e29) plane_add(c, -f.w.xyz, large.range.y + dot(f.w.xyz, f.eye.xyz));
    uint own = plane_count;
    if (face < params.sun) {
        for (uint i = 0u; i < 6u; i++) plane_add(c, params.swept[i].xyz, params.swept[i].w);
    }
    float scale = transform_scale(c.world);
    uint first = d.first / PART_INDICES + (large.face >> PART_FACE_BITS) * PARTS_LARGE;
    uint last = min(first + PARTS_LARGE, (d.first + d.index_count - 1u) / PART_INDICES + 1u);
    uint begin = INVALID, end = 0u, place = INVALID;
    for (uint k = first; k < last; k++) {
        uint words = l.parts + k * PART_WORDS;
        uint a = vertex_words[words], b = vertex_words[words + 1u], e = vertex_words[words + 2u];
        float3 low = float3(float(a & 0xffffu), float(a >> 16u), float(b & 0xffffu)) / 65535.0;
        float3 high = float3(float(b >> 16u), float(e & 0xffffu), float(e >> 16u)) / 65535.0;
        float3 center = (low + high) * 0.5, half_size = (high - low) * 0.5;
        float3 at = transform_point(c.world, center);
        float reach = scale * length(half_size) + moves;
        bool meets = length(at - f.eye.xyz) - reach < large.range.x;
        for (uint i = 0u; i < own && meets; i++) meets = part_meets(planes[i], center, half_size);
        bool seen = meets;
        for (uint i = own; i < plane_count && seen; i++) seen = part_meets(planes[i], center, half_size);
        // As sun_holds of map_holds.slang.
        float3 to = at - params.around_eye.xyz;
        meets = seen || (meets && face >= SUN_WHOLE && face < params.sun && abs(dot(to, params.sun_right.xyz)) <= params.around_eye.w + reach && abs(dot(to, params.sun_above.xyz)) <= params.around_eye.w + reach);
        if (meets) {
            if (begin == INVALID) begin = k;
            end = k + 1u;
        }
        if (begin == INVALID || (k + 1u < last && (meets || k - end < PART_HOLE))) continue;
        if (place == INVALID) {
            InterlockedAdd(cull_state[CULL_LISTED], 1u, place);
            if (place >= params.capacity) return;
            Listed entry;
            entry.copy = large.copy;
            entry.word = l.word;
            entry.shape = large.shape;
            entry.triangle = face;
            lists[place] = entry;
        }
        uint slot;
        InterlockedAdd(arguments[(MAP_TARGETS + target) * CLASSES + d.draw_class], 1u, slot);
        if (slot < PART_DRAWS) {
            uint start = max(begin * PART_INDICES, d.first), stop = min(end * PART_INDICES, d.first + d.index_count);
            uint word = MAP_ARGUMENTS + (MAP_TARGETS * params.draws + (target * CLASS_POSED + d.draw_class) * PART_DRAWS + slot) * DRAW_WORDS;
            arguments[word] = stop - start;
            arguments[word + 1u] = 1u;
            arguments[word + 2u] = l.first_index + start;
            arguments[word + 3u] = 0u;
            arguments[word + 4u] = place;
            InterlockedAdd(cull_state[CULL_STATS], 1u);
            InterlockedAdd(cull_state[CULL_STATS + 2u], (stop - start) / 3u);
        }
        begin = INVALID;
    }
}
