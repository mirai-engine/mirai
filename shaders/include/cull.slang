// The cull of a view (render/cull.odin): its items, the copies they hold, the
// draws of their levels and what the passes hand one another.
//   cull_items    an item a thread: those the view may show, as a single copy
//                 or as chunks of CULL_GROUP copies of a batch.
//   cull_copies   a copy a thread: the copies shown, the level of each, and a
//                 pick of its draw; those the pyramid of the frame before
//                 hides go to the candidates.
//   cull_draws    a draw a thread: those with copies, one after the other in
//                 the arguments of their class, and where their lists start.
//   cull_lists    a pick a thread: its copy into the list of its draw.
//   cull_late     a candidate a thread: those the pyramid of this frame does
//                 not hide, whose picks take the same last two passes again.
#ifndef MIRAI_CULL_SLANG
#define MIRAI_CULL_SLANG
#include "pyramid.slang"
#include "detail.slang"
#include "copy.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

// The copies of an instance (one) or of a batch, of one slot of one chain (render.Gpu_Cull_Item).
struct Cull_Item {
    uint base;      // the instance, or the slot of the first instance of the batch
    uint count;     // of copies; 0: no item
    uint chain;
    uint draw;      // of its finest level; those of the others follow
    uint material;  // the row of its slot
    uint flags;     // ITEM_*
    uint pad0;
    uint pad1;
};
// A run of triangles of a level drawn by one class of pipeline (render.Gpu_Cull_Draw).
struct Cull_Draw {
    uint level;       // row of levels
    uint first;       // of the indices of the level
    uint index_count;
    uint draw_class;  // CLASS_*
};

// items, draws: how many; capacity: of the copies, the picks and the
// candidates; chunks: of the list of chunks. late: the phase of the draws and
// of the lists. pyramid_levels: 0 while there is none to test against.
// first_draw: of each class, where its arguments start, the draws of the early
// phase and then those of the late one.
struct Params_Block {
    uint items; uint draws; uint capacity; uint chunks;
    uint late; uint pyramid_levels; uint pad0; uint pad1;
    uint4 first_draw[CLASSES / 4];
};
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
uint class_first_draw(uint draw_class) { return params.first_draw[draw_class >> 2u][draw_class & 3u]; }

// The counts of the cull: CULL_* (render.Gpu_Cull_State).
[[vk::binding(SLOT_PASS0, 0)]] RWStructuredBuffer<uint> cull_state : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);

// A place in a list that grows a dispatch of group_size threads: of the list whose count is the word `count`.
uint list_place(uint count, uint dispatch, uint group_size) {
    uint place;
    InterlockedAdd(cull_state[count], 1u, place);
    uint group = place / group_size;
    InterlockedMax(cull_state[dispatch], min(group + 1u, CULL_DISPATCH_X));
    InterlockedMax(cull_state[dispatch + 1u], group / CULL_DISPATCH_X + 1u);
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
    uint index;
    Instance inst;
    float3 low;
    float3 high;
};
Copy_Place copy_place(Cull_Item item, Chain c, uint k) {
    Copy_Place p;
    p.index = item.base + k;
    p.inst = scene_instance(p.index);
    if ((item.flags & ITEM_POSED) != 0u) {
        p.low = p.inst.bounds_min;
        p.high = p.inst.bounds_max.xyz;
        return p;
    }
    box_transformed(p.inst.world, c.bounds_min, c.bounds_max, p.low, p.high);
    if ((item.flags & ITEM_BATCH) != 0u) {
        float reach = batch_reach(batch_row(batch_of(p.index)));
        p.low -= reach;
        p.high += reach;
    }
    return p;
}

// What an instance that moved covers in the frame before: what moves is not
// hidden by where it was.
void box_before(Instance inst, inout float3 low, inout float3 high) {
    if (all(inst.prev_world[0] == inst.world[0]) && all(inst.prev_world[1] == inst.world[1]) && all(inst.prev_world[2] == inst.world[2])) return;
    float4 back[3];
    [ForceUnroll] for (int row = 0; row < 3; row++) {
        float4 p = inst.prev_world[row];
        back[row] = p.x * inst.world_inv[0] + p.y * inst.world_inv[1] + p.z * inst.world_inv[2] + float4(0.0, 0.0, 0.0, p.w);
    }
    float3 before_low, before_high;
    box_transformed(back, low, high, before_low, before_high);
    low = before_low;
    high = before_high;
}
#endif
