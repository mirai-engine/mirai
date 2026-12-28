package mirai_physics

import "base:intrinsics"
import cmath "core:math"
import "core:mem"
import "core:slice"
import "mirai:std/spatial"
import math "mirai:std/math"

// Flat open-addressed hash table mapping canonical shape pairs (min<<32 | max) to contact slots.
// Scratch outside snapshots; rebuilt lazily when a state copy replaced contacts.
@(private)
Pair_Entry :: struct {
    key:u64,     // 0 when empty; live shape indices satisfy min < max so key is never 0
    contact:i32, // slot in World.contacts
    hash:u32,
}

@(private)
Pair_Set :: struct {
    entries:[]Pair_Entry, // power-of-two length >= max(32, 2*contact_capacity)
    mask:u32,
    dirty:bool,
}

@(private)
pair_set_init :: proc(ps:^Pair_Set,contact_capacity:int,a:mem.Allocator) -> bool {
    ps^={}
    cap:=32
    target:=max(32,2*contact_capacity)
    for cap<target {cap<<=1}
    entries,err:=make([]Pair_Entry,cap,a)
    if err!=nil {return false}
    ps.entries=entries
    ps.mask=u32(cap-1)
    return true
}

@(private)
pair_set_destroy :: proc(ps:^Pair_Set,a:mem.Allocator) {
    delete(ps.entries,a)
    ps^={}
}

@(private)
pair_set_key :: #force_inline proc "contextless" (a,b:i32) -> u64 {
    return u64(u32(min(a,b)))<<32|u64(u32(max(a,b)))
}

@(private)
pair_set_hash :: #force_inline proc "contextless" (key:u64) -> u32 {
    x:=key
    x~=x>>33
    x*=0xff51afd7ed558ccd
    x~=x>>33
    x*=0xc4ceb9fe1a85ec53
    return u32(x~(x>>33))
}

@(private)
pair_set_find :: #force_inline proc "contextless" (ps:^Pair_Set,shape_a,shape_b:i32) -> i32 #no_bounds_check {
    if len(ps.entries)==0 {return -1}
    key:=pair_set_key(shape_a,shape_b)
    mask:=ps.mask
    slot:=pair_set_hash(key)&mask
    entries:=ps.entries
    for {
        entry:=entries[slot]
        if entry.key==0 {return -1}
        if entry.key==key {return entry.contact}
        slot=(slot+1)&mask
    }
}

@(private)
pair_set_insert :: #force_inline proc "contextless" (ps:^Pair_Set,shape_a,shape_b,contact_index:i32) #no_bounds_check {
    if len(ps.entries)==0 {return}
    key:=pair_set_key(shape_a,shape_b)
    h:=pair_set_hash(key)
    mask:=ps.mask
    slot:=h&mask
    entries:=ps.entries
    for entries[slot].key!=0 && entries[slot].key!=key {slot=(slot+1)&mask}
    entries[slot]={key,contact_index,h}
}

@(private)
pair_set_remove :: proc "contextless" (ps:^Pair_Set,shape_a,shape_b:i32) #no_bounds_check {
    if len(ps.entries)==0 {return}
    key:=pair_set_key(shape_a,shape_b)
    mask:=ps.mask
    i:=pair_set_hash(key)&mask
    entries:=ps.entries
    for {
        if entries[i].key==0 {return}
        if entries[i].key==key {break}
        i=(i+1)&mask
    }
    entries[i]={}
    // Backward-shift deletion keeps probe chains compact without tombstones.
    j:=i
    for {
        j=(j+1)&mask
        if entries[j].key==0 {break}
        k:=entries[j].hash&mask
        if i<=j?(i<k && k<=j):(i<k || k<=j) {continue}
        entries[i]=entries[j]
        entries[j]={}
        i=j
    }
}

@(private)
pair_set_sync :: #force_inline proc "contextless" (w:^World) {
    if !w.step.pair_set.dirty {return}
    pair_set_rebuild(w)
}

@(private)
pair_set_rebuild :: proc "contextless" (w:^World) #no_bounds_check {
    ps:=&w.step.pair_set
    mem.zero_slice(ps.entries)
    for i in 0..<w.contact_high {
        c:=&w.contacts[i]
        if c.shape_b>=0 {pair_set_insert(ps,c.shape_a,c.shape_b,i)}
    }
    ps.dirty=false
}

@(private) bit_set_on :: #force_inline proc "contextless" (bits:[]u64,index:i32) #no_bounds_check {bits[index>>6]|=1<<u64(index&63)}
@(private) bit_set_off :: #force_inline proc "contextless" (bits:[]u64,index:i32) #no_bounds_check {bits[index>>6]&~=1<<u64(index&63)}
@(private) bit_set_has :: #force_inline proc "contextless" (bits:[]u64,index:i32) -> bool #no_bounds_check {return bits[index>>6]&(1<<u64(index&63))!=0}

