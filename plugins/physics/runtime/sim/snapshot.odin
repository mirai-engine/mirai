package mirai_physics

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:hash/xxhash"
import "mirai:std/base"
import "mirai:std/spatial"

// An array of the state: all its slots, the type of one, the slots in use and the pool it is of.
@(private) State_Array :: struct {bytes:[]byte,info:^runtime.Type_Info,high:i32,pool:Pool}

// The arrays of the state, which world_state_copy copies and world_hash hashes up to their counts.
@(private)
state_arrays :: proc(w:^World) -> [17]State_Array {
    return {
        {mem.slice_to_bytes(w.bodies),type_info_of(Body),w.body_high,.Bodies},
        {mem.slice_to_bytes(w.shapes),type_info_of(Shape),w.shape_high,.Shapes},
        {mem.slice_to_bytes(w.contacts),type_info_of(Contact),w.contact_high,.Contacts},
        {mem.slice_to_bytes(w.joints),type_info_of(Joint),w.joint_high,.Joints},
        {mem.slice_to_bytes(w.tire_joints),type_info_of(Tire_Joint),w.tire_joint_high,.Tire_Joints},
        {mem.slice_to_bytes(w.blocks),type_info_of(Manifold_Block),w.block_high,.Blocks},
        {mem.slice_to_bytes(w.characters),type_info_of(Character),w.character_high,.Characters},
        {mem.slice_to_bytes(w.joint_axes),type_info_of(Joint_Axes),w.joint_high,.Joints},
        {mem.slice_to_bytes(w.islands),type_info_of(Island),w.island_high,.Islands},
        {mem.slice_to_bytes(w.fluids),type_info_of(Fluid),w.fluid_high,.Fluids},
        {mem.slice_to_bytes(w.fluid_paths),type_info_of([FLUID_PATH_POINTS]Path_Point),w.fluid_high,.Fluids},
        {mem.slice_to_bytes(w.fluid_ripples),type_info_of(Ripple_Grid),w.rippled?w.fluid_high:0,.Fluids}, // none before the first fluid with ripples
        {mem.slice_to_bytes(w.fluid_shallows),type_info_of(Shallow_Grid),w.shallowed?w.fluid_high:0,.Fluids}, // none before the first sheet
        {mem.slice_to_bytes(w.fluid_vofs),type_info_of(Vof_Grid),w.vofed?VOF_GRIDS:0,.Fluids}, // none before the first volume of fluid
        {mem.slice_to_bytes(w.breakables),type_info_of(Breakable),w.breakable_high,.Breakables},
        {mem.slice_to_bytes(w.pieces),type_info_of(Piece),w.piece_high,.Pieces},
        {mem.slice_to_bytes(w.bonds),type_info_of(Bond),w.bond_high,.Bonds},
    }
}

