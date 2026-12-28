package mirai_physics

import "base:intrinsics"
import "core:mem"

// Who holds what a hull, a mesh, a heightfield or a volume keeps behind its pointers, once another does besides the
// one that made it: a world copied from another, a world given a mesh built outside it. None of them
// writes it, and the last to let go frees it. Atomic, because two worlds can let go in two threads; the
// first hold of a geometry is taken where no other thread reaches it. It comes, as the geometry, from
// the allocator that made it, which has to outlive every holder: that of the application or the heap,
// never that of a world kept apart for a while.
Geometry_Share :: struct {
    holders:i32,
    allocator:mem.Allocator,
}

// One more holder of a geometry made with allocator. False without memory to count them.
@(private)
share_hold :: proc(share:^^Geometry_Share,allocator:mem.Allocator) -> bool {
    if share^==nil {
        made,error:=new(Geometry_Share,allocator)
        if error!=nil {return false}
        made^={holders=1,allocator=allocator}
        share^=made
    }
    intrinsics.atomic_add(&share^.holders,1)
    return true
}

// A holder lets go: whether it was the last, which frees the geometry with the allocator that made it;
// allocator is that for a geometry never shared.
@(private)
share_release :: proc(share:^^Geometry_Share,allocator:mem.Allocator) -> (made_with:mem.Allocator,last:bool) {
    held:=share^
    share^=nil
    if held==nil {return allocator,true}
    if intrinsics.atomic_sub(&held.holders,1)!=1 {return {},false}
    made_with=held.allocator
    free(held,made_with)
    return made_with,true
}

// Whether only one holds the geometry: it can write it.
@(private)
share_alone :: #force_inline proc "contextless" (share:^Geometry_Share) -> bool {
    return share==nil || intrinsics.atomic_load(&share.holders)==1
}
