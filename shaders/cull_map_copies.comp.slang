#include "native.slang"
// The copies of the items the maps of the lights may hold (cull.slang): each
// goes to the copies once, and to a pick of the draw of its level for each
// face that holds it, as coarse as the texels of the face let. A copy what
// surrounds the eye shows is resolved as the view resolves its own, so it goes
// to the copies again at its level there.
// chunks: a group takes CULL_GROUP copies of a batch; without it, a thread a
// copy of an item, or of a batch of few.
//! variant chunks MIRAI_CULL_CHUNKS=1
#define MIRAI_CULL_MAPS
#define COPIES_WRITABLE
#include "map_holds.slang"

[[vk::binding(SLOT_PASS1, 0)]] StructuredBuffer<Cull_Item> items : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
#ifdef MIRAI_CULL_CHUNKS
[[vk::binding(SLOT_PASS2, 0)]] StructuredBuffer<uint3> chunks : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
#else
[[vk::binding(SLOT_PASS2, 0)]] StructuredBuffer<uint2> singles : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
#endif
[[vk::binding(SLOT_PASS3, 0)]] RWStructuredBuffer<uint4> picks : register(MIRAI_REGISTER(u, SLOT_PASS3), space0);      // a copy, its draw of those of the targets, its shape and its face
[[vk::binding(SLOT_PASS4, 0)]] RWStructuredBuffer<uint> draw_counts : register(MIRAI_REGISTER(u, SLOT_PASS4), space0); // of each draw of each target, its picks
[[vk::binding(SLOT_PASS5, 0)]] StructuredBuffer<Map_Face> faces : register(MIRAI_REGISTER(t, SLOT_PASS5), space0);
[[vk::binding(SLOT_PASS6, 0)]] StructuredBuffer<Cull_Draw> draws : register(MIRAI_REGISTER(t, SLOT_PASS6), space0);
[[vk::binding(SLOT_PASS7, 0)]] RWStructuredBuffer<Large_Pick> larges : register(MIRAI_REGISTER(u, SLOT_PASS7), space0);
#ifdef MIRAI_HOOK_VERTEX
[[vk::binding(SLOT_PASS8, 0)]] RWStructuredBuffer<Copy_Moved> moved : register(MIRAI_REGISTER(u, SLOT_PASS8), space0);
#endif

// Texels of a face the error of a copy may span in it: no more than a lookup
// moves off its surface, or the copy would shade itself where the view draws
// it finer; more of cards, which are no surface of their own, by the mean of how
// far each is from the one that stands for it.
static const float MAP_ERROR = 2.0;
static const float MAP_ERROR_CARDS = 4.0;
static const float EYE_ABOUT = 8.0; // metres about the eye what surrounds it is taken to be
static const float LIGHT_KEEP = 1.0; // texels across the smallest caster of a face of a local light

// The way through the levels of a chain as the error let grows: of one level, its error, and that of the next.
struct Level_Walk { uint level; float here; float next; };
float walk_error(Chain c, uint level, uint last, float gone) { return level < last ? level_error(levels[c.first_level + level], true) : gone; }
// The level of a copy whose error may span `let` metres of its mesh; gone: the error of nothing.
float walk_to(inout Level_Walk w, Chain c, float let, float gone) {
    uint last = c.level_count - 1u;
    if (gone <= let) return float(last);
    while (w.level + 1u < last && w.next <= let) {
        w.level++;
        w.here = w.next;
        w.next = walk_error(c, w.level + 1u, last, gone);
    }
    float next = w.level + 1u < last ? w.next : gone;
    return float(w.level) + saturate((let - w.here) / max(next - w.here, 1e-9));
}
Level_Walk walk_begin(Chain c) {
    Level_Walk w;
    w.level = 0u;
    w.here = 0.0;
    w.next = walk_error(c, 1u, c.level_count - 1u, 0.0);
    return w;
}

void pick(uint copy, uint target, Cull_Item item, Chain c, float level, bool posed, uint face, float2 range) {
    uint shape = shape_pack(level, posed), at = shape_level(shape);
    uint id = target * params.draws + item.draw + at;
    if (!posed && target < MAP_TARGET_AROUND && levels[c.first_level + at].parts != 0u) {
        Cull_Draw d = draws[item.draw + at];
        if (d.index_count == 0u) return;
        uint parts = (d.first + d.index_count - 1u) / (3u * PART_TRIANGLES) + 1u - d.first / (3u * PART_TRIANGLES);
        for (uint first = 0u; first < parts; first += PARTS_LARGE) {
            uint large = list_place(CULL_LARGES, CULL_LARGE_DISPATCH, CULL_GROUP);
            if (large >= params.capacity) return;
            Large_Pick p;
            p.copy = copy;
            p.draw = id;
            p.shape = shape;
            p.face = face | (first / PARTS_LARGE) << PART_FACE_BITS;
            p.range = range;
            larges[large] = p;
        }
        return;
    }
    uint place = list_place(CULL_PICKS, CULL_PICK_DISPATCH, CULL_GROUP);
    if (place >= params.capacity) return;
    picks[place] = uint4(copy, id, shape, face);
    InterlockedAdd(draw_counts[id], 1u);
}

