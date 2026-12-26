package spatial

import "core:mem"
import "mirai:std/base"
import math "mirai:std/math"

NULL_NODE :: i32(-1)
// Subtrees an iterator can leave pending, one per level of the path it is on. A tree is not
// height-bounded (nested boxes chain), so below this depth the iterator stops pushing and walks
// through the parent links instead: no height overflows the stack or loses a leaf.
TREE_STACK_CAPACITY :: 64

// Leaf: child1==NULL_NODE and height 0. Free: height -1 and parent links the free list.
Tree_Node :: struct {aabb:Aabb, user:u64, parent:i32, child1,child2:i32, height:i32}
#assert(size_of(Tree_Node)==48&&offset_of(Tree_Node,user)==24&&offset_of(Tree_Node,parent)==32&&offset_of(Tree_Node,height)==44)

Tree_Stats :: struct {insert_failures:u64}
Dynamic_Tree_Desc :: struct {proxy_capacity:int, margin:f32, allocator:mem.Allocator}
// nodes[:node_high] with root, free_list, node_high, proxy_count and placed is the entire state.
// node_high counts the node slots ever used; placed, the leaves inserted or moved since the tree was built
// whole by dynamic_tree_rebuild. stamps: of the nodes by chunk (base.chunk_stamp), with the
// revision that dynamic_tree_copy moves.
Dynamic_Tree :: struct {nodes:[]Tree_Node, root,free_list,node_high,proxy_count,placed:i32, margin:f32, allocator:mem.Allocator, stats:Tree_Stats, stamps:[]u64, revision:u64}

dynamic_tree_init :: proc(tree:^Dynamic_Tree, desc:Dynamic_Tree_Desc) -> bool {
    tree^={}
    if desc.proxy_capacity<=0||desc.proxy_capacity>int(max(i32))/2 {return false}
    allocator:=desc.allocator.procedure!=nil?desc.allocator:context.allocator
    count:=2*desc.proxy_capacity-1
    nodes,error:=mem.make_aligned([]Tree_Node,count,64,allocator)
    if error!=nil||len(nodes)!=count {return false}
    stamps,stamps_error:=make([]u64,base.chunks_of(count),allocator)
    if stamps_error!=nil {
        delete(nodes,allocator)
        return false
    }
    tree^={nodes=nodes,root=NULL_NODE,free_list=NULL_NODE,margin=max(desc.margin,0),allocator=allocator,stamps=stamps,revision=1}
    return true
}
// Gives the tree room for proxy_capacity proxies when it has less: its nodes stay where they are in it.
// False without memory, the tree as it was.
dynamic_tree_reserve :: proc(tree:^Dynamic_Tree, proxy_capacity:int) -> bool {
    if proxy_capacity<=0||proxy_capacity>int(max(i32))/2 {return false}
    count,had:=2*proxy_capacity-1,len(tree.nodes)
    if count<=had {return true}
    nodes,error:=mem.make_aligned([]Tree_Node,count,64,tree.allocator)
    if error!=nil||len(nodes)!=count {return false}
    stamps,stamps_error:=make([]u64,base.chunks_of(count),tree.allocator)
    if stamps_error!=nil {
        delete(nodes,tree.allocator)
        return false
    }
    copy(nodes,tree.nodes);copy(stamps,tree.stamps)
    // The chunk the nodes ended in held some of its slots only: a copy takes it whole.
    if had%base.CHUNK!=0 {stamps[had>>base.CHUNK_BITS]=0}
    delete(tree.nodes,tree.allocator);delete(tree.stamps,tree.allocator)
    tree.nodes,tree.stamps=nodes,stamps
    return true
}
dynamic_tree_destroy :: proc(tree:^Dynamic_Tree) {
    delete(tree.nodes,tree.allocator)
    delete(tree.stamps,tree.allocator)
    tree^={}
}
dynamic_tree_clear :: proc(tree:^Dynamic_Tree) {
    tree.root=NULL_NODE;tree.free_list=NULL_NODE;tree.node_high=0;tree.proxy_count=0;tree.placed=0
}

@(private) node_alloc :: proc(tree:^Dynamic_Tree) -> i32 {
    index:=tree.free_list
    if index!=NULL_NODE {tree.free_list=tree.nodes[index].parent} else {index=tree.node_high;tree.node_high+=1}
    return index
}
@(private) node_written :: #force_inline proc "contextless" (tree:^Dynamic_Tree, index:i32) {base.chunk_stamp(tree.stamps,int(index),tree.revision)}
@(private) node_free :: proc(tree:^Dynamic_Tree, index:i32) {
    node_written(tree,index)
    tree.nodes[index].height=-1
    tree.nodes[index].parent=tree.free_list
    tree.free_list=index
}
@(private) node_children :: #force_inline proc "contextless" (node:^Tree_Node) -> ^[2]i32 {return (^[2]i32)(&node.child1)}
@(private) node_child_replace :: proc "contextless" (node:^Tree_Node, from,to:i32) {
    if node.child1==from {node.child1=to} else {node.child2=to}
}

// The node to pair a new leaf with: a greedy descent by surface area. Pairing with a node costs the
// area of the union plus what its ancestors grow; a child is entered only while the least it could
// cost still beats the best pairing found.
@(private) sibling_find :: proc(nodes:[]Tree_Node, root:i32, box:Aabb) -> i32 #no_bounds_check {
    box_area:=aabb_area(box)
    index:=root
    area:=aabb_area(nodes[root].aabb)
    direct:=aabb_area(math.aabb_merge(nodes[root].aabb,box))
    inherited:=f32(0)
    best,best_cost:=root,direct
    for nodes[index].child1!=NULL_NODE {
        if cost:=direct+inherited;cost<best_cost {best=index;best_cost=cost}
        inherited+=direct-area
        children:=node_children(&nodes[index])^
        child_area,child_direct,lower:[2]f32
        internal:[2]bool
        for child,i in children {
            child_box:=nodes[child].aabb
            child_direct[i]=aabb_area(math.aabb_merge(child_box,box))
            if nodes[child].child1==NULL_NODE {
                lower[i]=max(f32)
                if cost:=child_direct[i]+inherited;cost<best_cost {best=child;best_cost=cost}
            } else {
                internal[i]=true
                child_area[i]=aabb_area(child_box)
                lower[i]=inherited+child_direct[i]+fmin(box_area-child_area[i],0)
            }
        }
        if !internal[0]&&!internal[1] {break}
        if best_cost<=lower[0]&&best_cost<=lower[1] {break}
        if lower[0]==lower[1]&&internal[0]&&internal[1] {
            // Both children hold the box at the same cost: prefer the nearer one.
            center:=aabb_center(box)
            for child,i in children {
                d:=aabb_center(nodes[child].aabb)-center
                lower[i]=d.x*d.x+d.y*d.y+d.z*d.z
            }
        }
        next:=internal[0]&&(lower[0]<lower[1]||!internal[1])?0:1
        index=children[next];area=child_area[next];direct=child_direct[next]
    }
    return best
}