// Makes Step.awake_contacts again after a copy of the state.
@(private)
awake_contacts_sync :: proc "contextless" (w:^World) #no_bounds_check {
    st:=&w.step
    if !st.awake_contacts_stale {return}
    st.awake_contacts_stale=false
    mem.zero_slice(st.awake_contacts)
    for &c,i in w.contacts[:w.contact_high] {
        if c.shape_b>=0 && .Awake in (w.bodies[c.body_a].flags+w.bodies[c.body_b].flags) {bit_set_on(st.awake_contacts,i32(i))}
    }
}

@(private)
contact_mix_material :: proc "contextless" (w:^World,contact:^Contact) {
    a,b:=&w.shapes[contact.shape_a],&w.shapes[contact.shape_b]
    stamp(w,contact)
    contact.friction=cmath.sqrt(a.friction*b.friction)
    contact.restitution=max(a.restitution,b.restitution)
    contact.rolling_resistance=max(a.rolling_resistance,b.rolling_resistance)
}

// Links a new contact between two shapes of different bodies. The shape of the higher type is A, so
// the narrow phase needs one routine per unordered pair of types.
@(private)
contact_create :: proc(w:^World,shape_a,shape_b:i32) -> i32 {
    pair_set_sync(w)
    index:=w.contact_free
    if index>=0 {
        w.contact_free=w.contacts[index].shape_a
    } else if int(w.contact_high)<len(w.contacts) {
        index=w.contact_high
        w.contact_high+=1
    } else {
        w.stats.contact_capacity_exhausted+=1
        return -1
    }
    w.contact_count+=1
    a,b:=shape_a,shape_b
    if w.shapes[a].type<w.shapes[b].type || (w.shapes[a].type==w.shapes[b].type && a>b) {a,b=b,a}
    contact:=&w.contacts[index]
    contact^={shape_a=a,shape_b=b,body_a=w.shapes[a].body,body_b=w.shapes[b].body,extra=-1}
    pair_set_insert(&w.step.pair_set,a,b,index)
    if .Awake in (w.bodies[contact.body_a].flags+w.bodies[contact.body_b].flags) {bit_set_on(w.step.awake_contacts,index)}
    bit_set_off(w.step.visited,index)
    if filter_response(w.shapes[a].filter,w.shapes[b].filter)==.Overlap {contact.flags+={.Overlap}}
    contact_mix_material(w,contact)
    if w.shapes[a].type>=.Mesh {
        // A shape can rest on several faces of a mesh: room for more manifolds, if any is left.
        if block:=w.block_free;block>=0 {
            w.block_free=w.blocks[block].next_free
            contact.extra=block
        } else if int(w.block_high)<len(w.blocks) {
            contact.extra=w.block_high
            w.block_high+=1
        } else {
            w.stats.manifold_capacity_exhausted+=1
        }
        if contact.extra>=0 {stamp(w,.Blocks,contact.extra);w.blocks[contact.extra]={};contact.flags+={.Extra}}
    }
    for body_index,side in ([2]i32{contact.body_a,contact.body_b}) {
        body:=&w.bodies[body_index]
        stamp(w,body)
        key:=index<<1|i32(side)
        contact.edges[side]={-1,body.contact_list}
        if body.contact_list>=0 {stamp(w,.Contacts,body.contact_list>>1);w.contacts[body.contact_list>>1].edges[body.contact_list&1].prev=key}
        body.contact_list=key
        body.contact_count+=1
    }
    return index
}

@(private)
contact_destroy :: proc(w:^World,index:i32,wake:=true) {
    pair_set_sync(w)
    contact:=&w.contacts[index]
    pair_set_remove(&w.step.pair_set,contact.shape_a,contact.shape_b)
    if contact.flags&{.Touching,.Overlap}=={.Touching} {island_unlink(w,contact.body_a,contact.body_b)}
    if wake && contact.flags&{.Touching,.Overlap}=={.Touching} {
        for body_index in ([2]i32{contact.body_a,contact.body_b}) {
            body:=&w.bodies[body_index]
            // One without an island is changing type (body_set_type), which wakes it.
            if body.type!=.Static && .Awake not_in body.flags && body.island>=0 {body_wake(w,body_index)}
        }
    }
    for body_index,side in ([2]i32{contact.body_a,contact.body_b}) {
        body:=&w.bodies[body_index]
        stamp(w,body)
        edge:=contact.edges[side]
        if edge.prev>=0 {stamp(w,.Contacts,edge.prev>>1);w.contacts[edge.prev>>1].edges[edge.prev&1].next=edge.next} else {body.contact_list=edge.next}
        if edge.next>=0 {stamp(w,.Contacts,edge.next>>1);w.contacts[edge.next>>1].edges[edge.next&1].prev=edge.prev}
        body.contact_count-=1
    }
    if contact.extra>=0 {
        stamp(w,.Blocks,contact.extra)
        w.blocks[contact.extra].next_free=w.block_free
        w.block_free=contact.extra
    }
    stamp(w,contact)
    contact^={shape_a=w.contact_free,shape_b=-1,extra=-1}
    // Last: the bodies it woke set it.
    bit_set_off(w.step.awake_contacts,index)
    w.contact_free=index
    w.contact_count-=1
}

