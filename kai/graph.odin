package kai

import "base:runtime"
import "core:slice"
import "mirai:store"

// The graph of commits as dense arrays, derived from the commits and extended
// as new ones become visible: a commit is indexed after its parents, so an
// index is a topological order. The generation of a commit is one more than
// its parents' highest; a walk toward the roots stops below the generation it
// looks for.

Graph_Index :: struct {
    revisions:[dynamic]Revision,
    parent_ranges:[dynamic][2]u32, // first and count into parents
    parents:[dynamic]u32,
    generation:[dynamic]u32,
    commit_id:[dynamic]Commit_Id,
    trees:[dynamic]store.Hash,
    lookup:map[Revision]u32,
}

graph_init :: proc(g:^Graph_Index,allocator:=context.allocator) {
    g.revisions=make([dynamic]Revision,allocator)
    g.parent_ranges=make([dynamic][2]u32,allocator)
    g.parents=make([dynamic]u32,allocator)
    g.generation=make([dynamic]u32,allocator)
    g.commit_id=make([dynamic]Commit_Id,allocator)
    g.trees=make([dynamic]store.Hash,allocator)
    g.lookup=make(map[Revision]u32,allocator)
}

graph_destroy :: proc(g:^Graph_Index) {
    delete(g.revisions)
    delete(g.parent_ranges)
    delete(g.parents)
    delete(g.generation)
    delete(g.commit_id)
    delete(g.trees)
    delete(g.lookup)
    g^={}
}

// Indexes the commits heads reach that it does not hold yet.
graph_extend :: proc(g:^Graph_Index,s:^store.Store,heads:[]Revision) -> Error {
    Pending :: struct {revision:Revision,expanded:bool}
    stack:=make([dynamic]Pending,context.temp_allocator)
    for h in heads {
        if h in g.lookup {continue}
        if _,e:=append(&stack,Pending{h,false});e!=nil {return .Out_Of_Memory}
    }
    for len(stack)>0 {
        top:=stack[len(stack)-1]
        if top.revision in g.lookup {
            pop(&stack)
            continue
        }
        c:=commit_get(s,top.revision,context.temp_allocator) or_return
        if !top.expanded {
            stack[len(stack)-1].expanded=true
            missing:=false
            for p in c.parents {
                if p in g.lookup {continue}
                if _,e:=append(&stack,Pending{p,false});e!=nil {return .Out_Of_Memory}
                missing=true
            }
            if missing {continue}
        }
        pop(&stack)
        generation:u32=1
        first:=u32(len(g.parents))
        for p in c.parents {
            index,found:=g.lookup[p]
            if !found {return .Corrupt} // a cycle: a parent not indexed after its own walk
            generation=max(generation,g.generation[index]+1)
            if _,e:=append(&g.parents,index);e!=nil {return .Out_Of_Memory}
        }
        index:=u32(len(g.revisions))
        _,e1:=append(&g.revisions,top.revision)
        _,e2:=append(&g.parent_ranges,[2]u32{first,u32(len(c.parents))})
        _,e3:=append(&g.generation,generation)
        _,e4:=append(&g.commit_id,c.id)
        _,e5:=append(&g.trees,c.tree)
        if e1!=nil || e2!=nil || e3!=nil || e4!=nil || e5!=nil {return .Out_Of_Memory}
        if _,e:=map_insert(&g.lookup,top.revision,index);e!=nil {return .Out_Of_Memory}
    }
    return .None
}

graph_parents :: proc(g:^Graph_Index,index:u32) -> []u32 {
    r:=g.parent_ranges[index]
    return g.parents[r[0]:][:r[1]]
}

// Whether a is b or one of its ancestors; both must be indexed.
graph_is_ancestor :: proc(g:^Graph_Index,a,b:Revision) -> bool {
    return graph_reaches(g,{b},a)
}

// Whether a is one of tips or an ancestor of one, in one walk; a tip that is
// not indexed reaches nothing.
graph_reaches :: proc(g:^Graph_Index,tips:[]Revision,a:Revision) -> bool {
    ia,fa:=g.lookup[a]
    if !fa {return false}
    floor:=g.generation[ia]
    seen,e:=make([]bool,len(g.revisions),context.temp_allocator)
    if e!=nil {return false}
    stack:=make([dynamic]u32,context.temp_allocator)
    for tip in tips {
        ib,fb:=g.lookup[tip]
        if !fb {continue}
        if ib==ia {return true}
        if g.generation[ib]<=floor || seen[ib] {continue}
        seen[ib]=true
        if _,e:=append(&stack,ib);e!=nil {return false}
    }
    for len(stack)>0 {
        n:=pop(&stack)
        for p in graph_parents(g,n) {
            if p==ia {return true}
            if g.generation[p]<=floor || seen[p] {continue}
            seen[p]=true
            if _,e:=append(&stack,p);e!=nil {return false}
        }
    }
    return false
}

// Marks in marked, a flag for each commit g holds, what tips reach that is not
// marked yet; found, when given, gets each of those.
graph_mark :: proc(g:^Graph_Index,tips:[]Revision,marked:[]bool,found:^[dynamic]Revision=nil) -> Error {
    stack:=make([dynamic]u32,context.temp_allocator)
    for tip in tips {
        index,held:=g.lookup[tip]
        if !held || marked[index] {continue}
        marked[index]=true
        if _,e:=append(&stack,index);e!=nil {return .Out_Of_Memory}
    }
    for len(stack)>0 {
        n:=pop(&stack)
        if found!=nil {
            if _,e:=append(found,g.revisions[n]);e!=nil {return .Out_Of_Memory}
        }
        for p in graph_parents(g,n) {
            if marked[p] {continue}
            marked[p]=true
            if _,e:=append(&stack,p);e!=nil {return .Out_Of_Memory}
        }
    }
    return .None
}