// Swaps a child of the node with a grandchild from its other side when that shrinks the internal
// child that receives it. The node keeps its box: it bounds the same leaves.
@(private) node_rotate :: proc(tree:^Dynamic_Tree, index:i32) -> (rotated:bool) #no_bounds_check {
    nodes:=tree.nodes
    node:=&nodes[index]
    if node.height<2 {return false}
    children:=node_children(node)
    best_gain:=f32(0)
    best_side,best_up:=-1,0
    for side in 0..<2 {
        pivot:=&nodes[children[1-side]]
        if pivot.child1==NULL_NODE {continue}
        down:=&nodes[children[side]]
        pivot_area:=aabb_area(pivot.aabb)
        grandchildren:=node_children(pivot)
        for up in 0..<2 {
            gain:=pivot_area-aabb_area(math.aabb_merge(down.aabb,nodes[grandchildren[1-up]].aabb))
            if gain>best_gain {best_gain=gain;best_side=side;best_up=up}
        }
    }
    if best_side<0 {return false}
    pivot_index:=children[1-best_side]
    pivot:=&nodes[pivot_index]
    grandchildren:=node_children(pivot)
    down,up,stay:=children[best_side],grandchildren[best_up],grandchildren[1-best_up]
    for written in ([4]i32{index,pivot_index,down,up}) {node_written(tree,written)}
    children[best_side]=up;nodes[up].parent=index
    grandchildren[best_up]=down;nodes[down].parent=pivot_index
    pivot.aabb=math.aabb_merge(nodes[down].aabb,nodes[stay].aabb)
    pivot.height=1+max(nodes[down].height,nodes[stay].height)
    node.height=1+max(pivot.height,nodes[up].height)
    return true
}

// A node left unchanged by a refit has unchanged ancestors: two in a row end the walk.
@(private) REFIT_STABLE :: 2
@(private) ancestors_refit :: proc(tree:^Dynamic_Tree, first:i32) #no_bounds_check {
    nodes:=tree.nodes
    stable:=0
    for index:=first;index!=NULL_NODE;index=nodes[index].parent {
        node:=&nodes[index]
        a,b:=&nodes[node.child1],&nodes[node.child2]
        box,height:=math.aabb_merge(a.aabb,b.aabb),1+max(a.height,b.height)
        changed:=box!=node.aabb||height!=node.height
        if changed {
            node_written(tree,index)
            node.aabb=box;node.height=height
        }
        if node_rotate(tree,index)||changed {stable=0;continue}
        stable+=1
        if stable==REFIT_STABLE {return}
    }
}

@(private) leaf_insert :: proc(tree:^Dynamic_Tree, leaf:i32, start:i32) {
    nodes:=tree.nodes
    tree.placed+=1
    node_written(tree,leaf)
    nodes[leaf].parent=NULL_NODE
    if tree.root==NULL_NODE {tree.root=leaf;return}
    sibling:=sibling_find(nodes,start,nodes[leaf].aabb)
    old_parent:=nodes[sibling].parent
    parent:=node_alloc(tree)
    node_written(tree,parent)
    node_written(tree,sibling)
    nodes[parent]={aabb=math.aabb_merge(nodes[leaf].aabb,nodes[sibling].aabb),parent=old_parent,child1=sibling,child2=leaf,height=nodes[sibling].height+1}
    if old_parent==NULL_NODE {tree.root=parent} else {node_written(tree,old_parent);node_child_replace(&nodes[old_parent],sibling,parent)}
    nodes[sibling].parent=parent;nodes[leaf].parent=parent
    ancestors_refit(tree,parent)
}
@(private) leaf_remove :: proc(tree:^Dynamic_Tree, leaf:i32) -> (grandparent:i32) {
    nodes:=tree.nodes
    if leaf==tree.root {tree.root=NULL_NODE;return NULL_NODE}
    parent:=nodes[leaf].parent
    grandparent=nodes[parent].parent
    sibling:=nodes[parent].child1==leaf?nodes[parent].child2:nodes[parent].child1
    node_written(tree,sibling)
    nodes[sibling].parent=grandparent
    if grandparent==NULL_NODE {tree.root=sibling} else {node_written(tree,grandparent);node_child_replace(&nodes[grandparent],parent,sibling)}
    node_free(tree,parent)
    ancestors_refit(tree,grandparent)
    return
}