filter_response :: #force_inline proc "contextless" (a,b:Filter) -> Response {
    if a.group!=0 && a.group==b.group {return .Ignore}
    if (a.block|a.overlap)&b.layers==0 || (b.block|b.overlap)&a.layers==0 {return .Ignore}
    return a.block&b.layers!=0 && b.block&a.layers!=0?.Block:.Overlap
}

@(private)
shapes_should_collide :: proc "contextless" (w:^World,a,b:^Shape) -> bool #no_bounds_check {
    if a.body==b.body || .Ghost in (a.flags+b.flags) {return false}
    response:=filter_response(a.filter,b.filter)
    if response==.Ignore || a.type>=.Mesh && b.type>=.Mesh {return false}
    body_a,body_b:=&w.bodies[a.body],&w.bodies[b.body]
    if .Debris in (body_a.flags+body_b.flags) && ((body_a.type!=.Static && body_b.type!=.Static) || response==.Overlap) {return false}
    if body_a.type!=.Dynamic && body_b.type!=.Dynamic {
        // Without a dynamic body only an overlap against a moving body reports anything.
        if response!=.Overlap || (body_a.type==.Static && body_b.type==.Static) {return false}
    }
    from:=body_a.joint_list
    other:=b.body
    for key:=from;key>=0; {
        joint:=&w.joints[key>>1]
        side:=key&1
        if (side==0?joint.body_b:joint.body_a)==other && .Collide_Connected not_in joint.flags {return false}
        key=joint.edges[side].next
    }
    return true
}

@(private)
contact_find :: proc "contextless" (w:^World,shape_a,shape_b:i32) -> i32 #no_bounds_check {
    if shape_a==shape_b {return -1}
    pair_set_sync(w)
    return pair_set_find(&w.step.pair_set,shape_a,shape_b)
}

@(private) CROSS_SEED_CAPACITY :: 64

@(private)
Pair_Gather :: struct #align(64) {
    w:^World,
    pairs:[]u64,
    count:int,
}

@(private)
pair_visit :: proc(data:rawptr,pairs:[][2]u64) #no_bounds_check {
    g:=(^Pair_Gather)(data)
    w:=g.w
    for pair in pairs {
        a,b:=i32(pair[0]),i32(pair[1])
        if math.aabb_overlaps(w.step.paired[a],w.step.paired[b]) {continue}
        if pair_set_find(&w.step.pair_set,a,b)>=0 {continue}
        if !shapes_should_collide(w,&w.shapes[a],&w.shapes[b]) {continue}
        if g.count<len(g.pairs) {g.pairs[g.count]=pair_set_key(a,b)}
        g.count+=1
    }
}

@(private) PAIR_SEEDS :: 16 // subtrees that a worker takes together
@(private) pair_blocks :: #force_inline proc "contextless" (seeds:int) -> int {return (seeds+PAIR_SEEDS-1)/PAIR_SEEDS}

// Each moved pair belongs to one subtree (its lowest common ancestor) or one cross-tree seed.
@(private)
pairs_task :: proc(data:rawptr,first,last,worker:int) {
    w:=(^World)(data)
    st:=&w.step
    tree:=&w.trees[DYNAMIC_TREE]
    g:=&st.pair_workers[worker]
    own:=pair_blocks(st.self_count)
    for i in first..<last {
        if st.pair_replay {
            g.pairs=st.pairs[st.pair_offsets[i]:st.pair_offsets[i+1]]
            if len(g.pairs)==0 {continue}
            g.count=0
        }
        start:=g.count
        if i<own {
            seeds:[PAIR_SEEDS]spatial.Tree_Node_Pair=---
            internals:=st.dyn_internals[i*PAIR_SEEDS:min((i+1)*PAIR_SEEDS,st.self_count)]
            for index,k in internals {seeds[k]={tree.nodes[index].child1,tree.nodes[index].child2}}
            spatial.dynamic_tree_collide_subtrees(tree,tree,seeds[:len(internals)],st.dyn_moved_bits,st.dyn_moved_bits,g,pair_visit)
        } else {
            seeds:=st.cross_seeds[(i-own)*PAIR_SEEDS:min((i-own+1)*PAIR_SEEDS,st.cross_seed_count)]
            spatial.dynamic_tree_collide_subtrees(tree,&w.trees[STATIC_TREE],seeds,st.dyn_moved_bits,st.static_moved_bits,g,pair_visit)
        }
        if !st.pair_replay {st.pair_offsets[i]=g.count-start}
    }
}