// Makes dst what src is: stepped alike, both repeat the same steps bit for bit. dst is a kept world
// (world_kept_init) or holds the geometry src names. Between two worlds of one timeline, a world kept for
// another that only takes its copies and gives them back, only the chunks written since they were last
// alike are copied; otherwise all of them. Fails, leaving dst unchanged, for a world never made, when the
// pools of dst do not hold what src uses, when dst lacks the geometry a shape to copy names or has
// rebuilt its hull since, or without memory for the ripple grids or the grids of the spectral seas of src.
// Returns the bytes of the pools and trees written.
world_state_copy :: proc(dst,src:^World) -> (written:int,ok:bool) {
    if dst==src {return 0,true}
    if dst.allocator.procedure==nil || src.allocator.procedure==nil {return}
    if src.breaking.made && !dst.kept && !breakables_make(dst) {return}
    if src.rippled && !ripples_room(dst) {return}
    if src.shallowed && !shallows_room(dst) {return}
    if src.vofed && !vofs_room(dst) {return}
    if !world_state_fits(dst,src) {return}
    if src.fluid_count>0 && !dst.kept && !fluid_scratch_make(dst) {return}
    whole:=dst.lineage!=src.lineage
    into,from:=dst.stamps[.Shapes],src.stamps[.Shapes]
    shape_chunks:=base.chunks_of(int(max(src.shape_high,dst.shape_high)))
    for k in 0..<shape_chunks {
        if !whole && into[k]==base.chunk_stamp_at(from,k) {continue}
        for &shape in src.shapes[min(k*base.CHUNK,int(src.shape_high)):min((k+1)*base.CHUNK,int(src.shape_high))] {
            if shape.generation&1==0 {continue}
            // A kept world needs no geometry, only the revision of the hulls its shapes were made with.
            if dst.kept {
                if shape.type==.Hull {dst.hulls[shape.resource].revision=src.hulls[shape.resource].revision}
                continue
            }
            if !shape_geometry_known(dst,&shape) {return}
            if shape.type==.Hull && src.hulls[shape.resource].revision!=dst.hulls[shape.resource].revision {return}
        }
    }
    // The last that may fail: from here on dst changes.
    if !dst.kept && !fluid_spectra_reserve(dst,src) {return}
    if src.rippled {ripples_start(dst)}
    if src.shallowed {shallows_start(dst)}
    if src.vofed {vofs_start(dst)}
    // What the geometry of dst is used by follows the shapes the copy replaces.
    for k in 0..<shape_chunks {
        if !whole && into[k]==base.chunk_stamp_at(from,k) {continue}
        for &shape in dst.shapes[min(k*base.CHUNK,int(dst.shape_high)):min((k+1)*base.CHUNK,int(dst.shape_high))] {
            if shape.generation&1!=0 {shape_refs_add(dst,&shape,-1)}
        }
        for &shape in src.shapes[min(k*base.CHUNK,int(src.shape_high)):min((k+1)*base.CHUNK,int(src.shape_high))] {
            if shape.generation&1!=0 {shape_refs_add(dst,&shape,1)}
        }
    }
    for &tree,i in dst.trees {
        nodes,_:=spatial.dynamic_tree_copy(&tree,&src.trees[i],whole)
        written+=nodes
    }
    copies:[Pool][5]base.Chunk_Copy // the most arrays of one pool: the fluids, their paths, ripples, sheets and volumes of fluid
    counts,slots:[Pool]int
    to:=state_arrays(dst)
    for a,i in state_arrays(src) {
        copies[a.pool][counts[a.pool]]={to[i].bytes,a.bytes,a.info.size}
        counts[a.pool]+=1
        slots[a.pool]=max(slots[a.pool],int(a.high),int(to[i].high))
    }
    // The hull and the origin of a piece slot go with it, but a world put back keeps its own: they are
    // geometry, newer than those of its copy, that the pieces it repeats build over again.
    pieces:=dst.kept || whole
    if pieces {
        copies[.Pieces][1]={mem.slice_to_bytes(dst.piece_hulls),mem.slice_to_bytes(src.piece_hulls),size_of(Hull_Handle)}
        copies[.Pieces][2]={mem.slice_to_bytes(dst.piece_origins),mem.slice_to_bytes(src.piece_origins),size_of(Piece_Origin)}
        counts[.Pieces]=3
        slots[.Pieces]=max(slots[.Pieces],int(src.piece_hull_high),int(dst.piece_hull_high))
        if dst.breaking.made {dst.piece_hull_high=src.piece_hull_high}
    }
    for pool in Pool {
        bytes:=base.chunks_copy(copies[pool][:counts[pool]],dst.stamps[pool],src.stamps[pool],slots[pool],whole)
        if pool==.Contacts && bytes>0 {dst.step.pair_set.dirty=true}
        written+=bytes
    }
    dst.state=src.state
    dst.character_push_force=src.character_push_force
    dst.push_rule_count=src.push_rule_count
    dst.push_rules=src.push_rules
    revision:=max(dst.revision,src.revision)+1
    dst.revision,src.revision=revision,revision
    // Its next copy takes them.
    if !pieces {
        for k in 0..<base.chunks_of(int(dst.piece_hull_high)) {stamp(dst,.Pieces,i32(k*base.CHUNK))}
    }
    if dst.kept {
        dst.lineage=src.lineage
    } else if whole {
        dst.lineage=lineage_new(dst)
        dst.source=src.kept?src.lineage:0
    }
    dst.events.counts={}
    if written>0 {static_log_restart(dst)}
    dst.step.woken_count,dst.step.awake_count,dst.step.active_count,dst.step.character_count=0,0,0,0
    if !dst.kept {
        refreshed:=fluid_spectra_refresh(dst)
        assert(refreshed,"the grids of the seas were reserved before the copy")
    }
    return written,true
}