// The first word of a copy of its own at a level, INVALID without room for it.
uint copy_put(Cull_Item item, Chain c, Copy_Place p, uint k, float level) {
    uint at = count_place(CULL_COPIES);
    if (at >= params.copies) return INVALID;
    Copy_Moved hook;
    Copy copy = copy_make(item, c, p, k, level, hook);
#ifdef MIRAI_HOOK_VERTEX
    if (copy_swayed(copy)) moved[at] = hook;
#endif
    copies[at] = copy;
    return at;
}

void take_copy(Cull_Item item, uint which, uint held) {
    Chain c = chains[item.chain];
    Copy_Place p = copy_place(item, c, which);
    float across = length(p.high - p.low);
    held &= map_holds(p.low, p.high, across, (item.flags & ITEM_SHADOW) != 0u, instances[p.row].meta.x, instances[p.row].meta.w);
    if (held == 0u) return;
    bool batched = (item.flags & ITEM_BATCH) != 0u, posed = (item.flags & ITEM_POSED) != 0u, masked = (item.flags & ITEM_MASKED) != 0u;
    float3 center = (p.low + p.high) * 0.5;
    float radius = across * 0.5, scale = max(transform_scale(p.world), 1e-9);
    uint last = c.level_count - 1u;
    float posed_level = posed ? float(min(meshes[instance_mesh(instances[p.row])].posed_level, c.level_count - 2u)) : 0.0;
    // What of its way to nothing a copy of a batch is on as it nears the distance it is gone at.
    float faded = 0.0;
    if (batched) {
        float2 fades = instances[p.row].world[1].yz;
        if (fades.y > 0.0) {
            float start = min(fades.x, fades.y);
            faded = saturate((length(frame.detail_eye.xyz - clamp(frame.detail_eye.xyz, p.low, p.high)) - start) / max(fades.y - start, 1e-4));
        }
        if (faded >= 1.0) return;
    }
    Detail view = view_detail();
    float seen = detail_level(c, view, center, radius, scale, masked);
    float error = levels[c.first_level + 1u].spread > 0.0 ? MAP_ERROR_CARDS : MAP_ERROR;
    uint casts = held & (MAP_HELD_AROUND - 1u);
    if (casts != 0u) {
        uint copy = INVALID;
        Level_Walk w = walk_begin(c);
        for (uint k = 0u; k < params.sun; k++) {
            if ((held >> k & 1u) == 0u) continue;
            float texel = params.sun_right.w * float(1u << k);
            float keep = k < SUN_AROUND ? SUN_KEEP.x : SUN_KEEP.y;
            // The error of nothing: as large as that a level may have where the copy is as small as the least.
            float level = walk_to(w, c, error * texel / scale, error * 2.0 * radius / (keep * scale));
            // No finer than the view draws it; from SUN_AROUND on, the same wherever the eye is.
            if (k < SUN_AROUND) level = max(level, seen);
            level = lerp(level, float(last), faded);
            if (posed) level = posed_level;
            level = max(level, posed ? 0.0 : c.detail);
            if (level >= float(last)) continue;
            if (copy == INVALID) copy = copy_put(item, c, p, which, level);
            if (copy == INVALID) return;
            pick(copy, 0u, item, c, level, posed, k, float2(1e30));
        }
        if ((held & MAP_HELD_SKY) != 0u) {
            Level_Walk s = walk_begin(c);
            float let = params.sky_detail.y * (error / MAP_ERROR) * params.sky_detail.x;
            float level = walk_to(s, c, let / scale, let * 2.0 * radius / (params.sky_detail.z * scale));
            level = max(lerp(level, float(last), faded), c.detail);
            if (posed) level = posed_level;
            if (level < float(last)) {
                if (copy == INVALID) copy = copy_put(item, c, p, which, level);
                if (copy == INVALID) return;
                for (uint turn = 0u; turn < SKY_TURNS; turn++) pick(copy, 0u, item, c, level, posed, SUN_LEVELS + turn, float2(1e30));
            }
        }
        if ((held & MAP_HELD_LIGHTS) != 0u) {
            for (uint g = 0u; g < params.groups; g++) {
                float4 sphere = light_group_sphere(g);
                float3 to_group = clamp(sphere.xyz, p.low, p.high) - sphere.xyz;
                if (dot(to_group, to_group) >= sphere.w * sphere.w) continue;
                uint end = min((g + 1u) * LIGHT_GROUP, params.rows);
                for (uint r = g * LIGHT_GROUP; r < end; r++) {
                    uint mask = light_words[LIGHT_WORDS_ROWS + r * LIGHT_ROW_WORDS + 26u];
                    if (mask == 0u) continue;
                    float4 reach = light_row_sphere(r), cluster = light_row_cluster(r);
                    // What is past where every place takes its cluster shades nothing of it.
                    if (cluster.w > 0.0) reach.w = min(reach.w, cluster.w + length(cluster.xyz - reach.xyz));
                    float3 to = clamp(reach.xyz, p.low, p.high) - reach.xyz;
                    float near = length(to);
                    if (near >= reach.w) continue;
                    uint face = light_words[LIGHT_WORDS_ROWS + r * LIGHT_ROW_WORDS + 25u];
                    bool one = (mask & LIGHT_ONE_FACE) != 0u;
                    float3 eye = params.sky.xyz - reach.xyz;
                    for (uint bits = one ? 1u : mask; bits != 0u; bits &= bits - 1u, face++) {
                        // How far along the face what it shades is: what the view shows of it, and what is about the eye, which shows in what surrounds it.
                        uint id = one ? 0u : firstbitlow(bits);
                        float far = asfloat(light_words[light_far_at(r, id)]);
                        if (length(eye) < reach.w) far = max(far, one ? length(eye) + EYE_ABOUT : light_face_reach(id, eye - EYE_ABOUT, eye + EYE_ABOUT));
                        far = min(far, reach.w);
                        if (far <= near) continue;
                        Map_Face f = faces[face];
                        // The box against the pyramid of the face.
                        float3 half_size = (p.high - p.low) * 0.5, from = center - f.eye.xyz;
                        bool out_of = false;
                        for (uint side = 0u; side < 4u; side++) {
                            float3 plane = f.w.xyz + (side < 2u ? f.x.xyz : f.y.xyz) * ((side & 1u) != 0u ? -1.0 : 1.0);
                            out_of = out_of || dot(plane, from) + dot(abs(plane), half_size) < 0.0;
                        }
                        if (out_of) continue;
                        float along = dot(f.w.xyz, from) - dot(abs(f.w.xyz), half_size);
                        if (along >= far) continue;
                        // The metres of a texel where the box is nearest along the face: f.eye.w of one a metre away.
                        float texel = f.eye.w * max(along, f.z.w);
                        Level_Walk l = walk_begin(c);
                        float level = walk_to(l, c, error * texel / scale, error * 2.0 * radius / (LIGHT_KEEP * scale));
                        level = lerp(max(level, seen), float(last), faded);
                        if (posed) level = posed_level;
                        level = max(level, posed ? 0.0 : c.detail);
                        if (level >= float(last)) continue;
                        if (copy == INVALID) copy = copy_put(item, c, p, which, level);
                        if (copy == INVALID) return;
                        pick(copy, 1u, item, c, level, posed, face, float2(reach.w, far));
                    }
                }
            }
        }
    }
    if (held >= MAP_HELD_AROUND) {
        Detail d;
        d.eye = float4(params.around_eye.xyz, params.around_detail.w);
        d.footprint = float2(0.0, params.around_detail.x);
        d.axis = float3(0.0);
        d.error = params.around_detail.y * (error / MAP_ERROR);
        d.least = params.around_detail.z;
        float level = posed ? posed_level : max(lerp(detail_level(c, d, center, radius, scale, true), float(last), faded), c.detail);
        if (level < float(last)) {
            uint copy = copy_put(item, c, p, which, level);
            if (copy == INVALID) return;
            for (uint face = 0u; face < 2u; face++) {
                if ((held & (MAP_HELD_AROUND << face)) != 0u) pick(copy, MAP_TARGET_AROUND + face, item, c, level, posed, 0u, float2(1e30));
            }
        }
    }
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 local : SV_GroupThreadID) {
#ifdef MIRAI_CULL_CHUNKS
    uint at = dispatch_thread(group, uint3(0u), 1u);
    if (at >= min(cull_state[CULL_CHUNKS], params.chunks)) return;
    uint3 chunk = chunks[at];
    Cull_Item item = items[chunk.x];
    uint k = chunk.y + local.x;
    if (k >= min(item.count, batch_count(batch_row(batch_of(frame.instance_count + item.base))))) return;
    take_copy(item, k, chunk.z);
#else
    uint at = dispatch_thread(group, local, CULL_GROUP);
    if (at >= cull_state[CULL_SINGLES]) return;
    uint2 single = singles[at];
    take_copy(items[single.x & ((1u << CULL_SINGLE_COPY) - 1u)], single.x >> CULL_SINGLE_COPY, single.y);
#endif
}
