// The cull of a view (render/cull.odin): its items, the copies they hold, the
// draws of their levels and what the passes hand one another.
//   cull_items    an item a thread: those the view may show, as single copies
//                 or, of a batch of more than CULL_FEW, as chunks of CULL_GROUP.
//   cull_copies   a copy a thread: the copies shown, the level of each, and a
//                 pick of its draw; those the pyramid of the frame before
//                 hides go to the candidates.
//   cull_draws    a draw a thread: those with copies, one after the other in
//                 the arguments of their class, and where their lists start.
//   cull_lists    a pick a thread: its copy into the list of its draw.
//   cull_late     a candidate a thread: those the pyramid of this frame does
//                 not hide, whose picks take the same last two passes again.
// The maps of the lights (maps.slang) take one cull more, after the view:
// cull_map_items and cull_map_copies, whose picks say the target and the face
// each is drawn in, and the last two passes (MIRAI_CULL_MAPS). Of a copy of many
// triangles they draw the parts that meet the face (cull_map_parts).
#ifndef MIRAI_CULL_SLANG
#define MIRAI_CULL_SLANG
#include "pyramid.slang"
#include "detail.slang"
#include "copy.slang"
#include "maps.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

// items, draws: how many; capacity: of the copies, the picks and the
// candidates; chunks: of the list of chunks. late: the phase of the draws and
// of the lists. pyramid_levels: 0 while there is none to test against.
// probe: the instance whose cull is written down, plus one; 0: none. only: the
// instance the view draws alone, plus one; 0: every one.
// first_draw: of each class, where its arguments start, the draws of the early
// phase and then those of the late one.
struct Params_Block {
    uint items; uint draws; uint capacity; uint chunks;
    uint late; uint pyramid_levels; uint probe; uint only;
    uint4 first_draw[CLASSES / 4];
#ifdef MIRAI_CULL_MAPS
    // Of the maps (cull_map_copies.comp). sun: how many levels it has; around:
    // a bit for each face of what surrounds the eye that is drawn; rows and
    // groups: of the local lights (light_lists.slang).
    uint sun; uint around; uint rows; uint groups;
    float4 sun_right;      // the axes of the maps of the sun; w the metres of a texel of the finest level
    float4 sun_above;      // w the texels a side of a level
    float4 sun_toward;     // w the metres of depth either side of the middle of a level
    float4 sun_levels[8];  // of each, its middle along those axes
    float4 swept[6];       // the planes the shadow of what casts has to reach: those of the view it moves into
    float4 sky;            // the eye, and the metres about it what hides the sky is taken from
    float4 sky_detail;     // x the metres of a texel, y the texels an error may span, z the metres across below which nothing is
    float4 around_eye;     // and the metres about it
    float4 around_detail;  // x the metres of a texel a metre away, y the texels an error may span, z those below which nothing is, w the nearest
    uint copies; uint pad0; uint pad1; uint pad2; // the room of the copies; capacity: of the picks, the large ones and the lists
#endif
};
#ifdef MIRAI_CULL_MAPS
static const uint SUN_WHOLE = 4u; // the first level of the sun what surrounds the eye reads (around.comp): what casts on what is as far as it holds is nothing to the planes of the view
#endif
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
#ifdef MIRAI_CULL_MAPS
// A pick of a copy of many triangles: its draw of those of the targets, its
// face and, from PART_FACE_BITS on, which PARTS_LARGE of its parts, and how far
// from the eye of the face and along it what it draws tells, metres.
struct Large_Pick { uint copy; uint draw; uint shape; uint face; float2 range; };
#endif
uint class_first_draw(uint draw_class) { return params.first_draw[draw_class >> 2u][draw_class & 3u]; }

// The counts of the cull: CULL_* (render.Gpu_Cull_State).
[[vk::binding(SLOT_PASS0, 0)]] RWStructuredBuffer<uint> cull_state : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);

// What the cull does with the instance probed.
void probe_note(uint instance, uint bits) {
    if (params.probe == instance + 1u) InterlockedOr(cull_state[CULL_PROBE], bits);
}
void probe_drawn(uint instance, uint level) {
    if (params.probe != instance + 1u) return;
    InterlockedOr(cull_state[CULL_PROBE], CULL_PROBE_DRAWN);
    InterlockedMax(cull_state[CULL_PROBE_LEVEL], LEVELS_MAX - level);
}

