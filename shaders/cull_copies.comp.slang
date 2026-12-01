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
    bool batched = (item.flags & ITEM_BATCH) != 0u, posed = (item.flags & ITEM_POSED) != 0u;
    float3 center = (p.low + p.high) * 0.5;
    float radius = length(p.high - p.low) * 0.5;
    float last = float(c.level_count - 1u);
    float level = detail_level(c, view_detail(), center, radius, transform_scale(p.world), (item.flags & ITEM_MASKED) != 0u);
    if (batched) {
        // A copy of a batch goes through its levels to nothing as it nears the distance it is gone at.
        float2 fades = instances[p.row].world[1].yz;
        if (fades.y > 0.0) {
            float start = min(fades.x, fades.y);
            float distance = length(frame.detail_eye.xyz - clamp(frame.detail_eye.xyz, p.low, p.high));
            level = lerp(level, last, saturate((distance - start) / max(fades.y - start, 1e-4)));
        }
    }
    if (level >= last) return;
    if (posed) {
        level = float(min(meshes[instance_mesh(instances[p.row])].posed_level, c.level_count - 2u));
    } else {
        uint asked = uint(level);
        if (asked < wanted[item.chain]) InterlockedMin(wanted[item.chain], asked);
        level = max(level, c.detail);
        if (level >= last) return;
    }
    uint at = count_place(CULL_COPIES);
    if (at >= params.capacity) return;
    Level l = levels[c.first_level + uint(level)];
    uint block = instances[p.row].material_values, flags = instances[p.row].meta.w;
    float3 tint = block != 0u ? material_values_color(block, INSTANCE_TINT_WORD) : float3(1.0);
    float wet = instances[p.row].wet;
    if (batched) {
        uint colors = asuint(instances[p.row].world_inv[2].x);
        if (colors != 0u) {
            uint color = value_word(colors - 1u + k);
            tint *= float3(float(color & 255u), float((color >> 8u) & 255u), float((color >> 16u) & 255u)) / 255.0;
            wet = float(color >> 24u) / 255.0;
        }
    }
    uint program = materials[item.material].shared.program_id, layers = materials[item.material].shared.layers;
    Copy copy;
    if (posed) copy.world = p.world;
    else chain_world(c, p.world, copy.world);
    copy.instance = p.index | (transform_mirrored(p.world) ? COPY_MIRRORED : 0u);
    copy.material = item.material;
    copy.chain = item.chain;
    copy.shape = shape_pack(level, posed) | uint(saturate(wet) * 127.0 + 0.5) << COPY_WET_SHIFT;
    copy.uv = c.uv;
    copy.places = posed ? chain_posed_words(meshes[instance_mesh(instances[p.row])], c, flags).x : l.word;
    copy.attributes = level_attributes(l);
    copy.colors = (c.flags & CHAIN_FLAG_COLORS) != 0u ? level_colors(c, l) : INVALID;
    copy.tint = pack_rgb9e5(tint);
    copy.emission = block != 0u ? pack_rgb9e5(material_values_color(block, INSTANCE_EMISSION_WORD)) : 0u;
    copy.given = material_given(block, item.material);
    copy.uv1 = (c.flags & CHAIN_FLAG_UV1) != 0u && (program != 0u || (materials[item.material].shared.two_sided & MATERIAL_UV1) != 0u) ? level_uv1s(c, l) : INVALID;
    copy.pad0 = 0u;
    uint own_colors = instances[p.row].color_count;
    // Its colors are data of a program, or multiply what its row shows.
    if (((c.flags & CHAIN_FLAG_COLORS) != 0u || own_colors != 0u) && (program != 0u || (flags & INSTANCE_FLAG_UNIFORM_COLOR) == 0u)) copy.shape |= COPY_COLORED;
    if ((c.flags & CHAIN_FLAG_WIDE) != 0u) copy.shape |= COPY_WIDE;
    bool rich = posed || (c.flags & CHAIN_FLAG_SURFACE) != 0u || (layers & ~MATERIAL_LAYERS_PLAIN) != 0u || own_colors != 0u || material_given_shared(copy.given);
    if (!batched) {
        float4 from[3] = instances[p.row].prev_world;
        rich = rich || any(from[0] != p.world[0]) || any(from[1] != p.world[1]) || any(from[2] != p.world[2]);
    }
    if (rich) copy.shape |= COPY_RICH;
#ifdef MIRAI_HOOK_VERTEX
    Copy_Moved hook = (Copy_Moved)0;
    if (batched) {
        float3 pivot = float3(p.world[0].w, p.world[1].w, p.world[2].w);
        float4 given = instances[p.row].world_inv[0];
        hook.now = mirai_batch_instance(pivot, given, frame.time.x);
        hook.before = mirai_batch_instance(pivot, given, frame.time.y);
        hook.pivot = float4(pivot, 0.0);
        if (any(hook.now != 0.0) || any(hook.before != 0.0)) {
            moved[at] = hook;
            copy.shape |= COPY_SWAYED;
        }
    }
#endif
    copies[at] = copy;
    uint2 pick = uint2(at, item.draw + shape_level(copy.shape));
    if (params.pyramid_levels != 0u) {
        float3 low = p.low, high = p.high;
        if (!batched) box_before(p.row, low, high);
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