// next took the place of previous, as a world put back from a copy kept for previous takes it when they
// trade places: if next holds what that copy held and has not stepped since, it goes on with the
// timeline of previous, so the copies kept for it still take only what changed, and previous leaves it.
world_succeed :: proc(next,previous:^World) {
    if next.source==0 || next.source!=previous.lineage {return}
    revision:=max(next.revision,previous.revision)+1
    next.revision,previous.revision=revision,revision
    for &tree,i in next.trees {
        other:=&previous.trees[i]
        tree.revision=max(tree.revision,other.revision)+1
        other.revision=tree.revision
    }
    next.lineage,next.source=previous.lineage,0
    previous.lineage=lineage_new(previous)
}

// Whether the pools of dst hold the state of src.
world_state_fits :: proc(dst,src:^World) -> bool {
    to:=state_arrays(dst)
    for a,i in state_arrays(src) {
        if int(a.high)>len(to[i].bytes)/a.info.size {return false}
    }
    if int(src.piece_hull_high)>len(dst.piece_hulls) || int(src.hull_high)>len(dst.hulls) {return false}
    for &tree,i in src.trees {
        if int(tree.node_high)>len(dst.trees[i].nodes) {return false}
    }
    return true
}

// The slots of each pool of src in use, and of the proxies of its trees: what a world kept for it has to hold.
@(private)
kept_used :: proc "contextless" (src:^World) -> (used:[Pool]i32,proxies:i32) {
    nodes:=max(src.trees[STATIC_TREE].node_high,src.trees[DYNAMIC_TREE].node_high)
    proxies=(nodes+1)/2
    bodies,contacts:=max(src.body_high,src.island_high),max(src.contact_high,4*src.block_high)
    used={
        .Bodies=bodies,.Islands=bodies,.Shapes=max(src.shape_high,proxies),.Contacts=contacts,.Blocks=(contacts+3)/4,
        .Joints=src.joint_high,.Tire_Joints=src.tire_joint_high,.Characters=src.character_high,.Fluids=src.fluid_high,
        .Breakables=src.breakable_high,.Pieces=max(src.piece_high,src.piece_hull_high),.Bonds=src.bond_high,
    }
    return
}

// The slots a pool of a kept world is given for those in use: with room to grow, within its capacity.
@(private)
kept_room :: proc "contextless" (used:i32,capacity:int) -> int {return clamp(int(used)+int(used)/2+16,1,max(capacity,1))}

