package terrain

import "base:runtime"
import "base:intrinsics"

// Sparse, stable addresses by tree index or page slot. A walk over what is held
// keeps index order, including when a rollback reached the blocks in another order.
@(private)
SLOT_COUNT :: 64
Slots :: struct($T:typeid) {
    count:int,
    blocks:[]^[SLOT_COUNT]T,
    held:[dynamic]int,
    failed:bool,
}

@(private)
slots_init :: proc(s:^Slots($T),count:int,a:runtime.Allocator) -> bool {
    s.count=count
    s.held=make([dynamic]int,a)
    error:runtime.Allocator_Error
    s.blocks,error=make([]^[SLOT_COUNT]T,(count+SLOT_COUNT-1)/SLOT_COUNT,a)
    return error==nil
}

@(private)
slots_free :: proc(s:^Slots($T)) {
    for b in s.held {free(s.blocks[b],s.held.allocator)}
    delete(s.blocks,s.held.allocator)
    delete(s.held)
    s^={}
}

@(private)
slots_hold :: proc(s:^Slots($T),i:int) -> bool {
    b:=i/SLOT_COUNT
    if s.blocks[b]!=nil {return true}
    block,error:=new([SLOT_COUNT]T,s.held.allocator)
    if error!=nil || append(&s.held,b)!=1 {
        if block!=nil {free(block,s.held.allocator)}
        s.failed=true
        return false
    }
    j:=len(s.held)-1
    for j>0 && s.held[j-1]>b {s.held[j]=s.held[j-1];j-=1}
    s.held[j]=b
    // A mesh job may already read another page of this slab.
    intrinsics.atomic_store(&s.blocks[b],block)
    return true
}

@(private)
slot_at :: #force_inline proc "contextless" (s:^Slots($T),i:$I) -> ^T {
    block:=s.blocks[int(i)/SLOT_COUNT]
    return block==nil?nil:&block[int(i)%SLOT_COUNT]
}

@(private)
slot_next :: proc "contextless" (s:^Slots($T),cursor:^int) -> (row:^T,index:int,ok:bool) {
    if cursor^/SLOT_COUNT>=len(s.held) {return}
    b:=s.held[cursor^/SLOT_COUNT]
    index=b*SLOT_COUNT+cursor^%SLOT_COUNT
    cursor^+=1
    if index>=s.count {return}
    return slot_at(s,index),index,true
}

@(private)
slots_copy :: proc(dst,src:^Slots($T),a:runtime.Allocator) -> bool {
    dst^={}
    if !slots_init(dst,src.count,a) {return false}
    for b in src.held {
        if !slots_hold(dst,b*SLOT_COUNT) {return false}
        dst.blocks[b]^=src.blocks[b]^
    }
    return true
}
