#include "native.slang"
// The copies of the items a view may show (cull.slang): each in its planes
// whose level is not its last goes to the copies, with its place and level, and
// to the picks of the draw of that level; with a pyramid of the frame before,
// one it hides goes to the candidates instead. Of each chain, the finest level
// a copy asks for, whether it is there or not, is kept in `wanted`.
// chunks: a group takes CULL_GROUP copies of a batch; without it, a copy of an
// item a thread.
//! variant chunks MIRAI_CULL_CHUNKS=1
#define COPIES_WRITABLE
#include "cull.slang"

[[vk::binding(SLOT_PASS1, 0)]] StructuredBuffer<Cull_Item> items : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
#ifdef MIRAI_CULL_CHUNKS
[[vk::binding(SLOT_PASS2, 0)]] StructuredBuffer<uint2> chunks : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
#else
[[vk::binding(SLOT_PASS2, 0)]] StructuredBuffer<uint> singles : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
#endif
[[vk::binding(SLOT_PASS3, 0)]] RWStructuredBuffer<uint2> picks : register(MIRAI_REGISTER(u, SLOT_PASS3), space0);      // a copy, and its draw
[[vk::binding(SLOT_PASS4, 0)]] RWStructuredBuffer<uint2> candidates : register(MIRAI_REGISTER(u, SLOT_PASS4), space0);
[[vk::binding(SLOT_PASS5, 0)]] RWStructuredBuffer<uint> draw_counts : register(MIRAI_REGISTER(u, SLOT_PASS5), space0); // of each draw, its picks
[[vk::binding(SLOT_PASS6, 0)]] RWStructuredBuffer<uint> wanted : register(MIRAI_REGISTER(u, SLOT_PASS6), space0);
[[vk::binding(SLOT_PASS7, 0)]] Texture2D<float4> pyramid : register(MIRAI_REGISTER(t, SLOT_PASS7), space0);
#ifdef MIRAI_HOOK_VERTEX
[[vk::binding(SLOT_PASS8, 0)]] RWStructuredBuffer<Copy_Moved> moved : register(MIRAI_REGISTER(u, SLOT_PASS8), space0);
#endif

void take_copy(Cull_Item item, uint k) {
    Chain c = chains[item.chain];
    Copy_Place p = copy_place(item, c, k);
    if (!box_in_view(p.low, p.high)) return;
    float3 center = (p.low + p.high) * 0.5;
    float radius = length(p.high - p.low) * 0.5;
    Detail detail = view_detail();
    float last = float(c.level_count - 1u);
    float level = detail_level(c, detail, center, radius, transform_scale(p.inst.world), (item.flags & ITEM_MASKED) != 0u);
    bool posed = (item.flags & ITEM_POSED) != 0u;
    if ((item.flags & ITEM_BATCH) != 0u) {
        // A copy of a batch goes through its levels to nothing as it nears the distance it is gone at.
        Instance row = batch_row(batch_of(p.index));
        float cull = batch_cull(row);
        if (cull > 0.0) {
            float start = min(batch_fade(row), cull);
            float distance = length(frame.detail_eye.xyz - clamp(frame.detail_eye.xyz, p.low, p.high));
            level = lerp(level, last, saturate((distance - start) / max(cull - start, 1e-4)));
        }
    }
    if (level >= last) return;
    if (posed) {
        level = float(min(meshes[instance_mesh(p.inst)].posed_level, c.level_count - 2u));
    } else {
        uint asked = uint(level);
        if (asked < wanted[item.chain]) InterlockedMin(wanted[item.chain], asked);
        level = max(level, c.detail);
        if (level >= last) return;
    }
    uint at;
    InterlockedAdd(cull_state[CULL_COPIES], 1u, at);
    if (at >= params.capacity) return;
    Copy copy;
    if (posed) copy.world = p.inst.world;
    else chain_world(c, p.inst.world, copy.world);
    copy.instance = p.index | (instance_mirrored(p.inst) ? COPY_MIRRORED : 0u);
    copy.material = item.material;
    copy.chain = item.chain;
    copy.shape = shape_pack(level, posed);
    copies[at] = copy;
#ifdef MIRAI_HOOK_VERTEX
    Copy_Moved hook;
    hook.now = float4(0.0);
    hook.before = float4(0.0);
    if ((item.flags & ITEM_BATCH) != 0u) {
        float3 pivot = float3(p.inst.world[0].w, p.inst.world[1].w, p.inst.world[2].w);
        float4 given = batch_vertex(batch_row(batch_of(p.index)));
        hook.now = mirai_batch_instance(pivot, given, frame.time.x);
        hook.before = mirai_batch_instance(pivot, given, frame.time.y);
    }
    moved[at] = hook;
#endif
    uint2 pick = uint2(at, item.draw + shape_level(copy.shape));
    if (params.pyramid_levels != 0u) {
        float3 low = p.low, high = p.high;
        box_before(p.inst, low, high);
        if (pyramid_hides(pyramid, params.pyramid_levels, low, high, frame.prev_view_proj, frame.prev_eye.xyz)) {
            candidates[list_place(CULL_CANDIDATES, CULL_CANDIDATE_DISPATCH, CULL_GROUP)] = pick;
            return;
        }
    }
    probe_drawn(p.index, shape_level(copy.shape));
    picks[list_place(CULL_PICKS, CULL_PICK_DISPATCH, CULL_GROUP)] = pick;
    InterlockedAdd(draw_counts[pick.y], 1u);
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 local : SV_GroupThreadID) {
#ifdef MIRAI_CULL_CHUNKS
    uint at = dispatch_thread(group, uint3(0u), 1u);
    if (at >= min(cull_state[CULL_CHUNKS], params.chunks)) return;
    uint2 chunk = chunks[at];
    Cull_Item item = items[chunk.x];
    uint k = chunk.y + local.x;
    if (k >= min(item.count, batch_count(batch_row(batch_of(frame.instance_count + item.base))))) return;
    take_copy(item, k);
#else
    uint at = dispatch_thread(group, local, CULL_GROUP);
    if (at >= cull_state[CULL_SINGLES]) return;
    take_copy(items[singles[at]], 0u);
#endif
}