// Stores the box exactly as given. A full tree returns ok=false and counts the failure.
dynamic_tree_insert :: proc(tree:^Dynamic_Tree, aabb:Aabb, user:u64) -> (proxy:i32, ok:bool) {
    if 2*int(tree.proxy_count)>=len(tree.nodes) {tree.stats.insert_failures+=1;return NULL_NODE,false}
    proxy=node_alloc(tree)
    node_written(tree,proxy)
    tree.nodes[proxy]={aabb=aabb,user=user,parent=NULL_NODE,child1=NULL_NODE,child2=NULL_NODE}
    leaf_insert(tree,proxy,tree.root)
    tree.proxy_count+=1
    return proxy,true
}
// A proxy that is not a leaf of the tree (removed, out of range, an internal node) is ignored by
// every procedure that takes one: reads give zero and changes do nothing.
dynamic_tree_remove :: proc(tree:^Dynamic_Tree, proxy:i32) {
    if !proxy_valid(tree,proxy) {return}
    leaf_remove(tree,proxy)
    node_free(tree,proxy)
    tree.proxy_count-=1
}
// Reinserts the leaf with exactly this box.
dynamic_tree_move :: proc(tree:^Dynamic_Tree, proxy:i32, aabb:Aabb) {
    if proxy_valid(tree,proxy) {leaf_move(tree,proxy,aabb)}
}
@(private) leaf_move :: proc(tree:^Dynamic_Tree, proxy:i32, aabb:Aabb) {
    start:=leaf_remove(tree,proxy)
    node_written(tree,proxy)
    tree.nodes[proxy].aabb=aabb
    // The search for the new sibling starts at the lowest ancestor that still contains the box.
    for start!=NULL_NODE&&!math.aabb_contains(tree.nodes[start].aabb,aabb) {start=tree.nodes[start].parent}
    if start==NULL_NODE {start=tree.root}
    leaf_insert(tree,proxy,start)
}
// Fat box policy: nothing changes while the stored box contains `tight`; otherwise the proxy takes
// `tight` grown by the margin of the tree and extended along the displacement.
dynamic_tree_update :: proc(tree:^Dynamic_Tree, proxy:i32, tight:Aabb, displacement:[3]f32={}) -> (moved:bool) {
    if !proxy_valid(tree,proxy)||math.aabb_contains(tree.nodes[proxy].aabb,tight) {return false}
    leaf_move(tree,proxy,aabb_translate_extend(math.aabb_expand(tight,tree.margin),displacement))
    return true
}
// Builds the internal nodes again by binned surface area, as bvh_build does, over the leaves, which
// keep their proxies, boxes and users: a tree filled one insertion at a time, as the static shapes of
// a level, is left as good as one built from all of them at once. A transaction: the scratch comes from
// context.temp_allocator. Without it, or with a box that is not finite, the tree stays as it was.
dynamic_tree_rebuild :: proc(tree:^Dynamic_Tree) -> bool {
    count:=int(tree.proxy_count)
    if count<3 {
        tree.placed=0
        return true
    }
    nodes:=tree.nodes[:tree.node_high]
    boxes,boxes_error:=make([]Aabb,count,context.temp_allocator)
    order,order_error:=make([]u32,count,context.temp_allocator)
    built,built_error:=make([]Bvh_Node,2*count,context.temp_allocator)
    // the proxy of each gathered leaf, then the node each node of the build becomes
    ids,ids_error:=make([]i32,3*count,context.temp_allocator)
    if boxes_error!=nil||order_error!=nil||built_error!=nil||ids_error!=nil||len(ids)!=3*count {return false}
    leaves:=0
    for &node,i in nodes {
        if node.height!=0 {continue}
        if leaves==count || !aabb_valid(node.aabb) {return false}
        boxes[leaves],order[leaves],ids[leaves]=node.aabb,u32(leaves),i32(i)
        leaves+=1
    }
    if leaves!=count {return false}
    // Halving below the depth limit leaves one leaf per node.
    builder:=Bvh_Builder{built,1,boxes,order,1,BVH_STACK_CAPACITY,false}
    bvh_node_build(&builder,0,0,count,0)
    // Every slot that is not a leaf is free, in ascending order: the nodes the build takes are the same
    // for the same leaves.
    tree.free_list=NULL_NODE
    #reverse for &node,i in nodes {
        node_written(tree,i32(i))
        if node.height==0 {continue}
        node.height=-1
        node.parent=tree.free_list
        tree.free_list=i32(i)
    }
    made:=ids[count:][:builder.node_count]
    for b,i in built[:builder.node_count] {
        if i!=1 {made[i]=b.count>0?ids[order[b.first]]:node_alloc(tree)}
    }
    // Children come after their parent in the build: walked backwards, their heights are ready.
    #reverse for b,i in built[:builder.node_count] {
        if i==1 || b.count>0 {continue}
        a,c:=made[b.first],made[b.first+1]
        nodes[made[i]]={aabb=math.aabb_merge(nodes[a].aabb,nodes[c].aabb),child1=a,child2=c,height=1+max(nodes[a].height,nodes[c].height)}
        nodes[a].parent,nodes[c].parent=made[i],made[i]
    }
    tree.root=made[0]
    nodes[tree.root].parent=NULL_NODE
    tree.placed=0
    return true
}

// Preallocated scratch for zero-allocation incremental rebuilds of a Dynamic_Tree.
Tree_Rebuild_Scratch :: struct {
    boxes:[]Aabb,
    order:[]u32,
    ids:[]i32,       // the node of each gathered leaf
    abandoned:[]i32, // the internal nodes to use again, one less than leaves
    stack:[]i32,
    ranges:[2*TREE_PARTS]Tree_Range, // the top of the build, children after their parent; the first is the root
    parts:[TREE_PARTS]i32,           // the ranges left whole
    range_count,part_count,leaf_count:int,
}

// Leaves [first,first+count) of a rebuild, below `depth` nodes. left: the first of its two children, or 0 when
// the range is built whole; id: the node it became.
@(private) Tree_Range :: struct {first,count,depth,left,id:i32}
@(private) TREE_PARTS :: 32
@(private) TREE_PART_LEAVES :: 128 // a range with more is worth splitting for another worker

tree_rebuild_scratch_init :: proc(s:^Tree_Rebuild_Scratch, proxy_capacity:int, allocator:mem.Allocator) -> bool {
    s^={}
    if proxy_capacity<=0||proxy_capacity>int(max(i32))/2 {return false}
    a:=allocator.procedure!=nil?allocator:context.allocator
    ok:=true
    alloc :: proc($T:typeid, count:int, a:mem.Allocator, ok:^bool) -> []T {
        slice,err:=make([]T,count,a)
        if err!=nil||len(slice)!=count {ok^=false}
        return slice
    }
    s.boxes=alloc(Aabb,proxy_capacity,a,&ok)
    s.order=alloc(u32,proxy_capacity,a,&ok)
    s.ids=alloc(i32,proxy_capacity,a,&ok)
    s.abandoned=alloc(i32,proxy_capacity,a,&ok)
    s.stack=alloc(i32,proxy_capacity,a,&ok)
    if !ok {tree_rebuild_scratch_destroy(s,a);return false}
    return true
}

tree_rebuild_scratch_destroy :: proc(s:^Tree_Rebuild_Scratch, allocator:mem.Allocator) {
    a:=allocator.procedure!=nil?allocator:context.allocator
    delete(s.boxes,a);delete(s.order,a)
    delete(s.ids,a);delete(s.abandoned,a);delete(s.stack,a)
    s^={}
}

// Number of u64 words required to hold one moved bit per node of a Dynamic_Tree.
dynamic_tree_moved_words :: #force_inline proc "contextless" (proxy_capacity:int) -> int {
    return proxy_capacity>0?(2*proxy_capacity-1+63)/64:0
}