// Worker slices compact in place. If any fills, prefix counts give each block of subtrees its own output
// range on a parallel retry, truncating in tree order even when the contact capacity is exceeded.
@(private)
pairs_gather :: proc(w:^World,self_count:int) -> (total:int,overflow:bool) {
    st:=&w.step
    st.self_count=self_count
    st.pair_replay=false
    capacity,workers:=len(st.pairs),len(st.pair_workers)
    for &g,i in st.pair_workers {
        g={w=w,pairs=st.pairs[i*capacity/workers:(i+1)*capacity/workers]}
    }
    count:=pair_blocks(self_count)+pair_blocks(st.cross_seed_count)
    grain:=clamp(count/(4*workers),1,4)
    world_parallel(w,count,grain,w,pairs_task)
    for &g in st.pair_workers {
        if g.count>len(g.pairs) {
            total=0
            for &offset in st.pair_offsets[:count] {
                offset,total=min(total,capacity),total+offset
            }
            st.pair_offsets[count]=min(total,capacity)
            st.pair_replay=true
            world_parallel(w,count,grain,w,pairs_task)
            return min(total,capacity),total>capacity
        }
        if g.count>0 && raw_data(g.pairs)!=&st.pairs[total] {
            copy(st.pairs[total:],g.pairs[:g.count])
        }
        total+=g.count
    }
    return
}

// Broad phase: new contacts for the shapes that were created or left their fat boxes, followed by an
// incremental rebuild of the moved subtrees of DYNAMIC_TREE.
@(private)
pairs_update :: proc(w:^World) {
    st:=&w.step
    moved:=0
    for i:=w.moved_head;i>=0;i=w.shapes[i].moved_next {
        st.moved[moved]=i
        moved+=1
    }
    if moved==0 {return}
    pair_set_sync(w)
    dyn_tree:=&w.trees[DYNAMIC_TREE]
    static_tree:=&w.trees[STATIC_TREE]
    dyn_internal_count,static_internal_count:=0,0
    dyn_moved_count,static_moved_count:=0,0
    for i in st.moved[:moved] {
        shape:=&w.shapes[i]
        if shape.proxy<0 {continue}
        if w.bodies[shape.body].type==.Static {
            st.static_moved[static_moved_count]=shape.proxy
            static_moved_count+=1
            spatial.dynamic_tree_mark_moved(static_tree,shape.proxy,st.static_moved_bits,st.static_internals,&static_internal_count)
        } else {
            st.dyn_moved[dyn_moved_count]=shape.proxy
            dyn_moved_count+=1
            spatial.dynamic_tree_mark_moved(dyn_tree,shape.proxy,st.dyn_moved_bits,st.dyn_internals,&dyn_internal_count)
        }
    }
    st.cross_seed_count=0
    if dyn_tree.proxy_count>0 && static_tree.proxy_count>0 {
        st.cross_seed_count=spatial.dynamic_tree_gather_cross_seeds(dyn_tree,static_tree,st.dyn_moved_bits,st.static_moved_bits,st.cross_seeds[:])
    }
    total,overflow:=pairs_gather(w,dyn_internal_count)
    // Sorted, the pairs do not depend on the order in which the workers found them.
    slice.sort(st.pairs[:total])
    for pair in st.pairs[:total] {
        if contact_create(w,i32(pair>>32),i32(pair&0xffffffff))<0 {overflow=true}
    }
    // Pairs that did not fit are searched again at the next step.
    if !overflow {
        for i in st.moved[:moved] {
            stamp(w,.Shapes,i)
            w.shapes[i].flags-={.Moved}
            st.paired[i]=w.shapes[i].fat
        }
        w.moved_head=-1
    } else {
        // Nor do they count as found: a contact of theirs may end before they are.
        for i in st.moved[:moved] {st.paired[i]=math.AABB_EMPTY}
    }
    // What the step moved it already rebuilt (proxies_update); this is for what was made or placed since.
    if dyn_tree.placed>0 && dyn_internal_count>=2 {
        spatial.dynamic_tree_rebuild_incremental(dyn_tree,st.dyn_moved_bits,&st.tree_scratch)
    }
    spatial.dynamic_tree_clear_moved(st.dyn_moved[:dyn_moved_count],st.dyn_internals[:dyn_internal_count],st.dyn_moved_bits)
    spatial.dynamic_tree_clear_moved(st.static_moved[:static_moved_count],st.static_internals[:static_internal_count],st.static_moved_bits)
}