// Makes w a world only kept, to copy src into it with world_state_copy and
// back out of it later: its pools hold what src uses, with room to grow
// (world_kept_fit gives them more), and its desc is that of src, which a
// world copied back from it is made with. It has no events, no log of static
// changes and nothing a step works in, and is never stepped.
world_kept_init :: proc(w,src:^World,allocator:mem.Allocator) -> bool {
    used,_:=kept_used(src)
    d:=src.desc
    d.allocator=allocator
    d.body_capacity=kept_room(used[.Bodies],d.body_capacity)
    d.shape_capacity=kept_room(used[.Shapes],d.shape_capacity)
    d.contact_capacity=kept_room(used[.Contacts],d.contact_capacity)
    d.joint_capacity=kept_room(used[.Joints],d.joint_capacity)
    d.tire_joint_capacity=kept_room(used[.Tire_Joints],d.tire_joint_capacity)
    d.character_capacity=kept_room(used[.Characters],d.character_capacity)
    d.fluid_capacity=kept_room(used[.Fluids],d.fluid_capacity)
    d.breakable_capacity=kept_room(used[.Breakables],d.breakable_capacity)
    d.piece_capacity=kept_room(used[.Pieces],d.piece_capacity)
    d.bond_capacity=kept_room(used[.Bonds],d.bond_capacity)
    d.hull_capacity=kept_room(src.hull_high,d.hull_capacity)
    d.event_capacity,d.static_change_capacity=0,0
    if !world_make(w,d,true) {return false}
    if (src.breaking.made && !breakables_make(w)) || (src.rippled && !ripples_room(w)) || (src.shallowed && !shallows_room(w)) || (src.vofed && !vofs_room(w)) {
        world_destroy(w)
        return false
    }
    if src.rippled {ripples_start(w)}
    if src.shallowed {shallows_start(w)}
    if src.vofed {vofs_start(w)}
    w.desc=src.desc
    w.desc.allocator=allocator
    return true
}

// Gives the pools and trees of a kept world the room they lack for what src uses now, as a world that
// streams its ground in asks of the copies kept for it: each one grows with what it holds, and the rest
// of the world, with its geometry, stays. False without memory, with w still a kept world of the pools
// that grew.
world_kept_fit :: proc(w,src:^World) -> bool {
    if world_state_fits(w,src) {return true}
    grown :: proc(items:^[]$T,count:int,a:mem.Allocator) -> bool {
        if count<=len(items) {return true}
        next,error:=make([]T,count,a)
        if error!=nil {return false}
        copy(next,items^)
        delete(items^,a)
        items^=next
        return true
    }
    a:=w.allocator
    d:=src.desc
    used,proxies:=kept_used(src)
    if src.breaking.made && !w.breaking.made {
        // Its pools of what breaks, as world_kept_init makes them: as large as its desc says while they are made.
        full:=w.desc
        w.desc.breakable_capacity=kept_room(used[.Breakables],d.breakable_capacity)
        w.desc.piece_capacity=kept_room(used[.Pieces],d.piece_capacity)
        w.desc.bond_capacity=kept_room(used[.Bonds],d.bond_capacity)
        made:=breakables_make(w)
        w.desc=full
        if !made {return false}
    }
    capacity:=[Pool]int{
        .Bodies=d.body_capacity,.Islands=d.body_capacity,.Shapes=d.shape_capacity,.Contacts=d.contact_capacity,.Blocks=d.contact_capacity/4,
        .Joints=d.joint_capacity,.Tire_Joints=d.tire_joint_capacity,.Characters=d.character_capacity,.Fluids=d.fluid_capacity,
        .Breakables=d.breakable_capacity,.Pieces=d.piece_capacity,.Bonds=d.bond_capacity,
    }
    had:=[Pool]int{
        .Bodies=len(w.bodies),.Islands=len(w.islands),.Shapes=len(w.shapes),.Contacts=len(w.contacts),.Blocks=len(w.blocks),
        .Joints=len(w.joints),.Tire_Joints=len(w.tire_joints),.Characters=len(w.characters),.Fluids=len(w.fluids),
        .Breakables=len(w.breakables),.Pieces=len(w.pieces),.Bonds=len(w.bonds),
    }
    slots:=had
    for pool in Pool {
        if int(used[pool])>had[pool] {slots[pool]=max(kept_room(used[pool],capacity[pool]),int(used[pool]))}
    }
    // The bodies with their islands and the contacts with their blocks are of one capacity.
    slots[.Bodies]=max(slots[.Bodies],slots[.Islands]);slots[.Islands]=slots[.Bodies]
    slots[.Contacts]=max(slots[.Contacts],4*slots[.Blocks]);slots[.Blocks]=max(slots[.Blocks],slots[.Contacts]/4)
    ok:=grown(&w.bodies,slots[.Bodies],a) && grown(&w.islands,slots[.Islands],a) && grown(&w.shapes,slots[.Shapes],a) &&
        grown(&w.contacts,slots[.Contacts],a) && grown(&w.blocks,slots[.Blocks],a) &&
        grown(&w.joints,slots[.Joints],a) && grown(&w.joint_axes,slots[.Joints],a) && grown(&w.tire_joints,slots[.Tire_Joints],a) &&
        grown(&w.characters,slots[.Characters],a) && grown(&w.fluids,slots[.Fluids],a) && grown(&w.fluid_paths,slots[.Fluids],a) &&
        (int(src.hull_high)<=len(w.hulls) || grown(&w.hulls,kept_room(src.hull_high,d.hull_capacity),a))
    if ok && w.fluid_ripples!=nil {ok=grown(&w.fluid_ripples,slots[.Fluids],a)}
    if ok && w.breaking.made {
        ok=grown(&w.breakables,slots[.Breakables],a) && grown(&w.pieces,slots[.Pieces],a) && grown(&w.bonds,slots[.Bonds],a) &&
           grown(&w.piece_hulls,slots[.Pieces],a) && grown(&w.piece_origins,slots[.Pieces],a)
    }
    if !ok {return false}
    for pool in Pool {
        if slots[pool]<=had[pool] || pool>=.Breakables && !w.breaking.made {continue}
        if !grown(&w.stamps[pool],base.chunks_of(slots[pool]),a) {return false}
        // The chunk the pool ended in held some of its slots only: the next copy takes it whole.
        if had[pool]%base.CHUNK!=0 {w.stamps[pool][had[pool]>>base.CHUNK_BITS]=0}
    }
    for &tree,i in w.trees {
        if int(src.trees[i].node_high)<=len(tree.nodes) {continue}
        if !spatial.dynamic_tree_reserve(&tree,max(kept_room(max(src.shape_high,proxies),d.shape_capacity),int(src.trees[i].node_high+1)/2)) {return false}
    }
    return world_state_fits(w,src)
}