@(private) moved_bit_test :: #force_inline proc "contextless" (bits:[]u64, index:i32) -> bool #no_bounds_check {
    return (bits[index>>6]&(u64(1)<<u64(index&63)))!=0
}

// Marks a leaf proxy and its ancestors up to the root in `moved_bits`, stopping at the first
// already-marked ancestor. Each newly marked internal node is appended to `internals`.
dynamic_tree_mark_moved :: proc "contextless" (tree:^Dynamic_Tree, proxy:i32, moved_bits:[]u64, internals:[]i32, internal_count:^int) #no_bounds_check {
    if !proxy_valid(tree,proxy)||int(proxy>>6)>=len(moved_bits) {return}
    word,mask:=proxy>>6,u64(1)<<u64(proxy&63)
    if moved_bits[word]&mask!=0 {return}
    moved_bits[word]|=mask
    nodes:=tree.nodes
    for index:=nodes[proxy].parent;index!=NULL_NODE;index=nodes[index].parent {
        if int(index>>6)>=len(moved_bits) {return}
        w,m:=index>>6,u64(1)<<u64(index&63)
        if moved_bits[w]&m!=0 {break}
        moved_bits[w]|=m
        if internal_count!=nil&&internal_count^<len(internals) {
            internals[internal_count^]=index
            internal_count^+=1
        }
    }
}

// Clears the moved bits previously set by dynamic_tree_mark_moved.
dynamic_tree_clear_moved :: proc "contextless" (moved_proxies,internals:[]i32, moved_bits:[]u64) #no_bounds_check {
    limit:=i32(len(moved_bits)*64)
    for proxy in moved_proxies {
        if proxy>=0&&proxy<limit {moved_bits[proxy>>6]&=~(u64(1)<<u64(proxy&63))}
    }
    for index in internals {
        if index>=0&&index<limit {moved_bits[index>>6]&=~(u64(1)<<u64(index&63))}
    }
}

// Gives each of `proxies` its box in `boxes`, all at once, and starts to rebuild the internal nodes above them: what
// moving them one by one does, for a tree where many leaves move together. Until the parts it returns are built and
// joined, as dynamic_tree_rebuild_begin says, the tree cannot be read. moved_bits and internals (one per proxy of the
// tree) come clear and are left clear.
dynamic_tree_move_all :: proc(tree:^Dynamic_Tree, proxies:[]i32, boxes:[]Aabb, moved_bits:[]u64, internals:[]i32, scratch:^Tree_Rebuild_Scratch) -> (parts:int) {
    assert(len(proxies)==len(boxes))
    count:=0
    for proxy,i in proxies {
        if !proxy_valid(tree,proxy) {continue}
        node_written(tree,proxy)
        tree.nodes[proxy].aabb=boxes[i]
        dynamic_tree_mark_moved(tree,proxy,moved_bits,internals,&count)
    }
    parts,_=dynamic_tree_rebuild_begin(tree,moved_bits,scratch)
    dynamic_tree_clear_moved(proxies,internals[:count],moved_bits)
    if parts>0 {return}
    for proxy in proxies {
        if proxy_valid(tree,proxy) {ancestors_refit(tree,tree.nodes[proxy].parent)}
    }
    return
}

// Incrementally rebuilds only the internal nodes whose bit is set in `moved_bits` (as produced by
// dynamic_tree_mark_moved). Unmarked subtrees stay untouched in place and are treated as single
// build leaves; abandoned internal slots are reused in place without touching the free list or
// allocating. Returns the number of gathered build leaves (0 when nothing needed rebuilding).
dynamic_tree_rebuild_incremental :: proc(tree:^Dynamic_Tree, moved_bits:[]u64, scratch:^Tree_Rebuild_Scratch) -> (rebuilt:int, ok:bool) {
    parts:=dynamic_tree_rebuild_begin(tree,moved_bits,scratch) or_return
    if parts>0 {
        for part in 0..<parts {dynamic_tree_rebuild_part(tree,scratch,part)}
        dynamic_tree_rebuild_end(tree,scratch)
        rebuilt=scratch.leaf_count
    }
    if parts>0||tree.proxy_count<3 {tree.placed=0}
    return rebuilt,true
}

// The same in pieces: gathers what to rebuild and splits it into `parts`, which dynamic_tree_rebuild_part builds in
// any order and from any threads, and dynamic_tree_rebuild_end then joins. The tree comes out the same whoever
// builds each part. Without parts there is nothing to rebuild, and nothing to join.
dynamic_tree_rebuild_begin :: proc(tree:^Dynamic_Tree, moved_bits:[]u64, scratch:^Tree_Rebuild_Scratch) -> (parts:int, ok:bool) #no_bounds_check {
    count:=int(tree.proxy_count)
    if count<3||tree.root==NULL_NODE {return 0,true}
    if len(moved_bits)*64<int(tree.node_high) {return 0,false}
    if !moved_bit_test(moved_bits,tree.root) {return 0,true}
    if len(scratch.boxes)<count||len(scratch.order)<count||len(scratch.ids)<count||
       len(scratch.abandoned)<count||len(scratch.stack)<count {
        return 0,false
    }
    nodes:=tree.nodes[:tree.node_high]
    leaves,abandoned_count:=0,0
    scratch.stack[0]=tree.root
    sp:=1
    for sp>0 {
        sp-=1
        idx:=scratch.stack[sp]
        node:=&nodes[idx]
        if node.child1!=NULL_NODE&&moved_bit_test(moved_bits,idx) {
            if abandoned_count>=count||sp+2>len(scratch.stack) {return 0,false}
            scratch.abandoned[abandoned_count]=idx
            abandoned_count+=1
            scratch.stack[sp]=node.child2
            scratch.stack[sp+1]=node.child1
            sp+=2
            continue
        }
        if leaves>=count||!aabb_valid(node.aabb) {return 0,false}
        scratch.boxes[leaves]=node.aabb
        scratch.order[leaves]=u32(leaves)
        scratch.ids[leaves]=idx
        leaves+=1
    }
    if abandoned_count!=leaves-1 {return 0,false}
    if leaves<3 {return 0,true}
    scratch.leaf_count=leaves
    scratch.ranges[0]={count=i32(leaves)}
    scratch.range_count,scratch.part_count=1,0
    builder:=tree_builder(scratch)
    for i:=0;i<scratch.range_count;i+=1 {
        range:=&scratch.ranges[i]
        if range.count<=TREE_PART_LEAVES||scratch.range_count+2>len(scratch.ranges) {
            scratch.parts[scratch.part_count]=i32(i)
            scratch.part_count+=1
            continue
        }
        left:=i32(tree_range_split(&builder,int(range.first),int(range.count),int(range.depth)))
        range.left=i32(scratch.range_count)
        scratch.ranges[range.left]={first=range.first,count=left,depth=range.depth+1}
        scratch.ranges[range.left+1]={first=range.first+left,count=range.count-left,depth=range.depth+1}
        scratch.range_count+=2
    }
    return scratch.part_count,true
}