// The manifolds of a pair, `xf` shape B in the frame of A, and, without any, how far apart it proved the shapes
// when it knows it, else a gap that is not above the speculative distance.
@(private)
shapes_collide :: proc(w:^World,a,b:^Shape,xf:Transform,speculative:f32,out:^[1+EXTRA_MANIFOLDS]Local_Manifold,sat:^Sat_Cache) -> (count:int,gap:f32) #no_bounds_check {
    m:=&out[0]
    m.count=0
    switch a.type {
    case .Sphere:
        collide_spheres(m,{},a.size.x,xf.p,b.size.x,speculative)
    case .Capsule:
        p,q:=Vec3{0,-a.size.y,0},Vec3{0,a.size.y,0}
        if b.type==.Sphere {
            collide_capsule_sphere(m,p,q,a.size.x,xf.p,b.size.x,speculative)
        } else {
            axis:=q_rotate(xf.q,{0,b.size.y,0})
            collide_capsules(m,p,q,a.size.x,xf.p-axis,xf.p+axis,b.size.x,speculative)
        }
    case .Box,.Hull:
        if a.radius+b.radius>0 {
            gap=collide_rounded(w,m,a,b,xf,speculative,sat)
            break
        }
        storage_a,storage_b:Box_Hull=---,---
        scaled_a,scaled_b:Scaled_Hull=---,---
        hull_a:=a.type==.Box?box_hull(&storage_a,a.size):shape_hull_of(w,a,false,&scaled_a)^
        #partial switch b.type {
        case .Sphere:
            collide_hull_sphere(m,&hull_a,xf.p,b.size.x,speculative)
        case .Capsule:
            axis:=q_rotate(xf.q,{0,b.size.y,0})
            collide_hull_capsule(m,&hull_a,xf.p-axis,xf.p+axis,b.size.x,speculative)
        case .Box,.Hull:
            if a.type==.Box && b.type==.Box {
                gap=collide_boxes(m,a.size,b.size,xf,speculative)
                break
            }
            hull_b:=b.type==.Box?box_hull(&storage_b,b.size):shape_hull_of(w,b,false,&scaled_b)^
            gap=collide_hulls(m,&hull_a,&hull_b,xf,speculative,sat,w.step.avx2)
        }
    case .Cylinder:
        collide_cylinder(w,m,a,b,xf,speculative)
    case .Mesh:
        return mesh_collide(w,&w.meshes[a.resource].mesh,b,xf,speculative,out),0
    case .Heightfield:
        return heightfield_collide(w,&w.heightfields[a.resource].field,b,xf,speculative,out),0
    case .Volume:
        return volume_collide(w,&w.volumes[a.resource].grid,b,xf,speculative,out),0
    }
    return m.count>0?1:0,gap
}

// Carries the impulses of the points that persist: matched by feature id, or else by position on shape A,
// because clipping near-coincident edges names the same point differently from one step to the next.
@(private)
manifold_state_update :: proc "contextless" (state:^Manifold_State,local:^Local_Manifold) #no_bounds_check {
    // Most pairs are apart and were.
    if local.count==0 {
        if state.count!=0 {
            state.count,state.normal=0,{}
            state.friction_impulse,state.twist_impulse,state.rolling_impulse={},0,{}
        }
        state.surface=local.surface
        return
    }
    old:=state^
    state.count=local.count
    state.surface=local.surface
    state.normal=local.normal
    used,matched:[MANIFOLD_MAX_POINTS]bool
    for i in 0..<int(local.count) {
        id:=local.points[i].id
        state.ids[i]=id
        state.points[i]={local.points[i].point,local.points[i].separation}
        state.normal_impulses[i]=0
        for j in 0..<int(old.count) {
            if old.ids[j]==id && !used[j] {
                state.normal_impulses[i]=old.normal_impulses[j]
                used[j],matched[i]=true,true
                break
            }
        }
    }
    for i in 0..<int(local.count) {
        if matched[i] {continue}
        nearest:=-1
        nearest_distance:f32=MATCH_DISTANCE*MATCH_DISTANCE
        for j in 0..<int(old.count) {
            if used[j] {continue}
            if d:=length2(old.points[j].point-local.points[i].point);d<nearest_distance {nearest=j;nearest_distance=d}
        }
        if nearest>=0 {
            state.normal_impulses[i]=old.normal_impulses[nearest]
            used[nearest]=true
        }
    }
    if old.count==0 {
        state.friction_impulse={}
        state.twist_impulse=0
        state.rolling_impulse={}
    }
}

@(private)
manifold_to_world :: proc "contextless" (out:^Manifold,local:^Local_Manifold,xf:Transform) #no_bounds_check {
    out.normal=q_rotate(xf.q,local.normal)
    out.count=local.count
    out.surface=local.surface
    for i in 0..<int(local.count) {out.points[i]={xf_point(xf,local.points[i].point),local.points[i].separation}}
    out.impulses,out.approaches={},{}
}