// A shape that is not live, or whose geometry is registered in w.
@(private)
shape_geometry_known :: proc "contextless" (w:^World,shape:^Shape) -> bool {
    if shape.generation&1==0 {return true}
    #partial switch shape.type {
    case .Hull: return int(shape.resource)<len(w.hulls) && w.hulls[shape.resource].generation&1!=0
    case .Mesh: return int(shape.resource)<len(w.meshes) && w.meshes[shape.resource].generation&1!=0
    case .Heightfield: return int(shape.resource)<len(w.heightfields) && w.heightfields[shape.resource].generation&1!=0
    }
    return true
}

// Hash of the state. Two worlds that were built and stepped alike have equal hashes.
world_hash :: proc(w:^World) -> u64 {
    state:=w.state
    hash:=xxhash.XXH3_64_with_seed(mem.ptr_to_bytes(&state),0)
    for a in state_arrays(w) {
        if a.high==0 {continue}
        hash=xxhash.XXH3_64_with_seed(a.bytes[:int(a.high)*a.info.size],hash)
    }
    for &tree in w.trees {
        head:=[5]i32{tree.root,tree.free_list,tree.node_high,tree.proxy_count,tree.placed}
        hash=xxhash.XXH3_64_with_seed(mem.slice_to_bytes(head[:]),hash)
        if tree.node_high>0 {hash=xxhash.XXH3_64_with_seed(mem.slice_to_bytes(tree.nodes[:tree.node_high]),hash)}
    }
    return hash
}

// The first place where the states of two worlds differ, what world_hash hashes: the type of the element
// (one of the state arrays, Tree_Node or Dynamic_Tree for a tree, World_State), its slot (the tree for
// Dynamic_Tree), the path of the field, written into buf, and its value in each world, which points into it.
World_Diff :: struct {type:typeid,slot:i32,field:string,a,b:any}

