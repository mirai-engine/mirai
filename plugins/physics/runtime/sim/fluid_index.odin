package mirai_physics

import "core:mem"
import math "mirai:std/math"
import "mirai:std/spatial"

// The fluids by where they are, so what asks a place looks only at those near it: those with a box in a tree,
// and apart those without end, as a sea, which every place looks at. Derived from the fluids, outside the
// snapshots: its order depends on how the world got to its state, so whoever walks it decides by the slot.
@(private)
Fluid_Index :: struct {
    tree:spatial.Dynamic_Tree, // user: the slot
    proxies:[]i32,             // of each slot: its leaf, FLUID_OPEN or FLUID_OUT
    open:[]i32,                // the slots without a box
    open_count:int,
}

@(private) FLUID_OUT :: i32(-1)  // a slot not in use
@(private) FLUID_OPEN :: i32(-2) // a fluid without a box in the tree
@(private) FLUID_BOXED :: 1e6    // m: a fluid that reaches farther from the origin of the world has no box

@(private)
fluid_index_make :: proc(capacity:int,a:mem.Allocator) -> (index:Fluid_Index,ok:bool) {
    proxies,proxies_error:=make([]i32,capacity,a)
    open,open_error:=make([]i32,capacity,a)
    index.proxies,index.open=proxies,open
    if proxies_error!=nil || open_error!=nil || !spatial.dynamic_tree_init(&index.tree,{proxy_capacity=max(capacity,1),allocator=a}) {
        fluid_index_free(&index,a)
        return
    }
    for &proxy in index.proxies {proxy=FLUID_OUT}
    return index,true
}

@(private)
fluid_index_free :: proc(index:^Fluid_Index,a:mem.Allocator) {
    delete(index.proxies,a)
    delete(index.open,a)
    if index.tree.nodes!=nil {spatial.dynamic_tree_destroy(&index.tree)}
    index^={}
}

// The box of a fluid in the tree: its own with a margin for what the exact test of each shape rounds, the axis
// of a round (of length 1 within a thousandth) among it. False for one without end.
@(private)
fluid_index_box :: proc "contextless" (f:^Fluid) -> (box:Aabb,ok:bool) {
    long,far:f32
    for axis in 0..<3 {
        long=max(long,f.bounds.max[axis]-f.bounds.min[axis])
        far=max(far,abs(f.bounds.min[axis]),abs(f.bounds.max[axis]))
    }
    if f.shape==.Plane || !(far<=FLUID_BOXED) {return}
    return math.aabb_expand(f.bounds,1e-3+0.05*long+1e-5*far),true
}

// Takes slot `slot` to where its fluid is now, or out when none uses it. Without an index does nothing.
@(private)
fluid_index_put :: proc(w:^World,slot:i32) {
    index:=&w.step.fluid_index
    if index.proxies==nil {return}
    f:=&w.fluids[slot]
    was:=index.proxies[slot]
    now:=FLUID_OUT
    if slot<w.fluid_high && f.generation&1==1 {
        now=FLUID_OPEN
        if box,boxed:=fluid_index_box(f);boxed {
            if was>=0 {
                if spatial.dynamic_tree_aabb(&index.tree,was)!=box {spatial.dynamic_tree_move(&index.tree,was,box)}
                return
            }
            if proxy,ok:=spatial.dynamic_tree_insert(&index.tree,box,u64(slot));ok {now=proxy}
        }
    }
    if was>=0 {spatial.dynamic_tree_remove(&index.tree,was)}
    index.proxies[slot]=now
    if (was==FLUID_OPEN)==(now==FLUID_OPEN) {return}
    if now==FLUID_OPEN {
        index.open[index.open_count]=slot
        index.open_count+=1
        return
    }
    for &open in index.open[:index.open_count] {
        if open!=slot {continue}
        index.open_count-=1
        open=index.open[index.open_count]
        break
    }
}

// The live fluids and dry volumes that a box may meet, some that it does not among them, in no order.
@(private)
Fluid_Walk :: struct {
    slots:[]i32, // nil: every slot
    next,count:int,
    query:spatial.Tree_Query,
}

@(private)
fluid_walk :: proc(w:^World,box:Aabb) -> Fluid_Walk {
    index:=&w.step.fluid_index
    // A world only kept has no index.
    if index.proxies==nil {return {count=int(w.fluid_high)}}
    return {slots=index.open,count=index.open_count,query=spatial.dynamic_tree_query(&index.tree,box)}
}

// Those whose column may hold a point.
@(private)
fluid_walk_column :: proc(w:^World,p:Vec3) -> Fluid_Walk {
    return fluid_walk(w,{{p.x,-max(f32),p.z},{p.x,max(f32),p.z}})
}

@(private)
fluid_walk_next :: proc(w:^World,walk:^Fluid_Walk) -> (slot:i32,ok:bool) #no_bounds_check {
    for walk.next<walk.count {
        slot=walk.slots==nil?i32(walk.next):walk.slots[walk.next]
        walk.next+=1
        if w.fluids[slot].generation&1==1 {return slot,true}
    }
    if walk.query.nodes==nil {return -1,false}
    user:u64
    _,user,ok=spatial.tree_query_next(&walk.query)
    return i32(user),ok
}

// Keeps a slot of a walk among the first len(kept) by number, in order: those a pass over every slot would
// take. Returns how many it holds.
@(private)
slots_keep :: proc "contextless" (kept:[]$T,count:int,item:T) -> int {
    slot_number :: #force_inline proc "contextless" (item:$T) -> i32 {
        when T==i32 {return item} else {return item.slot}
    }
    at,held:=count,count
    if count<len(kept) {held+=1} else {
        at-=1
        if slot_number(kept[at])<slot_number(item) {return count}
    }
    for at>0 && slot_number(kept[at-1])>slot_number(item) {
        kept[at]=kept[at-1]
        at-=1
    }
    kept[at]=item
    return held
}