dynamic_tree_rebuild_part :: proc(tree:^Dynamic_Tree, scratch:^Tree_Rebuild_Scratch, part:int) {
    range:=&scratch.ranges[scratch.parts[part]]
    builder:=tree_builder(scratch)
    range.id=tree_range_build(tree,scratch,&builder,int(range.first),int(range.count),int(range.depth))
}

dynamic_tree_rebuild_end :: proc(tree:^Dynamic_Tree, scratch:^Tree_Rebuild_Scratch) {
    #reverse for &range in scratch.ranges[:scratch.range_count] {
        if range.left==0 {continue}
        a,b:=&scratch.ranges[range.left],&scratch.ranges[range.left+1]
        range.id=scratch.abandoned[b.first-1]
        tree_join(tree,range.id,a.id,b.id)
    }
    tree.root=scratch.ranges[0].id
    node_written(tree,tree.root)
    tree.nodes[tree.root].parent=NULL_NODE
}

@(private) tree_builder :: proc "contextless" (scratch:^Tree_Rebuild_Scratch) -> Bvh_Builder {
    return {nil,0,scratch.boxes[:scratch.leaf_count],scratch.order[:scratch.leaf_count],1,BVH_STACK_CAPACITY,true}
}

// How many leaves of a range of three or more go to its first child.
@(private) tree_range_split :: proc(b:^Bvh_Builder, first,count,depth:int) -> int {
    bounds,centroids:=bvh_range_bounds(b.boxes[first:][:count])
    return bvh_split(b,first,count,bounds,centroids,depth)
}

// The node of a range of leaves. The internal node that parts a range before leaf k takes the abandoned slot k-1:
// no other parts there, so the slots do not depend on who builds what.
@(private) tree_range_build :: proc(tree:^Dynamic_Tree, scratch:^Tree_Rebuild_Scratch, b:^Bvh_Builder, first,count,depth:int) -> i32 #no_bounds_check {
    if count==1 {return scratch.ids[scratch.order[first]]}
    left:=count==2?1:tree_range_split(b,first,count,depth)
    id:=scratch.abandoned[first+left-1]
    child1:=tree_range_build(tree,scratch,b,first,left,depth+1)
    child2:=tree_range_build(tree,scratch,b,first+left,count-left,depth+1)
    tree_join(tree,id,child1,child2)
    return id
}

@(private) tree_join :: #force_inline proc(tree:^Dynamic_Tree, id,child1,child2:i32) #no_bounds_check {
    a,b:=&tree.nodes[child1],&tree.nodes[child2]
    node_written(tree,id)
    tree.nodes[id]={aabb=math.aabb_merge(a.aabb,b.aabb),child1=child1,child2=child2,height=1+max(a.height,b.height)}
    if a.parent!=id {node_written(tree,child1);a.parent=id}
    if b.parent!=id {node_written(tree,child2);b.parent=id}
}

// A pair of node indices from two subtrees (in the same or different trees).
Tree_Node_Pair :: struct {a,b:i32}

@(private) nodes_overlap :: #force_inline proc "contextless" (a,b:^Tree_Node) -> bool {
    return boxes_overlap(lanes_load(&a.aabb.min),lanes_load(&a.aabb.max),lanes_load(&b.aabb.min),lanes_load(&b.aabb.max))
}

@(private) pair_moved :: #force_inline proc "contextless" (moved_a,moved_b:[]u64, a,b:i32) -> bool #no_bounds_check {
    return moved_bit_test(moved_a,a)||moved_bit_test(moved_b,b)
}

// Breadth-first expansion of the two roots into up to len(seeds) disjoint subtree pairs where at least
// one side has a moved bit set and the boxes overlap, suitable for parallel cross-tree traversal.
dynamic_tree_gather_cross_seeds :: proc "contextless" (tree_a,tree_b:^Dynamic_Tree, moved_a,moved_b:[]u64, seeds:[]Tree_Node_Pair) -> int #no_bounds_check {
    MAX_SEEDS :: 64
    limit:=min(len(seeds),MAX_SEEDS)
    if limit<=0||tree_a.proxy_count==0||tree_b.proxy_count==0||tree_a.root==NULL_NODE||tree_b.root==NULL_NODE {return 0}
    if len(moved_a)*64<int(tree_a.node_high)||len(moved_b)*64<int(tree_b.node_high) {return 0}
    nodes_a,nodes_b:=tree_a.nodes,tree_b.nodes
    if !pair_moved(moved_a,moved_b,tree_a.root,tree_b.root)||!nodes_overlap(&nodes_a[tree_a.root],&nodes_b[tree_b.root]) {return 0}
    queue:[2*MAX_SEEDS]Tree_Node_Pair=---
    MASK :: 2*MAX_SEEDS-1
    head,tail,seed_count:=0,1,0
    queue[0]={tree_a.root,tree_b.root}
    for head<tail&&seed_count+(tail-head)+3<limit {
        pair:=queue[head&MASK]
        head+=1
        na,nb:=&nodes_a[pair.a],&nodes_b[pair.b]
        if na.child1==NULL_NODE||nb.child1==NULL_NODE {
            seeds[seed_count]=pair
            seed_count+=1
            continue
        }
        ca:=[2]i32{na.child1,na.child2}
        cb:=[2]i32{nb.child1,nb.child2}
        for a in ca {
            for b in cb {
                if pair_moved(moved_a,moved_b,a,b)&&nodes_overlap(&nodes_a[a],&nodes_b[b]) {
                    queue[tail&MASK]={a,b}
                    tail+=1
                }
            }
        }
    }
    for head<tail {
        seeds[seed_count]=queue[head&MASK]
        seed_count+=1
        head+=1
    }
    return seed_count
}