// How far any point of B may go in the frame of A before the pair collides again. Below the speculative distance
// shapes without points cannot have come to touch. The point under a round shape rolls away from under it, so
// that it goes less.
@(private) CARRY_DISTANCE :: SPECULATIVE_DISTANCE
@(private) CARRY_ROUND_DISTANCE :: 0.001 // m, of its origin, turning no more than CARRY_ROUND_COS
@(private) CARRY_ROUND_COS :: 0.9998477  // cosine of half of 2 degrees
@(private) CARRY_COS :: 0.5 // a null rotation carries nothing

// Whether the narrow phase of a pair at `relative` still holds, as narrow_group does it.
@(private)
pair_carries :: #force_inline proc "contextless" (contact:^Contact,b:^Shape,xf_b,relative:Transform) -> bool {
    old:=contact.relative
    cosine:=abs(q_dot(relative.q,old.q))
    if .Special in contact.flags {
        return cosine>=CARRY_ROUND_COS && length2(relative.p-old.p)<=CARRY_ROUND_DISTANCE*CARRY_ROUND_DISTANCE
    }
    if cosine<CARRY_COS {return false}
    half:=0.5*(b.fat.max-b.fat.min)
    center:=xf_inv_point(xf_b,b.fat.min+half)
    travel:=length(xf_point(relative,center)-xf_point(old,center))
    return travel+2*cmath.sqrt(max(1-cosine*cosine,0))*length(half)<CARRY_DISTANCE
}

// The manifolds of the last narrow phase with B at `relative` in the frame of A: each point keeps its place on
// A and its place on B moves with B, so the separation follows the motion along the normal.
@(private)
manifolds_carry :: proc "contextless" (w:^World,contact:^Contact,relative:Transform,out:^[1+EXTRA_MANIFOLDS]Local_Manifold,count:int) #no_bounds_check {
    move:=xf_mul(relative,xf_inv(contact.relative))
    for m in 0..<count {
        state:=m==0?&contact.manifold:&w.blocks[contact.extra].manifolds[m-1]
        local:=&out[m]
        local.normal,local.count,local.surface=state.normal,state.count,state.surface
        for i in 0..<int(state.count) {
            half:=0.5*state.points[i].separation*state.normal
            on_a,on_b:=state.points[i].point-half,xf_point(move,state.points[i].point+half)
            local.points[i]={0.5*(on_a+on_b),dot(on_b-on_a,state.normal),state.ids[i]}
        }
    }
}

// Narrow phase of one contact. Writes only to the contact and its manifolds, so contacts update in parallel.
@(private)
contact_update :: proc(w:^World,index:i32,may_carry:bool) #no_bounds_check {
    contact:=&w.contacts[index]
    a,b:=&w.shapes[contact.shape_a],&w.shapes[contact.shape_b]
    stamp(w,contact)
    if contact.extra>=0 {stamp(w,.Blocks,contact.extra)}
    contact.flags-={.Started,.Stopped,.Disjoint,.Special}
    if .Special in (a.flags+b.flags) {contact.flags+={.Special}}
    was_touching:=.Touching in contact.flags
    if !math.aabb_overlaps(a.fat,b.fat) {
        contact.flags+={.Disjoint}
        if was_touching {contact.flags=contact.flags-{.Touching}+{.Stopped}}
        return
    }
    body_a,body_b:=&w.bodies[contact.body_a],&w.bodies[contact.body_b]
    xf_a:=shape_transform_of(w,a)
    xf_b:=shape_transform_of(w,b)
    overlap:=.Overlap in contact.flags
    locals:[1+EXTRA_MANIFOLDS]Local_Manifold=---
    speculative:f32=SPECULATIVE_DISTANCE
    if .Character in (body_a.flags+body_b.flags) {speculative+=length(body_b.linear_velocity-body_a.linear_velocity)*w.step.dt}
    relative:=xf_inv_mul(xf_a,xf_b)
    // Jolt's body pair cache: a pair that barely moved since its last narrow phase keeps its manifolds,
    // moved with B. What the narrow phase decides beyond geometry (overlaps, one-way shapes, characters, twins
    // and cuts) always collides.
    carry:=!overlap && w.cut_count==0 && (a.flags+b.flags)&{.One_Way,.Twin}=={} && .Character not_in (body_a.flags+body_b.flags)
    count:int
    if carry && may_carry && pair_carries(contact,b,xf_b,relative) {
        count=int(contact.manifold_count)
        manifolds_carry(w,contact,relative,&locals,count)
        contact.flags+={.Carried}
    } else {
        gap:f32
        count,gap=shapes_collide(w,a,b,relative,overlap?0:speculative,&locals,&contact.sat)
        // Only the triangles of a mesh or a heightfield name their surface.
        if a.type<.Mesh {for &local in locals[:count] {local.surface=0}}
        contact.relative=carry?relative:{}
        contact.gap=carry && count==0?gap:0
        contact.flags-={.Carried}
    }
    if count>0 && (w.cut_count>0 || .Twin in (a.flags+b.flags)) {count=manifolds_cut(w,contact,a,b,xf_a,&locals,count)}
    // A shape that meets a one-way shape from its back goes through it for as long as the two touch.
    if count>0 && !overlap && .One_Way in (a.flags+b.flags) {
        if .Pass in contact.flags || !was_touching && !one_way_blocks(a,b,xf_a,xf_b,&locals[0],body_b.linear_velocity-body_a.linear_velocity,w.step.dt) {
            contact.flags+={.Pass}
            count=0
        }
    } else if count==0 {
        contact.flags-={.Pass}
    }
    if overlap {
        contact.manifold_count=0
        contact.manifold.count=0
    } else {
        if count>1 && contact.extra<0 {count=1}
        contact.manifold_count=i32(count)
        if count==0 {locals[0].count,locals[0].surface=0,0}
        // A contact of a copy of a twin is solved in the frame of the body of the copy.
        frame:=xf_a
        if .Twin in (a.flags+b.flags) {frame=xf_mul(xf_inv(contact_through(w,contact)),xf_a)}
        carried:=.Carried in contact.flags
        if !carried {manifold_state_update(&contact.manifold,&locals[0])}
        manifold_to_world(&w.manifolds[index],&locals[0],frame)
        if contact.extra>=0 {
            block:=&w.blocks[contact.extra]
            for i in 1..=EXTRA_MANIFOLDS {
                if i>=count {locals[i].count,locals[i].surface=0,0}
                if !carried {manifold_state_update(&block.manifolds[i-1],&locals[i])}
                manifold_to_world(&w.extra_manifolds[contact.extra][i-1],&locals[i],frame)
            }
        }
    }
    touching:=count>0
    if touching {contact.flags+={.Touching}} else {contact.flags-={.Touching}}
    if touching && !was_touching {contact.flags+={.Started}}
    if !touching && was_touching {contact.flags+={.Stopped}}
}