// A place of its own for each lane that asks for one, of those the word
// `count` counts: the lanes of a wave add to it once.
uint count_place(uint count) {
    uint asked = WaveActiveCountBits(true), before = WavePrefixCountBits(true), first = 0u;
    if (WaveIsFirstLane()) InterlockedAdd(cull_state[count], asked, first);
    return WaveReadLaneFirst(first) + before;
}
// A place in a list that grows a dispatch of group_size threads: of the list whose count is the word `count`.
uint list_place(uint count, uint dispatch, uint group_size) {
    uint place = count_place(count);
    uint group = WaveActiveMax(place) / group_size;
    if (WaveIsFirstLane()) {
        InterlockedMax(cull_state[dispatch], min(group + 1u, CULL_DISPATCH_X));
        InterlockedMax(cull_state[dispatch + 1u], group / CULL_DISPATCH_X + 1u);
    }
    return place;
}
// The thread of a dispatch whose groups fill rows of CULL_DISPATCH_X.
uint dispatch_thread(uint3 group, uint3 local, uint group_size) { return (group.y * CULL_DISPATCH_X + group.x) * group_size + local.x; }

bool box_in_view(float3 low, float3 high) {
    for (int i = 0; i < 6; i++) {
        float4 plane = frame.frustum[i];
        float3 positive = lerp(low, high, step(float3(0.0), plane.xyz));
        if (dot(plane.xyz, positive) + plane.w < 0.0) return false;
    }
    return true;
}

// A copy of an item: where it is and the box of its chain there, as wide as
// what the vertex hook moves it.
struct Copy_Place {
    uint index;       // an instance index (scene_instance)
    uint row;         // of instances: its own, or that of its batch
    float4 world[3];
    float3 low;
    float3 high;
};
Copy_Place copy_place(Cull_Item item, Chain c, uint k) {
    Copy_Place p;
    bool batched = (item.flags & ITEM_BATCH) != 0u;
    p.index = item.base + k + (batched ? frame.instance_count : 0u);
    p.row = batched ? frame.instance_count + batch_of(p.index) : p.index;
    if (batched) {
        uint words = asuint(instances[p.row].world[0].x) + k * BATCH_WORDS;
        float3 at = asfloat(uint3(value_word(words), value_word(words + 1u), value_word(words + 2u))) + instances[p.row].world_inv[1].xyz;
        float4 basis[3] = instances[p.row].prev_world;
        if (basis[0].w != 0.0) {
            for (uint row = 0u; row < 3u; row++) p.world[row] = float4(basis[row].xyz, at[row]);
        } else {
            batch_instance_world(at, value_word(words + 3u), uint2(value_word(words + 4u), value_word(words + 5u)), p.world);
        }
    } else {
        p.world = instances[p.row].world;
    }
    if ((item.flags & ITEM_POSED) != 0u) {
        p.low = instances[p.row].bounds_min;
        p.high = instances[p.row].bounds_max.xyz;
        return p;
    }
    box_transformed(p.world, c.bounds_min, c.bounds_max, p.low, p.high);
    if (batched) {
        float reach = instances[p.row].world_inv[1].w;
        p.low -= reach;
        p.high += reach;
    }
    return p;
}

// A copy at a level, and how the vertex hook moves it.
Copy copy_make(Cull_Item item, Chain c, Copy_Place p, uint k, float level, out Copy_Moved hook) {
    bool batched = (item.flags & ITEM_BATCH) != 0u, posed = (item.flags & ITEM_POSED) != 0u;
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
    hook = (Copy_Moved)0;
#ifdef MIRAI_HOOK_VERTEX
    if (batched) {
        float3 pivot = float3(p.world[0].w, p.world[1].w, p.world[2].w);
        float4 given = instances[p.row].world_inv[0];
        hook.now = mirai_batch_instance(pivot, given, frame.time.x);
        hook.before = mirai_batch_instance(pivot, given, frame.time.y);
        hook.pivot = float4(pivot, 0.0);
        if (any(hook.now != 0.0) || any(hook.before != 0.0)) copy.shape |= COPY_SWAYED;
    }
#endif
    return copy;
}

// What an instance of the scene that moved covers in the frame before: what
// moves is not hidden by where it was.
void box_before(uint index, inout float3 low, inout float3 high) {
    float4 from[3] = instances[index].prev_world, world[3] = instances[index].world;
    if (all(from[0] == world[0]) && all(from[1] == world[1]) && all(from[2] == world[2])) return;
    float4 inverse[3] = instances[index].world_inv;
    float4 back[3];
    [ForceUnroll] for (int row = 0; row < 3; row++) {
        float4 p = from[row];
        back[row] = p.x * inverse[0] + p.y * inverse[1] + p.z * inverse[2] + float4(0.0, 0.0, 0.0, p.w);
    }
    float3 before_low, before_high;
    box_transformed(back, low, high, before_low, before_high);
    low = before_low;
    high = before_high;
}
#endif