// Collides one leaf against a subtree, invoking `visit(data, user_a, user_b)` for every overlapping
// leaf where either side has a moved bit set. Uses stackless parent-link traversal below stack depth.
@(private)
collide_leaf_subtree :: proc(
    nodes:[^]Tree_Node,
    sub_root:i32,
    leaf_user:u64,
    lo,hi:F4,
    leaf_moved:bool,
    moved_sub:[]u64,
    user_data:rawptr,
    visit:proc(data:rawptr, user_a,user_b:u64),
    $SWAP:bool,
) #no_bounds_check {
    stack:[TREE_STACK_CAPACITY]i32=---
    count,deep,index:=i32(0),NULL_NODE,sub_root
    for {
        if index==NULL_NODE {
            if count==0 {return}
            count-=1
            index=stack[count]
        } else if deep!=NULL_NODE&&!((leaf_moved||moved_bit_test(moved_sub,index))&&node_overlaps(&nodes[index],lo,hi)) {
            index=tree_walk_after(nodes,index,&deep)
            continue
        }
        node:=&nodes[index]
        if node.child1==NULL_NODE {
            when SWAP {visit(user_data,node.user,leaf_user)} else {visit(user_data,leaf_user,node.user)}
            index=tree_walk_after(nodes,index,&deep)
            continue
        }
        if deep!=NULL_NODE||count==TREE_STACK_CAPACITY {
            if deep==NULL_NODE {deep=index}
            index=node.child1
            continue
        }
        c1,c2:=node.child1,node.child2
        hit_a:=(leaf_moved||moved_bit_test(moved_sub,c1))&&node_overlaps(&nodes[c1],lo,hi)
        hit_b:=(leaf_moved||moved_bit_test(moved_sub,c2))&&node_overlaps(&nodes[c2],lo,hi)
        switch {
        case hit_a:
            if hit_b {stack[count]=c2;count+=1}
            index=c1
        case hit_b: index=c2
        case: index=NULL_NODE
        }
    }
}

// Collides two disjoint subtrees (from the same or different trees), invoking `visit(data, user_a, user_b)`
// exactly once for every overlapping leaf pair where at least one leaf has a moved bit set.
dynamic_tree_collide_subtrees :: proc(
    tree_a,tree_b:^Dynamic_Tree,
    root_a,root_b:i32,
    moved_a,moved_b:[]u64,
    user_data:rawptr,
    visit:proc(data:rawptr, user_a,user_b:u64),
) #no_bounds_check {
    if root_a==NULL_NODE||root_b==NULL_NODE {return}
    if int(root_a)>=int(tree_a.node_high)||int(root_b)>=int(tree_b.node_high) {return}
    if len(moved_a)*64<int(tree_a.node_high)||len(moved_b)*64<int(tree_b.node_high) {return}
    nodes_a,nodes_b:=raw_data(tree_a.nodes),raw_data(tree_b.nodes)
    if !pair_moved(moved_a,moved_b,root_a,root_b)||!nodes_overlap(&nodes_a[root_a],&nodes_b[root_b]) {return}
    collide_subtrees_inner(nodes_a,nodes_b,root_a,root_b,moved_a,moved_b,user_data,visit)
}

@(private)
collide_subtrees_inner :: proc(
    nodes_a,nodes_b:[^]Tree_Node,
    root_a,root_b:i32,
    moved_a,moved_b:[]u64,
    user_data:rawptr,
    visit:proc(data:rawptr, user_a,user_b:u64),
) #no_bounds_check {
    CROSS_STACK :: 128
    stack:[CROSS_STACK]Tree_Node_Pair=---
    top:=0
    a,b:=root_a,root_b
    for {
        na,nb:=&nodes_a[a],&nodes_b[b]
        leaf_a,leaf_b:=na.child1==NULL_NODE,nb.child1==NULL_NODE
        if leaf_a&&leaf_b {
            visit(user_data,na.user,nb.user)
            if top==0 {return}
            top-=1
            a,b=stack[top].a,stack[top].b
            continue
        }
        if leaf_a {
            collide_leaf_subtree(nodes_b,b,na.user,lanes_load(&na.aabb.min),lanes_load(&na.aabb.max),moved_bit_test(moved_a,a),moved_b,user_data,visit,false)
            if top==0 {return}
            top-=1
            a,b=stack[top].a,stack[top].b
            continue
        }
        if leaf_b {
            collide_leaf_subtree(nodes_a,a,nb.user,lanes_load(&nb.aabb.min),lanes_load(&nb.aabb.max),moved_bit_test(moved_b,b),moved_a,user_data,visit,true)
            if top==0 {return}
            top-=1
            a,b=stack[top].a,stack[top].b
            continue
        }
        // Split the taller internal node into its two children so both subtrees descend evenly.
        if na.height>=nb.height {
            c1,c2:=na.child1,na.child2
            hit1:=pair_moved(moved_a,moved_b,c1,b)&&nodes_overlap(&nodes_a[c1],nb)
            hit2:=pair_moved(moved_a,moved_b,c2,b)&&nodes_overlap(&nodes_a[c2],nb)
            switch {
            case hit1&&hit2:
                if top<CROSS_STACK {
                    stack[top]={c2,b}
                    top+=1
                } else {
                    collide_subtrees_inner(nodes_a,nodes_b,c2,b,moved_a,moved_b,user_data,visit)
                }
                a=c1
            case hit1: a=c1
            case hit2: a=c2
            case:
                if top==0 {return}
                top-=1
                a,b=stack[top].a,stack[top].b
            }
        } else {
            c1,c2:=nb.child1,nb.child2
            hit1:=pair_moved(moved_a,moved_b,a,c1)&&nodes_overlap(na,&nodes_b[c1])
            hit2:=pair_moved(moved_a,moved_b,a,c2)&&nodes_overlap(na,&nodes_b[c2])
            switch {
            case hit1&&hit2:
                if top<CROSS_STACK {
                    stack[top]={a,c2}
                    top+=1
                } else {
                    collide_subtrees_inner(nodes_a,nodes_b,a,c2,moved_a,moved_b,user_data,visit)
                }
                b=c1
            case hit1: b=c1
            case hit2: b=c2
            case:
                if top==0 {return}
                top-=1
                a,b=stack[top].a,stack[top].b
            }
        }
    }
}
@(private) proxy_valid :: #force_inline proc "contextless" (tree:^Dynamic_Tree, proxy:i32) -> bool {
    return proxy>=0&&proxy<tree.node_high&&tree.nodes[proxy].height==0&&tree.nodes[proxy].child1==NULL_NODE
}
dynamic_tree_aabb :: proc(tree:^Dynamic_Tree, proxy:i32) -> Aabb {return proxy_valid(tree,proxy)?tree.nodes[proxy].aabb:{}}
dynamic_tree_user :: proc(tree:^Dynamic_Tree, proxy:i32) -> u64 {return proxy_valid(tree,proxy)?tree.nodes[proxy].user:0}
dynamic_tree_set_user :: proc(tree:^Dynamic_Tree, proxy:i32, user:u64) {
    if proxy_valid(tree,proxy) && tree.nodes[proxy].user!=user {
        node_written(tree,proxy)
        tree.nodes[proxy].user=user
    }
}