@(private) ONE_WAY_COS :: 0.7    // the normal of a contact leans at least this much toward the open side of a one-way shape
@(private) ONE_WAY_DEPTH :: 0.05 // m besides what they closed in the last step: deeper, they came in through the back or the side

// Whether two shapes that begin to touch meet each one-way shape among them from the side it blocks.
// `relative` is the velocity of B less that of A.
@(private)
one_way_blocks :: proc "contextless" (a,b:^Shape,xf_a,xf_b:Transform,local:^Local_Manifold,relative:Vec3,dt:f32) -> bool #no_bounds_check {
    normal:=q_rotate(xf_a.q,local.normal)
    depth:=ONE_WAY_DEPTH+max(-dot(relative,normal),0)*dt
    for i in 0..<int(local.count) {
        if local.points[i].separation< -depth {return false}
    }
    if .One_Way in a.flags && dot(normal,q_rotate(xf_a.q,UP))<ONE_WAY_COS {return false}
    if .One_Way in b.flags && dot(normal,q_rotate(xf_b.q,UP))> -ONE_WAY_COS {return false}
    return true
}

// Whether a bullet that moves by `motion` relative to a one-way shape comes at it from the back, or is going
// through it already: then it does not stop there.
@(private)
one_way_passes :: proc "contextless" (w:^World,contact:i32,one_way:^Shape,motion:Vec3) -> bool {
    if .One_Way not_in one_way.flags {return false}
    if contact>=0 && .Pass in w.contacts[contact].flags {return true}
    return dot(motion,q_rotate(shape_transform_of(w,one_way).q,UP))>=0
}


@(private)
contact_handles :: proc(w:^World,contact:^Contact) -> (shape_a,shape_b:Shape_Handle,body_a,body_b:Body_Handle) {
    return shape_handle(w,contact.shape_a),shape_handle(w,contact.shape_b),body_handle(w,contact.body_a),body_handle(w,contact.body_b)
}

// The user data of two shapes and of their bodies, and the same seen from the second shape.
@(private)
event_users :: proc "contextless" (w:^World,shape_a,shape_b:i32) -> (users,swapped:Event_Users) #no_bounds_check {
    a,b:=&w.shapes[shape_a],&w.shapes[shape_b]
    users={w.bodies[a.body].user_data,w.bodies[b.body].user_data,a.user_data,b.user_data}
    return users,{users.body_b,users.body_a,users.shape_b,users.shape_a}
}