// Where a and b first differ, to find what broke determinism or a copy. Arrays come first, by slot, then the
// trees, then the counters, which also tell slots that only one world uses.
world_diff :: proc(a,b:^World,buf:[]byte) -> (diff:World_Diff,differ:bool) {
    path:=strings.builder_from_bytes(buf)
    other:=state_arrays(b)
    for x,i in state_arrays(a) {
        size:=x.info.size
        if at,found:=first_difference(x.bytes[:int(min(x.high,other[i].high))*size],other[i].bytes);found {
            return value_diff(&x.bytes[at/size*size],&other[i].bytes[at/size*size],x.info,at%size,i32(at/size),&path),true
        }
    }
    for &tree,i in a.trees {
        strings.write_string(&path,i==STATIC_TREE?"static tree":"dynamic tree")
        head:=int(offset_of(spatial.Dynamic_Tree,root))
        heads:=mem.ptr_to_bytes(&tree)[head:int(offset_of(spatial.Dynamic_Tree,proxy_count))+size_of(i32)]
        if at,found:=first_difference(heads,mem.ptr_to_bytes(&b.trees[i])[head:]);found {
            return value_diff(&tree,&b.trees[i],type_info_of(spatial.Dynamic_Tree),head+at,i32(i),&path),true
        }
        nodes:=mem.slice_to_bytes(tree.nodes[:min(tree.node_high,b.trees[i].node_high)])
        if at,found:=first_difference(nodes,mem.slice_to_bytes(b.trees[i].nodes));found {
            size:=size_of(spatial.Tree_Node)
            return value_diff(&nodes[at/size*size],&mem.slice_to_bytes(b.trees[i].nodes)[at/size*size],type_info_of(spatial.Tree_Node),at%size,i32(at/size),&path),true
        }
        strings.builder_reset(&path)
    }
    if at,found:=first_difference(mem.ptr_to_bytes(&a.state),mem.ptr_to_bytes(&b.state));found {
        return value_diff(&a.state,&b.state,type_info_of(World_State),at,0,&path),true
    }
    return
}

// The first byte of x that differs from y, compared a block at a time.
@(private)
first_difference :: proc(x,y:[]byte) -> (at:int,found:bool) {
    BLOCK :: 4096
    for start:=0;start<len(x);start+=BLOCK {
        end:=min(start+BLOCK,len(x))
        if mem.compare(x[start:end],y[start:end])==0 {continue}
        for k in start..<end {if x[k]!=y[k] {return k,true}}
    }
    return
}

// The innermost field of two values of a type that holds the byte at offset, its path written into path.
@(private)
value_diff :: proc(a,b:rawptr,info:^runtime.Type_Info,offset:int,slot:i32,path:^strings.Builder) -> World_Diff {
    type:=info.id
    info,offset:=info,offset
    at:=0
    walk: for {
        #partial switch v in runtime.type_info_base(info).variant {
        case ^runtime.Type_Info_Struct:
            for i in 0..<int(v.field_count) {
                start:=int(v.offsets[i])
                if offset<start || offset>=start+v.types[i].size {continue}
                strings.write_byte(path,'.')
                strings.write_string(path,v.names[i])
                info,offset,at=v.types[i],offset-start,at+start
                continue walk
            }
            // Padding between fields: the byte itself.
            strings.write_string(path," padding")
            info,at=type_info_of(u8),at+offset
            break walk
        case ^runtime.Type_Info_Array:
            i:=offset/v.elem_size
            strings.write_byte(path,'[');strings.write_int(path,i);strings.write_byte(path,']')
            info,offset,at=v.elem,offset-i*v.elem_size,at+i*v.elem_size
        case ^runtime.Type_Info_Enumerated_Array:
            i:=offset/v.elem_size
            strings.write_byte(path,'[');strings.write_int(path,i);strings.write_byte(path,']')
            info,offset,at=v.elem,offset-i*v.elem_size,at+i*v.elem_size
        case:
            break walk
        }
    }
    return {type,slot,strings.to_string(path^),any{rawptr(uintptr(a)+uintptr(at)),info.id},any{rawptr(uintptr(b)+uintptr(at)),info.id}}
}