dynamic_tree_height :: proc(tree:^Dynamic_Tree) -> int {
    return tree.proxy_count>0?int(tree.nodes[tree.root].height):0
}
// Sum of the areas of the internal nodes over the area of the root: lower is a better tree.
dynamic_tree_area_ratio :: proc(tree:^Dynamic_Tree) -> f32 {
    if tree.proxy_count<2 {return 0}
    root_area:=aabb_area(tree.nodes[tree.root].aabb)
    if root_area<=0 {return 0}
    total:=f32(0)
    for &node in tree.nodes[:tree.node_high] {
        if node.height>0 {total+=aabb_area(node.aabb)}
    }
    return total/root_area
}

// Structure, heights, enclosing boxes and the free list. Heights that fall strictly from parent to
// child rule out cycles, so the per-node checks are enough to prove one tree under the root.
dynamic_tree_validate :: proc(tree:^Dynamic_Tree) -> bool {
    nodes:=tree.nodes
    high:=tree.node_high
    if high<0||int(high)>len(nodes)||tree.proxy_count<0 {return false}
    in_range :: proc(index,high:i32) -> bool {return index>=0&&index<high}
    if tree.proxy_count==0 {
        if tree.root!=NULL_NODE {return false}
    } else if !in_range(tree.root,high)||nodes[tree.root].height<0||nodes[tree.root].parent!=NULL_NODE {
        return false
    }
    leaves,internals,free:i32
    for &node,i in nodes[:high] {
        index:=i32(i)
        if node.height<0 {
            if node.height!=-1 {return false}
            free+=1
            continue
        }
        if index!=tree.root {
            if !in_range(node.parent,high) {return false}
            parent:=&nodes[node.parent]
            if parent.height<=node.height||(parent.child1!=index&&parent.child2!=index) {return false}
        }
        if node.child1==NULL_NODE {
            if node.child2!=NULL_NODE||node.height!=0 {return false}
            leaves+=1
            continue
        }
        if !in_range(node.child1,high)||!in_range(node.child2,high)||node.child1==node.child2 {return false}
        a,b:=&nodes[node.child1],&nodes[node.child2]
        if a.parent!=index||b.parent!=index||a.height<0||b.height<0 {return false}
        if node.height!=1+max(a.height,b.height)||node.aabb!=math.aabb_merge(a.aabb,b.aabb) {return false}
        internals+=1
    }
    if leaves!=tree.proxy_count||internals!=max(tree.proxy_count-1,0) {return false}
    listed:=i32(0)
    for index:=tree.free_list;index!=NULL_NODE;index=nodes[index].parent {
        if !in_range(index,high)||nodes[index].height!=-1||listed==free {return false}
        listed+=1
    }
    return listed==free
}

// Iterators only read the tree and own their stack, so any number of them can run over one tree
// from different threads. The tree must not change while one is in use.

// What follows a finished node. With the stack in use (deep^==NULL_NODE) that is whatever is pending;
// in the stackless part it is the next unvisited sibling above the node, until the walk is back at
// the node where it began.
@(private) tree_walk_after :: #force_inline proc "contextless" (nodes:[^]Tree_Node, finished:i32, deep:^i32) -> i32 #no_bounds_check {
    if deep^==NULL_NODE {return NULL_NODE}
    index:=finished
    for index!=deep^ {
        parent:=nodes[index].parent
        if nodes[parent].child1==index {return nodes[parent].child2}
        index=parent
    }
    deep^=NULL_NODE
    return NULL_NODE
}

@(private) node_overlaps :: #force_inline proc "contextless" (node:^Tree_Node, lo,hi:F4) -> bool {
    return boxes_overlap(lanes_load(&node.aabb.min),lanes_load(&node.aabb.max),lo,hi)
}
@(private) node_segment :: #force_inline proc "contextless" (node:^Tree_Node, s:^Segment, max_fraction:f32, $SWEEP:bool) -> (fraction:f32, hit:bool) {
    return segment_box(s,lanes_load(&node.aabb.min),lanes_load(&node.aabb.max),max_fraction,SWEEP)
}

// In both kinds of iterator `node` is a node the volume touches and that is still to be entered, or
// NULL_NODE to take the next pending one. While `deep` is set the walk is stackless under that node
// and `node` is a candidate still to be tested.
// It has no padding, as the other iterators: a local one left undefined is not to cost its zeros
// (docs/ODIN_WORKAROUNDS.md, padded_undefined).
Tree_Query :: struct {lo,hi:F4, nodes:[^]Tree_Node, node,deep,count:i32, _:[3]i32, stack:[TREE_STACK_CAPACITY]i32}
#assert(size_of(Tree_Query)==64+size_of([TREE_STACK_CAPACITY]i32))