// Whether two bodies overlap by another pair of shapes of the same users as those of contact: the pieces of
// one sensor (an outline, a hull of several pieces) are one overlap, which begins with the first pair and
// ends with the last. Of pairs that begin, or end, in the same step, the first in the contacts speaks.
@(private)
overlap_shared :: proc "contextless" (w:^World,contact:^Contact,ending:bool) -> bool #no_bounds_check {
    users:=[2]u64{w.shapes[contact.shape_a].user_data,w.shapes[contact.shape_b].user_data}
    self:=(uintptr(contact)-uintptr(&w.contacts[0]))/size_of(Contact)
    for key:=w.bodies[contact.body_a].contact_list;key>=0; {
        other:=&w.contacts[key>>1]
        earlier:=uintptr(key>>1)<self
        key=other.edges[key&1].next
        if other==contact || .Overlap not_in other.flags {continue}
        pair:=[2]u64{w.shapes[other.shape_a].user_data,w.shapes[other.shape_b].user_data}
        if pair!=users && pair!=users.yx {continue}
        if .Touching in other.flags && (ending || .Started not_in other.flags || earlier) {return true}
        if ending && .Stopped in other.flags && earlier {return true}
    }
    return false
}

@(private)
contact_end_events :: proc(w:^World,contact:^Contact) {
    if .Debris in (w.bodies[contact.body_a].flags+w.bodies[contact.body_b].flags) {return}
    shape_a,shape_b,body_a,body_b:=contact_handles(w,contact)
    users,swapped:=event_users(w,contact.shape_a,contact.shape_b)
    if .Overlap in contact.flags {
        if overlap_shared(w,contact,true) {return}
        event_push(w,w.events.overlap_end,3,Overlap_Event{shape_a,shape_b,body_a,body_b,false,users})
        event_push(w,w.events.overlap_end,3,Overlap_Event{shape_b,shape_a,body_b,body_a,false,swapped})
    } else {
        event_push(w,w.events.contact_end,1,Contact_End_Event{shape_a,shape_b,body_a,body_b,users})
    }
}

// A contact stopped touching: its end events, and its island may have come apart.
@(private)
contact_stopped :: proc(w:^World,contact:^Contact) {
    contact_end_events(w,contact)
    if .Overlap not_in contact.flags {island_unlink(w,contact.body_a,contact.body_b)}
}

// Narrow phase of the step: updates every contact with an awake body, in the order of their slots, which is that
// of memory, then applies in order the consequences that touch shared state: events, wake-ups and the removal of
// separated pairs.
@(private)
contacts_update :: proc(w:^World) #no_bounds_check {
    st:=&w.step
    awake_contacts_sync(w)
    count:=0
    words:=(int(w.contact_high)+63)/64
    for word,k in st.awake_contacts[:words] {
        st.visited[k]=word
        for bits:=word;bits!=0;bits&=bits-1 {
            st.active[count]=i32(k*64)+i32(intrinsics.count_trailing_zeros(bits))
            count+=1
        }
    }
    world_parallel(w,count,NARROW_GRAIN,w,st.avx2?narrow_avx2_task:narrow_task)
    st.woken_count=0
    kept,carried:=0,0
    for i,k in st.active[:count] {
        result:=st.narrowed[k]
        carried+=int(.Carried in result.flags)
        if result.flags&{.Stopped,.Disjoint}!={} {
            contact:=&w.contacts[i]
            if .Stopped in contact.flags {contact_stopped(w,contact)}
            if .Disjoint in contact.flags {
                contact_destroy(w,i,false)
                continue
            }
        }
        st.active[kept],st.narrowed[kept]=i,result
        kept+=1
        if result.flags&{.Started,.Overlap}=={.Started,.Overlap} {
            contact:=&w.contacts[i]
            if !overlap_shared(w,contact,false) {
                shape_a,shape_b,body_a,body_b:=contact_handles(w,contact)
                users,swapped:=event_users(w,contact.shape_a,contact.shape_b)
                event_push(w,w.events.overlap_begin,2,Overlap_Event{shape_a,shape_b,body_a,body_b,false,users})
                event_push(w,w.events.overlap_begin,2,Overlap_Event{shape_b,shape_a,body_b,body_a,false,swapped})
            }
        }
        // body_wake lists who woke.
        if result.wakes==1 {body_wake(w,result.body_a)}
        if result.wakes==2 {body_wake(w,result.body_b)}
    }
    // The contacts of the islands woken here were skipped above: their manifolds are stale.
    for body_index in st.woken[:st.woken_count] {
        for key:=w.bodies[body_index].contact_list;key>=0; {
            index:=key>>1
            contact:=&w.contacts[index]
            key=contact.edges[key&1].next
            if bit_set_has(st.visited,index) {continue}
            contact_update(w,index,true)
            if .Stopped in contact.flags {contact_stopped(w,contact)}
            if .Disjoint in contact.flags {
                contact_destroy(w,index,false)
                continue
            }
            bit_set_on(st.visited,index)
            st.active[kept],st.narrowed[kept]=index,narrow_result(w,contact)
            carried+=int(.Carried in contact.flags)
            kept+=1
        }
    }
    st.active_count=kept
    w.stats.carried_contacts=carried
}