// Whether each commit h reaches is kept, a flag for each commit g holds, or has
// a later version that is: one of its id written after it.
graph_replaced :: proc(g:^Graph_Index,s:^store.Store,h:Revision,kept:[]bool) -> bool {
    marked:=slice.clone(kept,context.temp_allocator)
    rest:=make([dynamic]Revision,context.temp_allocator)
    if graph_mark(g,{h},marked,&rest)!=.None {return false}
    written:=make(map[Commit_Id]i64,context.temp_allocator)
    for r in rest {
        c,e:=commit_get(s,r,context.temp_allocator)
        if e!=.None {return false}
        written[c.id]=max(written[c.id],c.written)
    }
    for id,i in g.commit_id {
        if !kept[i] {continue}
        at:=written[id] or_continue
        c,e:=commit_get(s,g.revisions[i],context.temp_allocator)
        if e==.None && c.written>at {delete_key(&written,id)}
    }
    return len(written)==0
}

// Of tips, where branches stand, those main took in as it moved from old to
// new: new reaches them and old did not. None when main was made (old zero).
graph_taken :: proc(g:^Graph_Index,s:^store.Store,old,new:Revision,tips:[]Revision) -> (taken:[]bool,error:Error) {
    made:runtime.Allocator_Error
    if taken,made=make([]bool,len(tips),context.temp_allocator);made!=nil {return nil,.Out_Of_Memory}
    if old=={} || new=={} || old==new {return}
    graph_extend(g,s,{old,new}) or_return
    graph_extend(g,s,tips) or_return
    held,holds:=make([]bool,len(g.revisions),context.temp_allocator),make([]bool,len(g.revisions),context.temp_allocator)
    graph_mark(g,{old},held) or_return
    graph_mark(g,{new},holds) or_return
    for tip,i in tips {
        at:=g.lookup[tip]
        taken[i]=holds[at] && !held[at]
    }
    return
}

// The best common ancestors of a and b: those no other common ancestor
// descends from, found walking down by generation from both.
graph_merge_bases :: proc(g:^Graph_Index,a,b:Revision,out:^[dynamic]Revision) -> Error {
    clear(out)
    ia,fa:=g.lookup[a]
    ib,fb:=g.lookup[b]
    if !fa || !fb {return .Missing}
    if ia==ib {
        if _,e:=append(out,a);e!=nil {return .Out_Of_Memory}
        return .None
    }
    LEFT :: u8(1)
    RIGHT :: u8(2)
    STALE :: u8(4)
    flags,made:=make([]u8,len(g.revisions),context.temp_allocator)
    if made!=nil {return .Out_Of_Memory}
    heap:=make([dynamic]u32,context.temp_allocator)
    less :: proc(g:^Graph_Index,x,y:u32) -> bool {return g.generation[x]>g.generation[y] || (g.generation[x]==g.generation[y] && x>y)}
    push :: proc(g:^Graph_Index,heap:^[dynamic]u32,n:u32) -> runtime.Allocator_Error {
        append(heap,n) or_return
        k:=len(heap)-1
        for k>0 {
            parent:=(k-1)/2
            if !less(g,heap[k],heap[parent]) {break}
            heap[k],heap[parent]=heap[parent],heap[k]
            k=parent
        }
        return nil
    }
    take :: proc(g:^Graph_Index,heap:^[dynamic]u32) -> u32 {
        top:=heap[0]
        heap[0]=heap[len(heap)-1]
        pop(heap)
        k:=0
        for {
            l,r,best:=2*k+1,2*k+2,k
            if l<len(heap) && less(g,heap[l],heap[best]) {best=l}
            if r<len(heap) && less(g,heap[r],heap[best]) {best=r}
            if best==k {break}
            heap[k],heap[best]=heap[best],heap[k]
            k=best
        }
        return top
    }
    flags[ia]=LEFT
    flags[ib]=RIGHT
    if push(g,&heap,ia)!=nil || push(g,&heap,ib)!=nil {return .Out_Of_Memory}
    found:=make([dynamic]u32,context.temp_allocator)
    for len(heap)>0 {
        // Stop once every node left is stale.
        live:=false
        for n in heap {if flags[n]&STALE==0 {live=true;break}}
        if !live {break}
        n:=take(g,&heap)
        f:=flags[n]
        if f&(LEFT|RIGHT)==LEFT|RIGHT && f&STALE==0 {
            if !slice_has(found[:],n) {
                if _,e:=append(&found,n);e!=nil {return .Out_Of_Memory}
            }
            f|=STALE
        }
        for p in graph_parents(g,n) {
            old:=flags[p]
            if old|f==old {continue}
            flags[p]=old|f
            if push(g,&heap,p)!=nil {return .Out_Of_Memory}
        }
    }
    // A base another base descends from is not a best one.
    for n in found {
        redundant:=false
        for m in found {
            if m!=n && graph_is_ancestor(g,g.revisions[n],g.revisions[m]) {redundant=true;break}
        }
        if redundant {continue}
        if _,e:=append(out,g.revisions[n]);e!=nil {return .Out_Of_Memory}
    }
    return .None
}

@(private)
slice_has :: proc "contextless" (list:[]u32,value:u32) -> bool {
    for v in list {if v==value {return true}}
    return false
}