dynamic_tree_query :: proc(tree:^Dynamic_Tree, aabb:Aabb) -> Tree_Query {
    q:Tree_Query=---
    q.nodes=raw_data(tree.nodes);q.lo=lanes(aabb.min);q.hi=lanes(aabb.max)
    q.node=NULL_NODE;q.deep=NULL_NODE;q.count=0
    if tree.proxy_count>0&&node_overlaps(&tree.nodes[tree.root],q.lo,q.hi) {q.node=tree.root}
    return q
}
// The leaves whose box overlaps the query, depth first with child1 before child2.
tree_query_next :: proc(q:^Tree_Query) -> (proxy:i32, user:u64, ok:bool) #no_bounds_check {
    nodes:=q.nodes
    index:=q.node
    for {
        if index==NULL_NODE {
            if q.count==0 {q.node=NULL_NODE;return NULL_NODE,0,false}
            q.count-=1;index=q.stack[q.count]
        } else if q.deep!=NULL_NODE&&!node_overlaps(&nodes[index],q.lo,q.hi) {
            index=tree_walk_after(nodes,index,&q.deep)
            continue
        }
        node:=&nodes[index]
        if node.child1==NULL_NODE {
            q.node=tree_walk_after(nodes,index,&q.deep)
            return index,node.user,true
        }
        if q.deep!=NULL_NODE||q.count==TREE_STACK_CAPACITY {
            if q.deep==NULL_NODE {q.deep=index}
            index=node.child1
            continue
        }
        // Both children are read before either is entered, so their cache misses overlap.
        overlaps_a,overlaps_b:=node_overlaps(&nodes[node.child1],q.lo,q.hi),node_overlaps(&nodes[node.child2],q.lo,q.hi)
        switch {
        case overlaps_a:
            if overlaps_b {q.stack[q.count]=node.child2;q.count+=1}
            index=node.child1
        case overlaps_b: index=node.child2
        case: index=NULL_NODE
        }
    }
}

@(private) Cast_Entry :: struct {node:i32, fraction:f32}

// The caller may lower max_fraction between calls to clip what is left of the traversal.
Tree_Ray :: struct {using segment:Segment, max_fraction:f32, node,deep,count:i32, nodes:[^]Tree_Node, _:u64, stack:[TREE_STACK_CAPACITY]Cast_Entry}
#assert(size_of(Tree_Ray)==80+size_of([TREE_STACK_CAPACITY]Cast_Entry))
Tree_Sweep :: distinct Tree_Ray

@(private) tree_cast_init :: #force_inline proc(r:^Tree_Ray, tree:^Dynamic_Tree, segment:Segment, max_fraction:f32, $SWEEP:bool) {
    r.nodes=raw_data(tree.nodes);r.segment=segment;r.max_fraction=max_fraction
    r.node=NULL_NODE;r.deep=NULL_NODE;r.count=0
    if tree.proxy_count>0 {
        if _,hit:=node_segment(&tree.nodes[tree.root],&r.segment,max_fraction,SWEEP);hit {r.node=tree.root}
    }
}
@(private) tree_cast_next :: #force_inline proc(r:^Tree_Ray, $SWEEP:bool) -> (proxy:i32, user:u64, ok:bool) #no_bounds_check {
    nodes:=r.nodes
    index:=r.node
    for {
        if index==NULL_NODE {
            for {
                if r.count==0 {r.node=NULL_NODE;return NULL_NODE,0,false}
                r.count-=1
                if entry:=r.stack[r.count];entry.fraction<=r.max_fraction {index=entry.node;break}
            }
        } else if r.deep!=NULL_NODE {
            if _,hit:=node_segment(&nodes[index],&r.segment,r.max_fraction,SWEEP);!hit {
                index=tree_walk_after(nodes,index,&r.deep)
                continue
            }
        }
        node:=&nodes[index]
        if node.child1==NULL_NODE {
            r.node=tree_walk_after(nodes,index,&r.deep)
            return index,node.user,true
        }
        if r.deep!=NULL_NODE||r.count==TREE_STACK_CAPACITY {
            if r.deep==NULL_NODE {r.deep=index}
            index=node.child1
            continue
        }
        fraction_a,hit_a:=node_segment(&nodes[node.child1],&r.segment,r.max_fraction,SWEEP)
        fraction_b,hit_b:=node_segment(&nodes[node.child2],&r.segment,r.max_fraction,SWEEP)
        switch {
        case hit_a&&hit_b:
            if fraction_b<fraction_a {
                r.stack[r.count]={node.child1,fraction_a};index=node.child2
            } else {
                r.stack[r.count]={node.child2,fraction_b};index=node.child1
            }
            r.count+=1
        case hit_a: index=node.child1
        case hit_b: index=node.child2
        case: index=NULL_NODE
        }
    }
}

dynamic_tree_ray :: proc(tree:^Dynamic_Tree, origin,translation:[3]f32, max_fraction:f32) -> Tree_Ray {
    r:Tree_Ray=---
    tree_cast_init(&r,tree,segment_make(origin,translation,{}),max_fraction,false)
    return r
}
// The leaves whose box the segment origin + t*translation, t in [0,max_fraction], touches. Of two
// children it enters the one the segment reaches first, child1 on a tie; in the stackless part of a
// deep tree, child1 first.
tree_ray_next :: proc(r:^Tree_Ray) -> (proxy:i32, user:u64, ok:bool) {return tree_cast_next(r,false)}

// A box that moves by translation; same order and clipping as a ray.
dynamic_tree_sweep :: proc(tree:^Dynamic_Tree, aabb:Aabb, translation:[3]f32, max_fraction:f32) -> Tree_Sweep {
    s:Tree_Sweep=---
    tree_cast_init((^Tree_Ray)(&s),tree,segment_make(aabb_center(aabb),translation,aabb_extents(aabb)),max_fraction,true)
    return s
}
tree_sweep_next :: proc(s:^Tree_Sweep) -> (proxy:i32, user:u64, ok:bool) {return tree_cast_next((^Tree_Ray)(s),true)}

// Makes dst the tree src is, copying the chunks of nodes whose stamps differ, or all of them with whole:
// a dst that only ever took copies of src, or src of it, keeps equal stamps where its nodes are equal. Both
// stamp what they write next with a revision neither used. Returns the bytes of nodes written; false,
// leaving dst as it was, when the nodes of src do not fit in it.
dynamic_tree_copy :: proc(dst,src:^Dynamic_Tree, whole:bool) -> (written:int, ok:bool) {
    if dst==src {return 0,true}
    if src.node_high<0||int(src.node_high)>len(dst.nodes) {return 0,false}
    nodes:=[1]base.Chunk_Copy{{mem.slice_to_bytes(dst.nodes),mem.slice_to_bytes(src.nodes),size_of(Tree_Node)}}
    written=base.chunks_copy(nodes[:],dst.stamps,src.stamps,int(max(src.node_high,dst.node_high)),whole)
    dst.root,dst.free_list,dst.node_high,dst.proxy_count,dst.placed=src.root,src.free_list,src.node_high,src.proxy_count,src.placed
    revision:=max(dst.revision,src.revision)+1
    dst.revision,src.revision=revision,revision
    return written,true
}
