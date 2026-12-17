package mirai_physics

import "base:runtime"
import "core:mem"
import "mirai:std/base"
import "mirai:std/geom"
import math "mirai:std/math"

// Breakable bodies: a breakable is made of convex pieces held by bonds. Its pieces are shapes of the
// world, tagged with their slot, whose hits damage them at the end of the step that raised them; what
// comes off becomes new bodies. Its pools are state of the world: a snapshot, a restore and a copy take
// them with the bodies. They are made with the first breakable, so a world that breaks nothing holds none.
//
// Strain is a speed: an impact strains the bonds of the piece it hit by the speed change it asks of that
// piece beyond the speed that does no damage, and a bond breaks when its strain reaches its strength. A cup
// and a block of stone made of as many pieces break alike when they fall from the same height.

Breakable_Handle :: distinct base.Handle

Breakable_Desc :: struct {
    mesh:geom.Mesh,        // closed, in the frame of the breakable
    sites:[]Vec3,          // Voronoi sites in that frame: one piece each (geom.sites_generate fills them)
    anchors:[]Aabb,        // in that frame, up to BREAKABLE_ANCHOR_CAPACITY: the pieces that reach into one are fixed to the static world
    position:Vec3,
    rotation:Quat,         // zero means identity
    density:f32,           // kg/m3
    friction,restitution:f32,
    gravity_scale:f32,
    kinematic:bool,
    filter:Filter,
    strength:f32,          // m/s of strain a bond takes before it breaks
    impact_damage:bool,
    min_impact_speed:f32,  // m/s of approach below which a contact does no damage
    brittleness:f32,       // 0 to 1: share of the strain left over by a bond that breaks that goes on to the other bonds of its two pieces, by their area
    debris_ticks:u32,      // steps a piece of debris lasts; zero keeps it
    fracture:^geom.Fracture, // the mesh already fractured by whoever also needs its pieces: mesh and sites are not read
    piece_anchors:[]bool,
    bond_strength:[]f32,   // m/s, one per connection of the fracture; zero takes strength
    user_data:u64,         // of the bodies and shapes of the breakable
}

BREAKABLE_DESC_DEFAULT :: Breakable_Desc{
    rotation=QUAT_IDENTITY,density=1000,friction=0.6,gravity_scale=1,filter=FILTER_DEFAULT,
    strength=8,impact_damage=true,min_impact_speed=4,brittleness=0.25,debris_ticks=480,
}

Breakable_Error :: enum {None,Invalid_Desc,Invalid_Mesh,No_Pieces,Capacity,Out_Of_Memory}

BREAKABLE_ANCHOR_CAPACITY :: 4
PIECE_HULL_VERTICES :: 32 // most vertices of the hull of a piece
DEBRIS_SHARE :: 0.05      // a group that comes off with less than this share of the volume of its breakable is debris

// What a body that comes off a breakable loses of its motion, so that rubble settles and sleeps.
@(private) FRAGMENT_LINEAR_DAMPING :: 0.05
@(private) FRAGMENT_ANGULAR_DAMPING :: 0.2
@(private) FRAGMENT_SLEEP_THRESHOLD :: 0.1 // m/s

// What a breakable can need from its pools or from the world after it was made.
Break_Capacity :: enum u8 {Pieces,Hulls,Bonds,Shapes,Bodies}
Break_Capacities :: bit_set[Break_Capacity;u8]

Break_Kind :: enum u32 {
    Damage, // explicit: strains the bonds around the point and throws what comes off
    Impact, // the same, caused by a contact of the step; only what leaves a static body is thrown
    Slice,  // cut by the plane through the point
    Weaken,
    Remove,
}

// Where a strain reaches, in the world: a sphere, or a box when half_extents is not zero. Its weight is
// that of a volume: 1 inside, rising from 0 at the border over `blend` meters when there is one.
Break_Region :: struct {
    point:Vec3,
    radius:f32,
    half_extents:Vec3,
    rotation:Quat, // zero means identity
    blend:f32,
}

// What breaks a breakable, small enough to send: applying it to an equal world gives an equal result.
Break_Event :: struct {
    breakable:Breakable_Handle,
    tick:u32,     // of the world when it was applied
    piece:i32,    // id of a piece: only the body that holds it is damaged or cut. -1: every body of the breakable
    using region:Break_Region, // of a strain; point is also where the plane of a slice goes through
    vector:Vec3,  // impulse in N s, or the normal of the plane of a slice
    kind:Break_Kind,
    strain:f32,   // m/s, independent of the impulse
}
#assert(size_of(Break_Event)==88)

Piece_Flag :: enum u32 {
    Anchor, // fixed to the static world
    Debris,
    Gone,   // expired, or replaced by the two halves of a cut
}
Piece_Flags :: bit_set[Piece_Flag;u32]

@(private)
Piece :: struct {
    shape:Shape_Handle,
    hull:Hull_Handle,
    expire:u64,   // tick at which a debris piece disappears; max: never
    center:Vec3,  // center of mass in the frame of the breakable, which is the frame of every body it becomes
    volume:f32,
    breakable:i32,
    next:i32,
    flags:Piece_Flags,
    group:u32,    // which body of the breakable it is on: 0 the one it was created as, else the revision that made the body
}
#assert(size_of(Piece)==56)

@(private) Bond_Flag :: enum u32 {Broken}
@(private) Bond_Flags :: bit_set[Bond_Flag;u32]

@(private)
Bond :: struct {
    a,b:i32,      // piece slots
    next:i32,
    flags:Bond_Flags,
    area:f32,     // m2 of the face the pieces share
    strain:f32,   // m/s taken
    center:Vec3,  // in the frame of the breakable
    strength:f32, // m/s
}
#assert(size_of(Bond)==40)

@(private) Breakable_Flag :: enum u32 {
    Anchored,Impact_Damage,
    Held, // it holds each body that is not static (break_hold): they neither take hits nor expire
}
@(private) Breakable_Flags :: bit_set[Breakable_Flag;u32]

@(private)
Breakable :: struct {
    user_data:u64,
    body:Body_Handle, // the body it was created as
    piece_list,piece_tail,piece_count:i32,
    bond_list,bond_tail,bond_count:i32,
    density,friction,restitution:f32,
    gravity_scale:f32,
    strength,min_impact_speed,brittleness:f32,
    debris_volume:f32, // m3: DEBRIS_SHARE of the volume of its pieces when it was made
    debris_ticks:u32,
    flags:Breakable_Flags,
    filter:Filter,
    anchors:[BREAKABLE_ANCHOR_CAPACITY]Aabb,
    anchor_count:i32,
    revision:u32,     // changes of its pieces: every group that left, every cut, every piece removed
    generation:u32,   // odd while the slot is in use
    next_free:i32,
    version:u32,      // changes of what breakable_state_write writes, the passing of time aside
    lost_events:u32,  // cumulative, including events lost before this tick
}
#assert(size_of(Breakable)==224)

Piece_Info :: struct {
    id:i32,             // its slot, stable while it lives: a state that undoes its cut gives the slot to another piece
    body:Body_Handle,   // null once the piece is gone
    shape:Shape_Handle,
    center:Vec3,        // in the frame of the body
    volume:f32,
    flags:Piece_Flags,
    group:u32,          // id of its body among those of the breakable: 0 is the one it was created as. The same wherever the same events were applied
    source:i32,         // piece of the fracture it is; -1 for a half of a cut
    parent:i32,         // id of the piece it was cut from; -1 for a piece of the fracture
    cut_normal:Vec3,    // plane of that cut in the frame of the body: the half in front, when front
    cut_offset:f32,
    front:bool,
}

@(private)
Break_Scratch :: struct {
    made:bool,                 // the pools exist, and in a world that steps this scratch does
    tick:u64,                  // of the world, for the change that runs
    parent,group,source:[]i32, // per piece slot
    body:[]Body_Handle,        // per piece slot: the body it is on, or is to be on; zero out of the world
    made_body,from:[]Body_Handle, // per piece slot: the body a group that leaves is made, and the one it leaves
    firsts:[]i32,              // one piece of each body of a breakable
    ids:[]u32,
    volume:[]f32,
    anchored:[]bool,
    side:[]i8,
    keeper:[]i32,              // per body slot
    marks:[]u32,               // per body slot: equal to mark for the bodies taken in the pass under way
    mark:u32,
    changed:[]bool,            // per body slot: its shapes changed and its mass waits for settle
    changed_list:[]Body_Handle,
    changed_count:int,
    spread:[][2]f32,           // per piece slot, while a crack runs: area of its unbroken bonds, and strain per m2 that reaches them
    // The unbroken bonds of each piece of the breakable that a damage runs on: links[link_first[p]:][:link_count[p]].
    link_first,link_count:[]i32, // per piece slot
    links:[]i32,               // bond slots, two per bond
    bond_marks:[]u32,          // per bond slot: equal to bond_mark for the bonds a wave of a crack reached
    bond_mark:u32,
    hits:[]Break_Event,
    batched:[]Break_Event,     // the hits of a step by breakable, in their order
    batch_first:[]i32,         // per breakable slot, and one past the last: where its hits begin in batched
    lost:[]u32,                // per breakable slot, since the last step began: events that did not fit
    refused:[]Break_Capacities, // and the capacities that refused it something
    // What a cut builds its halves with, kept from one cut to the next.
    slicer:geom.Slicer,
    buffers:[3]geom.Mesh_Buffer,
    counts,indices:[dynamic]u8,
}

// Where the piece of a slot came from. Outside the state, like its hull: a slot is rewritten only by the
// piece that repeats the one it held.
@(private)
Piece_Origin :: struct {
    source,parent:i32,
    plane:Vec3,
    offset:f32,
    front:bool,
}

@(private) SLICE_TOLERANCE :: 1e-4 // m within which a piece is on one side of a cut

@(private) body_slot :: #force_inline proc "contextless" (h:Body_Handle) -> i32 {return i32(base.handle_index(base.Handle(h)))}

// The pools of the breakables and, in a world that steps, their scratch and events: made with the first
// breakable and with the state of a world that has them. A transaction that allocates; false without memory.
@(private)
breakables_make :: proc(w:^World) -> bool {
    s:=&w.breaking
    if s.made {return true}
    d:=w.desc
    a:=w.allocator
    ok:=true
    alloc :: proc($T:typeid,count:int,a:mem.Allocator,ok:^bool) -> []T {
        if count<=0 {return nil}
        slice,error:=make([]T,count,a)
        if error!=nil {ok^=false}
        return slice
    }
    w.breakables=alloc(Breakable,d.breakable_capacity,a,&ok)
    w.pieces=alloc(Piece,d.piece_capacity,a,&ok)
    w.bonds=alloc(Bond,d.bond_capacity,a,&ok)
    w.piece_hulls=alloc(Hull_Handle,d.piece_capacity,a,&ok)
    w.piece_origins=alloc(Piece_Origin,d.piece_capacity,a,&ok)
    w.stamps[.Breakables]=alloc(u64,base.chunks_of(d.breakable_capacity),a,&ok)
    w.stamps[.Pieces]=alloc(u64,base.chunks_of(d.piece_capacity),a,&ok)
    w.stamps[.Bonds]=alloc(u64,base.chunks_of(d.bond_capacity),a,&ok)
    if !w.kept {
        pieces,bonds,bodies:=d.piece_capacity,d.bond_capacity,d.body_capacity
        w.events.breaks=alloc(Break_Event,d.event_capacity,a,&ok)
        s.parent=alloc(i32,pieces,a,&ok)
        s.group=alloc(i32,pieces,a,&ok)
        s.source=alloc(i32,pieces,a,&ok)
        s.firsts=alloc(i32,pieces,a,&ok)
        s.body=alloc(Body_Handle,pieces,a,&ok)
        s.made_body=alloc(Body_Handle,pieces,a,&ok)
        s.from=alloc(Body_Handle,pieces,a,&ok)
        s.ids=alloc(u32,max(pieces,bonds),a,&ok)
        s.volume=alloc(f32,pieces,a,&ok)
        s.spread=alloc([2]f32,pieces,a,&ok)
        s.anchored=alloc(bool,pieces,a,&ok)
        s.side=alloc(i8,pieces,a,&ok)
        s.link_first=alloc(i32,pieces,a,&ok)
        s.link_count=alloc(i32,pieces,a,&ok)
        s.links=alloc(i32,2*bonds,a,&ok)
        s.bond_marks=alloc(u32,bonds,a,&ok)
        s.keeper=alloc(i32,bodies,a,&ok)
        s.marks=alloc(u32,bodies,a,&ok)
        s.changed=alloc(bool,bodies,a,&ok)
        s.changed_list=alloc(Body_Handle,bodies,a,&ok)
        s.hits=alloc(Break_Event,2*d.event_capacity,a,&ok) // a hit damages the piece on each of its sides
        s.batched=alloc(Break_Event,2*d.event_capacity,a,&ok)
        s.batch_first=alloc(i32,d.breakable_capacity+1,a,&ok)
        s.lost=alloc(u32,d.breakable_capacity,a,&ok)
        s.refused=alloc(Break_Capacities,d.breakable_capacity,a,&ok)
        geom.slicer_init(&s.slicer,a)
        for &buffer in s.buffers {geom.mesh_buffer_init(&buffer,a)}
        s.counts=make([dynamic]u8,a)
        s.indices=make([dynamic]u8,a)
    }
    if !ok {
        breakables_free(w)
        return false
    }
    s.made=true
    return true
}

@(private)
breakables_free :: proc(w:^World) {
    a:=w.allocator
    delete(w.breakables,a);delete(w.pieces,a);delete(w.bonds,a);delete(w.piece_hulls,a);delete(w.piece_origins,a);delete(w.events.breaks,a)
    for pool in ([3]Pool{.Breakables,.Pieces,.Bonds}) {
        delete(w.stamps[pool],a)
        w.stamps[pool]=nil
    }
    s:=&w.breaking
    delete(s.parent,a);delete(s.group,a);delete(s.source,a);delete(s.firsts,a);delete(s.body,a);delete(s.made_body,a);delete(s.from,a);delete(s.ids,a)
    delete(s.volume,a);delete(s.spread,a);delete(s.anchored,a);delete(s.side,a);delete(s.keeper,a);delete(s.marks,a);delete(s.changed,a);delete(s.changed_list,a)
    delete(s.link_first,a);delete(s.link_count,a);delete(s.links,a);delete(s.bond_marks,a)
    delete(s.hits,a);delete(s.batched,a);delete(s.batch_first,a);delete(s.lost,a);delete(s.refused,a)
    geom.slicer_destroy(&s.slicer)
    for &buffer in s.buffers {geom.mesh_buffer_destroy(&buffer)}
    delete(s.counts);delete(s.indices)
    w.breakables,w.pieces,w.bonds,w.piece_hulls,w.piece_origins,w.events.breaks=nil,nil,nil,nil,nil,nil
    w.breaking={}
}

// What a copy of the state of src into dst takes besides the pools: the hull and the origin of each piece
// slot, which are geometry. The hulls of src are in dst already.
@(private)
breakables_geometry_copy :: proc(dst,src:^World) {
    count:=int(max(src.piece_high,src.piece_hull_high))
    copy(dst.piece_hulls[:count],src.piece_hulls[:count])
    copy(dst.piece_origins[:count],src.piece_origins[:count])
    if count<len(dst.piece_hulls) {
        mem.zero_slice(dst.piece_hulls[count:])
        mem.zero_slice(dst.piece_origins[count:])
    }
    dst.piece_hull_high=src.piece_hull_high
}

@(private)
breakable_read :: #force_inline proc "contextless" (w:^World,h:Breakable_Handle) -> (^Breakable,i32) {
    index:=base.handle_index(base.Handle(h))
    generation:=base.handle_generation(base.Handle(h))
    // A kept world only holds its breakables: it has no scratch to read or change them with.
    if w.kept || index>=u32(w.breakable_high) || generation&1==0 || w.breakables[index].generation!=generation {return nil,-1}
    return &w.breakables[index],i32(index)
}
// To write, with every slot of its pieces and bonds stamped.
@(private)
breakable_get :: proc "contextless" (w:^World,h:Breakable_Handle) -> (^Breakable,i32) {
    d,index:=breakable_read(w,h)
    if d!=nil {breakable_stamp(w,index)}
    return d,index
}

// Its slot and those of its pieces and its bonds are written.
@(private)
breakable_stamp :: proc "contextless" (w:^World,index:i32) {
    d:=&w.breakables[index]
    stamp(w,d)
    for slot:=d.piece_list;slot>=0;slot=w.pieces[slot].next {stamp(w,.Pieces,slot)}
    for slot:=d.bond_list;slot>=0;slot=w.bonds[slot].next {stamp(w,&w.bonds[slot])}
}
@(private) breakable_handle :: #force_inline proc "contextless" (w:^World,index:i32) -> Breakable_Handle {
    return Breakable_Handle(base.handle_make(u32(index),w.breakables[index].generation))
}

breakable_valid :: proc(w:^World,h:Breakable_Handle) -> bool {
    d,_:=breakable_read(w,h)
    return d!=nil
}

@(private)
piece_alloc :: proc(w:^World) -> i32 {
    index:=w.piece_free
    if index>=0 {
        w.piece_free=w.pieces[index].next
    } else if int(w.piece_high)<len(w.pieces) {
        index=w.piece_high
        w.piece_high+=1
    } else {
        return -1
    }
    w.piece_count+=1
    stamp(w,.Pieces,index)
    return index
}
@(private)
piece_release :: proc(w:^World,index:i32) {
    stamp(w,.Pieces,index)
    w.pieces[index]={next=w.piece_free}
    w.piece_free=index
    w.piece_count-=1
}
@(private)
bond_alloc :: proc(w:^World) -> i32 {
    index:=w.bond_free
    if index>=0 {
        w.bond_free=w.bonds[index].next
    } else if int(w.bond_high)<len(w.bonds) {
        index=w.bond_high
        w.bond_high+=1
    } else {
        return -1
    }
    w.bond_count+=1
    stamp(w,.Bonds,index)
    return index
}

// Gives a piece slot its hull. The slot keeps the hull of the piece it held before; a new piece builds over
// it under the same handle, so that repeating a cut after a copy gives the same state.
@(private)
piece_hull_set :: proc(w:^World,index:i32,desc:Hull_Desc) -> (Hull_Handle,bool) {
    handle:=w.piece_hulls[index]
    stamp(w,.Pieces,index)
    if hull_get(w,handle)!=nil && !hull_in_use(w,handle) {
        if !hull_rebuild(w,handle,desc) {
            hull_destroy(w,handle)
            w.piece_hulls[index]={}
            return {},false
        }
    } else {
        ok:bool
        if handle,ok=hull_create(w,desc);!ok {return {},false}
        w.piece_hulls[index]=handle
        w.piece_hull_high=max(w.piece_hull_high,index+1)
    }
    return handle,true
}

// Shared by the solver and the mesh of a visual cut. Uses temporary storage.
breakable_piece_hull :: proc(points:[]Vec3) -> (geom.Hull,bool) {
    for point in points {if !finite(point) {return {},false}}
    built,error:=geom.hull_build(points,{max_vertices=PIECE_HULL_VERTICES},context.temp_allocator)
    if error!=.None || geom.hull_is_flat(built) {return {},false}
    return built,true
}

// A new piece with the convex hull of the points, marked as an anchor where it reaches one, in no list
// yet; -1 when it has no volume or a capacity runs out.
@(private)
piece_build :: proc(w:^World,d:i32,points:[]Vec3) -> i32 {
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
    built,valid:=breakable_piece_hull(points)
    if !valid {return -1}
    if len(built.vertices)>HULL_MAX_VERTICES || len(built.faces)>HULL_MAX_FACES || len(built.face_vertices)>HULL_MAX_HALF_EDGES {return -1}
    s:=&w.breaking
    clear(&s.counts)
    clear(&s.indices)
    for face in built.faces {
        append(&s.counts,u8(face.vertex_count))
        for vertex in built.face_vertices[face.first_vertex:][:face.vertex_count] {append(&s.indices,u8(vertex))}
    }
    index:=piece_alloc(w)
    if index<0 {return -1}
    handle,ok:=piece_hull_set(w,index,{built.vertices,s.counts[:],s.indices[:]})
    if !ok {
        piece_release(w,index)
        return -1
    }
    hull:=hull_get(w,handle)
    w.pieces[index]={hull=handle,center=hull.center,volume=hull.volume,breakable=d,next=-1,expire=max(u64)}
    w.piece_origins[index]={source=-1,parent=-1}
    owner:=&w.breakables[d]
    for anchor in owner.anchors[:owner.anchor_count] {
        if math.aabb_overlaps(hull.aabb,anchor) {w.pieces[index].flags+={.Anchor}}
    }
    return index
}

@(private)
piece_append :: proc(w:^World,d:^Breakable,index:i32) {
    if d.piece_tail>=0 {w.pieces[d.piece_tail].next=index} else {d.piece_list=index}
    d.piece_tail=index
    d.piece_count+=1
}
@(private)
bond_append :: proc(w:^World,d:^Breakable,bond:Bond) -> bool {
    index:=bond_alloc(w)
    if index<0 {return false}
    w.bonds[index]=bond
    w.bonds[index].next=-1
    if d.bond_tail>=0 {w.bonds[d.bond_tail].next=index} else {d.bond_list=index}
    d.bond_tail=index
    d.bond_count+=1
    return true
}

// Puts the shape of a piece on a body: its hull, tagged with its slot plus one. The mass of the body
// waits for settle. False when no shape fits.
@(private)
piece_attach :: proc(w:^World,index:i32,body:Body_Handle) -> bool {
    piece:=&w.pieces[index]
    d:=&w.breakables[piece.breakable]
    desc:=Shape_Desc{
        geometry=piece.hull,transform=TRANSFORM_IDENTITY,friction=d.friction,restitution=d.restitution,
        density=d.density,filter=d.filter,user_data=d.user_data,hits=.Impact_Damage in d.flags,tag=u32(index)+1,
    }
    piece.shape=shape_create(w,body,desc,false)
    if piece.shape=={} {
        w.breaking.refused[piece.breakable]+={.Shapes}
        return false
    }
    break_changed(w,body)
    return true
}

// Takes the shape of a piece off its body.
@(private)
piece_detach :: proc(w:^World,index:i32) {
    piece:=&w.pieces[index]
    if shape_valid(w,piece.shape) {
        break_changed(w,shape_body(w,piece.shape))
        shape_destroy(w,piece.shape,false)
    }
    piece.shape={}
}

// Takes a piece out of the world; the body goes with its last shape. A removal takes every piece of a
// body, so the mass of the body is not updated.
@(private)
piece_remove :: proc(w:^World,index:i32) {
    piece:=&w.pieces[index]
    if shape_valid(w,piece.shape) {
        body:=shape_body(w,piece.shape)
        shape_destroy(w,piece.shape,false)
        if body_shapes(w,body,nil)==0 {body_destroy(w,body)}
    }
    piece.shape={}
    w.breakables[piece.breakable].revision+=1
    w.breakables[piece.breakable].version+=1
    piece.flags+={.Gone}
}

@(private)
break_changed :: proc(w:^World,body:Body_Handle) {
    s:=&w.breaking
    slot:=body_slot(body)
    if s.changed[slot] {return}
    s.changed[slot]=true
    s.changed_list[s.changed_count]=body
    s.changed_count+=1
}

// A new body for a group that leaves a body at xf, held while the breakable is. It loses a little of its
// motion and sleeps sooner than a body of its own, so that the rubble of a break comes to rest.
@(private)
break_body_create :: proc(w:^World,d:^Breakable,xf:Transform,debris:bool) -> Body_Handle {
    desc:=BODY_DESC_DEFAULT
    desc.gravity_scale=d.gravity_scale
    desc.position,desc.rotation,desc.user_data=xf.p,xf.q,d.user_data
    desc.linear_damping,desc.angular_damping=FRAGMENT_LINEAR_DAMPING,FRAGMENT_ANGULAR_DAMPING
    desc.sleep_threshold=FRAGMENT_SLEEP_THRESHOLD
    desc.debris=debris
    body:=body_create(w,desc)
    if .Held in d.flags {body_hold(w,body,true)}
    return body
}

// Holds, at rest, or lets go of every body of the breakable that is not static, once each: the one it
// was created as, with pieces or not, and those of its pieces. What else holds them holds them apart.
@(private)
break_hold :: proc(w:^World,d:^Breakable,hold:bool) {
    s:=&w.breaking
    mark:=break_mark(s)
    take :: proc(w:^World,s:^Break_Scratch,mark:u32,body:Body_Handle,hold:bool) {
        if !body_valid(w,body) || s.marks[body_slot(body)]==mark {return}
        s.marks[body_slot(body)]=mark
        if body_own_type(w,body)==.Static {return}
        body_hold(w,body,hold)
        if hold {body_set_velocity(w,body,{},{})}
    }
    take(w,s,mark,d.body,hold)
    for slot:=d.piece_list;slot>=0;slot=w.pieces[slot].next {take(w,s,mark,shape_body(w,w.pieces[slot].shape),hold)}
}

// A new mark for the bodies taken in a pass over the scratch.
@(private)
break_mark :: proc(s:^Break_Scratch) -> u32 {
    s.mark+=1
    if s.mark==0 {
        mem.zero_slice(s.marks)
        s.mark=1
    }
    return s.mark
}

// The mass of every body whose shapes changed, once: what it holds now, with the velocity its center
// had where the center moves to.
@(private)
break_settle :: proc(w:^World) {
    s:=&w.breaking
    for body in s.changed_list[:s.changed_count] {
        if !s.changed[body_slot(body)] {continue}
        s.changed[body_slot(body)]=false
        body_mass_update(w,body)
    }
    s.changed_count=0
}

// The body every piece of the breakable is on, into the scratch: zero for one out of the world.
@(private)
break_bodies :: proc(w:^World,d:^Breakable) {
    for slot:=d.piece_list;slot>=0;slot=w.pieces[slot].next {
        w.breaking.body[slot]=shape_body(w,w.pieces[slot].shape)
    }
}

// Puts every piece of the breakable on the body that the scratch names for it; a piece without a body
// leaves the world. False when a shape did not fit: that piece is out of the world.
@(private)
break_place :: proc(w:^World,d:^Breakable) -> bool {
    s:=&w.breaking
    ok:=true
    for slot:=d.piece_list;slot>=0;slot=w.pieces[slot].next {
        body:=s.body[slot]
        if shape_valid(w,w.pieces[slot].shape) && shape_body(w,w.pieces[slot].shape)==body {continue}
        piece_detach(w,slot)
        if body!={} && !piece_attach(w,slot,body) {ok=false}
    }
    return ok
}

// Compare with the full hull, before bounding the collision mesh. Allow small
// differences from cap triangulation and welding, in either winding.
breakable_piece_convex :: proc(points:[]Vec3,indices:[]u32) -> bool {
    if len(points)<4 || len(indices)<12 || len(indices)%3!=0 {return false}
    for point in points {if !finite(point) {return false}}
    for index in indices {if int(index)>=len(points) {return false}}
    volume:=abs(geom.mesh_volume(points,indices))
    hull:=geom.points_hull_volume(points)
    return hull>0 && abs(hull-volume)<=0.01*hull
}

// Fractures a mesh into a breakable: one piece per connected part of each Voronoi cell, each with the convex hull of its part
// of the mesh as shape, connected to the pieces it shares a face with. It starts as one body, static if
// any piece is anchored and dynamic otherwise. A transaction that allocates: not for the middle of a tick.
breakable_create :: proc(w:^World,desc:Breakable_Desc) -> (handle:Breakable_Handle,error:Breakable_Error) {
    if !(desc.density>0) || !finite(desc.density,desc.friction,desc.restitution,desc.gravity_scale,desc.strength,desc.min_impact_speed,desc.brittleness,
       desc.position.x,desc.position.y,desc.position.z,desc.rotation.x,desc.rotation.y,desc.rotation.z,desc.rotation.w) ||
       desc.friction<0 || desc.restitution<0 || desc.restitution>1 || desc.strength<0 || desc.min_impact_speed<0 ||
       desc.brittleness<0 || desc.brittleness>1 {return {},.Invalid_Desc}
    if desc.fracture==nil && (len(desc.sites)==0 || !geom.mesh_is_valid(desc.mesh) || len(desc.mesh.indices)==0) {return {},.Invalid_Desc}
    if len(desc.anchors)>BREAKABLE_ANCHOR_CAPACITY || w.kept {return {},.Invalid_Desc}
    if !breakables_make(w) {return {},.Out_Of_Memory}
    if w.breakable_free<0 && int(w.breakable_high)>=len(w.breakables) {
        w.stats.breakable_capacity_exhausted+=1
        return {},.Capacity
    }
    own:geom.Fracture
    defer if desc.fracture==nil {geom.fracture_destroy(&own)}
    fracture:=desc.fracture
    if fracture==nil {
        geom.fracture_init(&own,w.allocator)
        switch geom.mesh_fracture(&own,desc.mesh,desc.sites) {
        case .None:
        case .Out_Of_Memory: return {},.Out_Of_Memory
        case .Invalid_Mesh,.No_Sites: return {},.Invalid_Mesh
        }
        fracture=&own
    }
    count:=len(fracture.pieces)
    if count==0 {return {},.No_Pieces}
    if !break_source_valid(desc,fracture) {return {},.Invalid_Desc}
    for _,i in fracture.pieces {
        mesh:=geom.fracture_piece_mesh(fracture,i)
        if !breakable_piece_convex(mesh.positions,mesh.indices) {return {},.Invalid_Mesh}
    }
    world:=world_stats(w)
    if int(w.piece_count)+count>len(w.pieces) || int(w.bond_count)+len(fracture.connections)>len(w.bonds) ||
       world.shapes+count>w.desc.shape_capacity || world.bodies>=w.desc.body_capacity {
        w.stats.breakable_capacity_exhausted+=1
        return {},.Capacity
    }
    index:=w.breakable_free
    if index>=0 {
        w.breakable_free=w.breakables[index].next_free
    } else {
        index=w.breakable_high
        w.breakable_high+=1
    }
    w.breakable_count+=1
    d:=&w.breakables[index]
    stamp(w,d)
    d^={
        user_data=desc.user_data,piece_list=-1,piece_tail=-1,bond_list=-1,bond_tail=-1,
        density=desc.density,friction=desc.friction,restitution=desc.restitution,gravity_scale=desc.gravity_scale,
        strength=desc.strength,min_impact_speed=desc.min_impact_speed,brittleness=desc.brittleness,debris_ticks=desc.debris_ticks,
        filter=desc.filter,anchor_count=i32(len(desc.anchors)),generation=d.generation+1,next_free=-1,
    }
    if desc.impact_damage {d.flags+={.Impact_Damage}}
    copy(d.anchors[:],desc.anchors)
    slots,slots_error:=make([]i32,count,w.allocator)
    defer delete(slots,w.allocator)
    if slots_error!=nil {
        breakable_release(w,index)
        return {},.Out_Of_Memory
    }
    hulls_refused:=world_stats(w).geometry_capacity_exhausted
    anchored:=false
    volume:f32
    for _,i in fracture.pieces {
        slot:=piece_build(w,index,geom.fracture_piece_mesh(fracture,i).positions)
        slots[i]=slot
        if slot<0 {continue}
        w.piece_origins[slot].source=i32(i)
        if len(desc.piece_anchors)>0 && desc.piece_anchors[i] {w.pieces[slot].flags+={.Anchor}}
        piece_append(w,d,slot)
        anchored||=.Anchor in w.pieces[slot].flags
        volume+=w.pieces[slot].volume
    }
    d.debris_volume=DEBRIS_SHARE*volume
    failed:=world_stats(w).geometry_capacity_exhausted!=hulls_refused
    if !failed && d.piece_count==0 {
        breakable_release(w,index)
        return {},.No_Pieces
    }
    if !failed {
        body_desc:=BODY_DESC_DEFAULT
        body_desc.type=desc.kinematic?.Kinematic:anchored?.Static:.Dynamic
        body_desc.gravity_scale=desc.gravity_scale
        body_desc.position,body_desc.rotation=desc.position,desc.rotation==0?QUAT_IDENTITY:desc.rotation
        body_desc.user_data=desc.user_data
        d.body=body_create(w,body_desc)
        failed=d.body=={}
    }
    if failed {
        w.stats.breakable_capacity_exhausted+=1
        breakable_release(w,index)
        return {},.Capacity
    }
    if anchored {d.flags+={.Anchored}}
    for bond,at in fracture.connections {
        a,b:=slots[bond.a],slots[bond.b]
        if a<0 || b<0 {continue}
        strength:=len(desc.bond_strength)>0 && desc.bond_strength[at]>0?desc.bond_strength[at]:d.strength
        bond_append(w,d,{a=a,b=b,area=bond.area,strength=strength,center=0.5*(w.pieces[a].center+w.pieces[b].center)})
    }
    // Every piece starts on the first body.
    for slot:=d.piece_list;slot>=0;slot=w.pieces[slot].next {w.breaking.body[slot]=d.body}
    failed=!break_place(w,d)
    break_settle(w)
    if failed {
        w.stats.breakable_capacity_exhausted+=1
        breakable_release(w,index)
        return {},.Capacity
    }
    return breakable_handle(w,index),.None
}

// Removes the bodies and shapes of the breakable and frees its slots.
@(private)
breakable_release :: proc(w:^World,index:i32) {
    d:=&w.breakables[index]
    for slot:=d.piece_list;slot>=0; {
        next:=w.pieces[slot].next
        piece_remove(w,slot)
        piece_release(w,slot)
        slot=next
    }
    for slot:=d.bond_list;slot>=0; {
        next:=w.bonds[slot].next
        stamp(w,.Bonds,slot)
        w.bonds[slot]={next=w.bond_free}
        w.bond_free=slot
        w.bond_count-=1
        slot=next
    }
    if body_valid(w,d.body) && body_shapes(w,d.body,nil)==0 {body_destroy(w,d.body)}
    stamp(w,d)
    d^={generation=d.generation+1,next_free=w.breakable_free}
    w.breakable_free=index
    w.breakable_count-=1
}

// Destroys every body the breakable has become. The hulls of its pieces stay registered until their
// slots are used again, so a copy taken before can still be restored.
breakable_destroy :: proc(w:^World,h:Breakable_Handle) {
    if d,index:=breakable_get(w,h);d!=nil {breakable_release(w,index)}
}

// The breakable made with this user data; zero without one.
breakable_find :: proc(w:^World,user_data:u64) -> Breakable_Handle {
    if w.kept {return {}}
    for &d,slot in w.breakables[:w.breakable_high] {
        if d.generation&1!=0 && d.user_data==user_data {return Breakable_Handle(base.handle_make(u32(slot),d.generation))}
    }
    return {}
}

// The body the breakable was created as: where its anchored pieces are, or its largest part.
breakable_body :: proc(w:^World,h:Breakable_Handle) -> Body_Handle {
    d,_:=breakable_read(w,h)
    return d!=nil?d.body:{}
}

// Breakable_Desc.user_data of a breakable; zero for one that is gone.
breakable_user_data :: proc(w:^World,h:Breakable_Handle) -> u64 {
    d,_:=breakable_read(w,h)
    return d!=nil?d.user_data:0
}

// The surface and collision its pieces were made with; false for one that is gone.
breakable_surface :: proc(w:^World,h:Breakable_Handle) -> (density,friction,restitution:f32,filter:Filter,ok:bool) {
    d,_:=breakable_read(w,h)
    if d==nil {return}
    return d.density,d.friction,d.restitution,d.filter,true
}

// Changes what every piece meets, those that came off included.
breakable_set_filter :: proc(w:^World,h:Breakable_Handle,filter:Filter) {
    d,_:=breakable_get(w,h)
    if d==nil {return}
    d.filter=filter
    for slot:=d.piece_list;slot>=0;slot=w.pieces[slot].next {
        if shape_valid(w,w.pieces[slot].shape) {shape_set_filter(w,w.pieces[slot].shape,filter)}
    }
}

// Pieces of the breakable, gone ones included, written to `out`; returns how many there are.
breakable_pieces :: proc(w:^World,h:Breakable_Handle,out:[]Piece_Info) -> int {
    d,_:=breakable_read(w,h)
    if d==nil {return 0}
    count:=0
    for slot:=d.piece_list;slot>=0;slot=w.pieces[slot].next {
        piece:=&w.pieces[slot]
        if count<len(out) {
            origin:=w.piece_origins[slot]
            out[count]={
                id=slot,body=shape_body(w,piece.shape),shape=piece.shape,center=piece.center,volume=piece.volume,flags=piece.flags,group=piece.group,
                source=origin.source,parent=origin.parent,cut_normal=origin.plane,cut_offset=origin.offset,front=origin.front,
            }
        }
        count+=1
    }
    return count
}

@(private)
hull_to_mesh :: proc(hull:^Hull,out:^geom.Mesh_Buffer) {
    geom.mesh_buffer_clear(out)
    append(&out.positions,..hull.vertices)
    for first in hull.face_edges {
        edge:=hull.edges[first]
        corner:=u32(edge.origin)
        edge=hull.edges[edge.next]
        previous:=u32(edge.origin)
        for edge.next!=first {
            edge=hull.edges[edge.next]
            append(&out.indices,corner,previous,u32(edge.origin))
            previous=u32(edge.origin)
        }
    }
}

// Steps until the pieces of the breakable on a body expire, and whether they do: only debris expires.
breakable_body_remaining_ticks :: proc(w:^World,h:Breakable_Handle,body:Body_Handle) -> (ticks:u32,expires:bool) {
    d,_:=breakable_read(w,h)
    if d==nil || !body_valid(w,body) {return}
    deadline:=max(u64)
    for slot:=d.piece_list;slot>=0;slot=w.pieces[slot].next {
        piece:=&w.pieces[slot]
        if piece.group!=0 && piece.shape!={} && shape_body(w,piece.shape)==body {deadline=min(deadline,piece.expire)}
    }
    tick:=world_tick(w)
    if deadline!=max(u64) {return u32(min(u64(max(u32)),deadline>tick?deadline-tick:0)),true}
    return
}

// The body a piece of a breakable is on; zero for what is not a piece of it in the world.
@(private)
piece_body :: proc(w:^World,index,piece:i32) -> Body_Handle {
    if piece<0 || piece>=w.piece_high || w.pieces[piece].breakable!=index {return {}}
    return shape_body(w,w.pieces[piece].shape)
}

// Applies an event to its breakable: what is asked of it now, or what this world or another one in the
// same state recorded. A Damage strains the bonds in its region by `strain`, and what comes off shares the
// impulse; a Weaken strains them and breaks nothing yet; a Slice cuts by the plane through point; a Remove takes out the body of its piece, when it is one that came off. Returns the event
// with its tick, whether the pieces changed, and whether a strain reached a bond. The impacts of one step
// are applied together: break_impacts.
break_apply :: proc(w:^World,event:Break_Event) -> (applied:Break_Event,changed,strained:bool) {
    d,index:=breakable_get(w,event.breakable)
    applied=event
    if d==nil || event.piece>=0 && piece_body(w,index,event.piece)=={} {return}
    w.breaking.tick=w.tick
    applied.tick=u32(w.tick)
    switch event.kind {
    case .Damage,.Impact,.Weaken: changed,strained=break_damage(w,index,([^]Break_Event)(&applied)[:1])
    case .Slice: changed=break_slice(w,index,&applied)
    case .Remove: changed=break_remove_body(w,index,event.piece)
    }
    return
}

// Applies the impacts one step of a world raised on one breakable, as that step did: their strain at once,
// then what comes off, once (world_events(w).breaks lists them together). Another world in the same state
// breaks alike. Each event takes the tick it is applied in; one of another breakable or kind, or whose piece
// is on no body, is left out. Returns whether the pieces changed.
break_impacts :: proc(w:^World,events:[]Break_Event) -> (changed:bool) {
    s:=&w.breaking
    if len(events)==0 || !s.made || w.kept {return}
    d,index:=breakable_get(w,events[0].breakable)
    if d==nil {return}
    s.tick=w.tick
    count:=0
    for &event in events {
        event.tick=u32(w.tick)
        if event.breakable!=events[0].breakable || event.kind!=.Impact || piece_body(w,index,event.piece)=={} || count>=len(s.batched) {continue}
        s.batched[count]=event
        count+=1
    }
    changed,_=break_damage(w,index,s.batched[:count])
    return
}

// The unbroken bonds of every piece of the breakable, by piece: what a damage reaches from a piece, and
// what a crack runs along, without going through every bond.
@(private)
links_build :: proc(w:^World,d:^Breakable) {
    s:=&w.breaking
    for slot:=d.piece_list;slot>=0;slot=w.pieces[slot].next {s.link_count[slot]=0}
    for slot:=d.bond_list;slot>=0;slot=w.bonds[slot].next {
        c:=&w.bonds[slot]
        if .Broken in c.flags {continue}
        s.link_count[c.a]+=1
        s.link_count[c.b]+=1
    }
    first:i32
    for slot:=d.piece_list;slot>=0;slot=w.pieces[slot].next {
        s.link_first[slot]=first
        first+=s.link_count[slot]
        s.link_count[slot]=0
    }
    for slot:=d.bond_list;slot>=0;slot=w.bonds[slot].next {
        c:=&w.bonds[slot]
        if .Broken in c.flags {continue}
        for end in ([2]i32{c.a,c.b}) {
            s.links[s.link_first[end]+s.link_count[end]]=slot
            s.link_count[end]+=1
        }
    }
}

@(private)
piece_links :: #force_inline proc "contextless" (s:^Break_Scratch,piece:i32) -> []i32 {
    return s.links[s.link_first[piece]:][:s.link_count[piece]]
}

// Strains the bonds the events reach, lets a crack run from those that broke, and splits the bodies once.
@(private)
break_damage :: proc(w:^World,index:i32,events:[]Break_Event) -> (broke,strained:bool) {
    d:=&w.breakables[index]
    links_build(w,d)
    broken:=0
    for &event in events {strained|=break_strain(w,index,&event,&broken)}
    if broken>0 && d.brittleness>0 {break_propagate(w,index,broken)}
    broke=broken>0
    if broke {breakable_regroup(w,index,events)}
    if broke || strained {d.version+=1}
    return
}

// Strains the bonds one event reaches: an impact, every unbroken bond of the piece it hit by its strain;
// any other strain, the bonds in its region by their weight there. Those that break are appended to
// breaking.ids from broken.
@(private)
break_strain :: proc(w:^World,index:i32,event:^Break_Event,broken:^int) -> (strained:bool) {
    d:=&w.breakables[index]
    s:=&w.breaking
    size:=event.strain
    if !(size>0) || !finite(size) || !finite(event.point) || !finite(event.vector) {return}
    if event.kind==.Impact {
        if event.piece<0 {return}
        only:=piece_body(w,index,event.piece)
        if only=={} {return}
        for slot in piece_links(s,event.piece) {
            c:=&w.bonds[slot]
            if .Broken in c.flags || shape_body(w,w.pieces[c.a].shape)!=only {continue}
            strained=true
            if bond_strain(c,size) {
                s.ids[broken^]=u32(slot)
                broken^+=1
            }
        }
        return
    }
    if !(event.blend>=0) || !finite(event.blend,event.radius,event.rotation.x,event.rotation.y,event.rotation.z,event.rotation.w) || !finite(event.half_extents) ||
       (event.half_extents=={}?!(event.radius>0):!(event.half_extents.x>0 && event.half_extents.y>0 && event.half_extents.z>0)) {return}
    only:=piece_body(w,index,event.piece)
    for slot:=d.bond_list;slot>=0;slot=w.bonds[slot].next {
        c:=&w.bonds[slot]
        if .Broken in c.flags {continue}
        body:=shape_body(w,w.pieces[c.a].shape)
        if body=={} || event.piece>=0 && body!=only {continue}
        weight:=break_region_weight(&event.region,xf_point(body_transform(w,body),c.center))
        if weight<=0 {continue}
        strained=true
        if event.kind==.Weaken {
            c.strain=min(max(f32),c.strain+size*weight)
        } else if bond_strain(c,size*weight) {
            s.ids[broken^]=u32(slot)
            broken^+=1
        }
    }
    return
}

// Adds strain to a bond, saturating at the largest f32; true when it breaks it.
@(private)
bond_strain :: #force_inline proc "contextless" (c:^Bond,amount:f32) -> bool {
    c.strain=min(max(f32),c.strain+amount)
    if c.strain<c.strength {return false}
    c.flags+={.Broken}
    return true
}

// Splits the bodies of a breakable along its broken bonds. In a static body the groups without
// an anchor come off; in a dynamic body, all but the largest. Each group becomes a dynamic body in the
// frame of the one it leaves, with its velocity there, and debris when it is small. The events that broke
// it throw what comes off with their impulse.
@(private)
breakable_regroup :: proc(w:^World,index:i32,events:[]Break_Event) {
    d:=&w.breakables[index]
    s:=&w.breaking
    for slot:=d.piece_list;slot>=0;slot=w.pieces[slot].next {
        s.parent[slot],s.group[slot]=slot,-1
        s.volume[slot],s.anchored[slot]=0,false
    }
    for slot:=d.bond_list;slot>=0;slot=w.bonds[slot].next {
        c:=&w.bonds[slot]
        if .Broken not_in c.flags {union_join(s.parent,c.a,c.b)}
    }
    break_bodies(w,d)
    for slot:=d.piece_list;slot>=0;slot=w.pieces[slot].next {
        from:=s.body[slot]
        if from=={} {continue}
        root:=union_find(s.parent,slot)
        s.volume[root]+=w.pieces[slot].volume
        if .Anchor in w.pieces[slot].flags {s.anchored[root]=true}
        s.keeper[body_slot(from)]=-1
    }
    for slot:=d.piece_list;slot>=0;slot=w.pieces[slot].next {
        from:=s.body[slot]
        if from=={} || s.parent[slot]!=slot {continue}
        if keeper:=s.keeper[body_slot(from)];keeper<0 || s.volume[slot]>s.volume[keeper] {s.keeper[body_slot(from)]=slot}
    }
    for slot:=d.piece_list;slot>=0;slot=w.pieces[slot].next {
        piece:=&w.pieces[slot]
        from:=s.body[slot]
        if from=={} || .Debris in piece.flags {continue}
        root:=union_find(s.parent,slot)
        if body_own_type(w,from)!=.Dynamic && .Anchored in d.flags?s.anchored[root]:s.keeper[body_slot(from)]==root {continue}
        if s.group[root]==-1 {
            created:=break_body_create(w,d,body_transform(w,from),s.volume[root]<d.debris_volume)
            if created=={} {
                w.stats.breakable_capacity_exhausted+=1
                s.refused[index]+={.Bodies}
                s.group[root]=-2
            } else {
                d.revision+=1
                s.ids[root]=d.revision
                s.group[root]=0
                s.made_body[root],s.from[root]=created,from
            }
        }
        if s.group[root]<0 {continue}
        to:=s.made_body[root]
        s.body[slot]=to
        piece.group=s.ids[root]
        piece.expire=max(u64)
        if body_is_debris(w,to) {
            piece.flags+={.Debris}
            if d.debris_ticks>0 {piece.expire=s.tick+u64(d.debris_ticks)}
        }
    }
    break_place(w,d)
    // A body that came off weighs what it holds before it takes the velocity it had where it was.
    for slot:=d.piece_list;slot>=0;slot=w.pieces[slot].next {
        if s.group[slot]!=0 {continue}
        body,parent:=s.made_body[slot],s.from[slot]
        body_mass_update(w,body)
        s.changed[body_slot(body)]=false
        // One made while the breakable is held stays at rest.
        if body_type(w,body)!=.Dynamic || body_type(w,parent)==.Static {continue}
        angular:=body_angular_velocity(w,parent)
        body_set_velocity(w,body,body_linear_velocity(w,parent)+cross(angular,body_center(w,body)-body_center(w,parent)),angular)
    }
    // The groups share the impulse of a damage by volume and closeness to its point; that of an impact goes
    // to the group of the piece it hit, only when it leaves a body that is not dynamic: the solver already hit
    // a dynamic one.
    for &event in events {
        if event.kind==.Impact {
            if event.piece<0 || s.body[event.piece]=={} {continue}
            root:=union_find(s.parent,event.piece)
            if s.group[root]!=0 || body_type(w,s.from[root])==.Dynamic {continue}
            if body:=s.made_body[root];body_type(w,body)==.Dynamic {
                body_set_linear_velocity(w,body,body_linear_velocity(w,body)+event.vector/body_mass(w,body))
            }
            continue
        }
        if event.kind!=.Damage || event.vector=={} {continue}
        total:f32
        for slot:=d.piece_list;slot>=0;slot=w.pieces[slot].next {
            if s.group[slot]!=0 || body_type(w,s.made_body[slot])!=.Dynamic {continue}
            total+=s.volume[slot]*break_region_weight(&event.region,body_center(w,s.made_body[slot]))
        }
        if !(total>0) {continue}
        for slot:=d.piece_list;slot>=0;slot=w.pieces[slot].next {
            if s.group[slot]!=0 || body_type(w,s.made_body[slot])!=.Dynamic {continue}
            body:=s.made_body[slot]
            share:=s.volume[slot]*break_region_weight(&event.region,body_center(w,body))/total
            body_set_linear_velocity(w,body,body_linear_velocity(w,body)+event.vector*(share/body_mass(w,body)))
        }
    }
    break_settle(w)
}

// Whether the next `count` new piece slots find hulls: a slot used before builds over its own, any other
// takes a free hull slot. Slots beyond the capacity are not counted here.
@(private)
piece_hulls_available :: proc(w:^World,count:int,additional:=0) -> bool {
    needed:=additional
    slot,high:=w.piece_free,w.piece_high
    for _ in 0..<count {
        index:i32
        if slot>=0 {
            index,slot=slot,w.pieces[slot].next
        } else if int(high)<len(w.pieces) {
            index,high=high,high+1
        } else {
            break
        }
        if hull:=w.piece_hulls[index];hull_get(w,hull)==nil || hull_in_use(w,hull) {needed+=1}
    }
    return needed==0 || hulls_free(w)>=needed
}

@(private)
break_slice :: proc(w:^World,index:i32,event:^Break_Event) -> bool {
    d:=&w.breakables[index]
    s:=&w.breaking
    normal:=normalize(event.vector)
    if normal=={} {return false}
    last_piece,last_connection:=d.piece_tail,d.bond_tail
    only:=piece_body(w,index,event.piece)
    // Side of each piece: 1 in front, -1 behind, 2 across the plane, 0 out of the cut.
    cuts:=0
    for slot:=d.piece_list;slot>=0;slot=w.pieces[slot].next {
        piece:=&w.pieces[slot]
        s.side[slot]=0
        body:=shape_body(w,piece.shape)
        hull:=hull_get(w,piece.hull)
        if body=={} || hull==nil || .Debris in piece.flags || event.piece>=0 && body!=only {continue}
        xf:=body_transform(w,body)
        n:=q_rotate(conj(xf.q),normal)
        offset:=dot(n,xf_inv_point(xf,event.point))
        lo,hi:=max(f32),min(f32)
        for vertex in hull.vertices {
            distance:=dot(n,vertex)-offset
            lo,hi=min(lo,distance),max(hi,distance)
        }
        s.side[slot]=lo>=-SLICE_TOLERANCE?1:hi<=SLICE_TOLERANCE?-1:2
        if s.side[slot]==2 {cuts+=1}
    }
    connections:=0
    for slot:=d.bond_list;slot>=0;slot=w.bonds[slot].next {
        c:=&w.bonds[slot]
        if .Broken in c.flags {continue}
        if s.side[c.a]==2 {connections+=1}
        if s.side[c.b]==2 {connections+=1}
    }
    refused:Break_Capacities
    if int(w.piece_count)+2*cuts>len(w.pieces) {refused+={.Pieces}}
    if int(w.bond_count)+connections>len(w.bonds) {refused+={.Bonds}}
    if world_stats(w).shapes+cuts>w.desc.shape_capacity {refused+={.Shapes}}
    if !piece_hulls_available(w,2*cuts) {refused+={.Hulls}}
    if refused!={} {
        w.stats.breakable_capacity_exhausted+=1
        s.refused[index]+=refused
        return false
    }
    changed:=false
    for slot:=d.piece_list;cuts>0 && slot>=0; {
        current:=slot
        slot=current==last_piece?-1:w.pieces[current].next
        if s.side[current]!=2 {continue}
        piece:=w.pieces[current]
        body:=shape_body(w,piece.shape)
        xf:=body_transform(w,body)
        n:=q_rotate(conj(xf.q),normal)
        offset:=dot(n,xf_inv_point(xf,event.point))
        halves,halved:=piece_cut(w,index,current,n,offset)
        if !halved {
            // Too thin a cut to make two solids: the piece goes whole to the side of its center.
            s.side[current]=dot(n,piece.center)-offset>=0?1:-1
            continue
        }
        piece_detach(w,current)
        w.pieces[current].flags+={.Gone}
        d.revision+=1
        for half,k in halves {
            s.side[half]=k==0?1:-1
            piece_append(w,d,half)
            piece_attach(w,half,body)
        }
        s.group[current],s.source[current]=halves[0],halves[1]
        changed=true
    }
    // A bond survives on each side where both of its pieces have a part.
    for slot:=d.bond_list;slot>=0; {
        current:=slot
        slot=current==last_connection?-1:w.bonds[current].next
        c:=w.bonds[current]
        if .Broken in c.flags {continue}
        sa,sb:=s.side[c.a],s.side[c.b]
        if sa==sb && sa!=2 {continue}
        w.bonds[current].flags+={.Broken}
        changed=true
        if sa!=2 && sb!=2 {continue}
        scale:f32=sa==2 && sb==2?0.5:1
        for want,k in ([2]i8{1,-1}) {
            a:=sa==2?(k==0?s.group[c.a]:s.source[c.a]):sa==want?c.a:-1
            b:=sb==2?(k==0?s.group[c.b]:s.source[c.b]):sb==want?c.b:-1
            if a<0 || b<0 {continue}
            // Strain is a speed: a bond cut along its length shares its area, not what it took.
            bond_append(w,d,{a=a,b=b,area=c.area*scale,strain=c.strain,center=c.center,strength=c.strength})
        }
    }
    if changed {
        d.version+=1
        breakable_regroup(w,index,([^]Break_Event)(event)[:1])
    } else if cuts>0 {
        break_settle(w)
    }
    return changed
}

// Lists an event of the step; one that does not fit counts against its breakable.
@(private)
break_push :: proc(w:^World,index:i32,event:Break_Event) {
    count:=w.events.counts[8]
    event_push(w,w.events.breaks,8,event)
    if w.events.counts[8]==count {
        w.breaking.lost[index]+=1
        stamp(w,&w.breakables[index])
        w.breakables[index].lost_events+=1
    }
}

// A reader that missed an event must take a full state, including strain.
breakable_lost_events :: proc(w:^World,h:Breakable_Handle) -> u32 {
    d,_:=breakable_read(w,h)
    return d!=nil?d.lost_events:0
}

// The end of a step: its hits on a piece that approached faster than the min_impact_speed of its breakable
// strain the bonds of that piece by the speed change their impulse asks of it beyond that speed, all the
// hits of a breakable at once, and the debris that expired leaves. The events are those of
// world_events(w).breaks, the impacts of a breakable together.
@(private)
breakables_update :: proc(w:^World) {
    s:=&w.breaking
    if !s.made {return}
    mem.zero_slice(s.lost)
    mem.zero_slice(s.refused)
    if w.breakable_count==0 {return}
    s.tick=w.tick-1
    count:=0
    mem.zero_slice(s.batch_first[:w.breakable_high+1])
    for hit in world_events(w).hit {
        shapes:=[2]Shape_Handle{hit.shape_a,hit.shape_b}
        for shape,side in shapes {
            tag:=shape_tag(w,shape)
            if tag==0 || tag-1>=u32(w.piece_high) || w.pieces[tag-1].shape!=shape {continue}
            piece:=&w.pieces[tag-1]
            if piece.flags&{.Debris,.Gone}!={} {continue}
            d:=&w.breakables[piece.breakable]
            if d.flags&{.Impact_Damage,.Held}!={.Impact_Damage} || !(hit.approach>d.min_impact_speed) {continue}
            mass:=d.density*piece.volume
            if !(mass>0) {continue}
            // The normal goes from shape A to shape B: the impulse on each one points into it.
            s.hits[count]={
                breakable=breakable_handle(w,piece.breakable),tick=u32(s.tick),piece=i32(tag-1),point=hit.point,
                vector=hit.normal*(side==0?-hit.impulse:hit.impulse),kind=.Impact,
                strain=hit.impulse/mass*(hit.approach-d.min_impact_speed)/hit.approach,
            }
            s.batch_first[piece.breakable+1]+=1
            count+=1
        }
    }
    // The hits by breakable, each in the order of the step: those of breakable i end up at
    // batched[batch_first[i-1]:batch_first[i]].
    for at in 1..=w.breakable_high {s.batch_first[at]+=s.batch_first[at-1]}
    for hit in s.hits[:count] {
        at:=base.handle_index(base.Handle(hit.breakable))
        s.batched[s.batch_first[at]]=hit
        s.batch_first[at]+=1
    }
    for index in 0..<w.breakable_high {
        first,last:=index==0?0:s.batch_first[index-1],s.batch_first[index]
        if first==last {continue}
        batch:=s.batched[first:last]
        if _,slot:=breakable_get(w,batch[0].breakable);slot>=0 {
            break_damage(w,slot,batch)
            for event in batch {break_push(w,slot,event)}
        }
    }
    for &d,index in w.breakables[:w.breakable_high] {
        // Only a broken breakable has debris, which does not expire while it is held.
        if d.generation&1==0 || d.revision==0 || .Held in d.flags {continue}
        for slot:=d.piece_list;slot>=0;slot=w.pieces[slot].next {
            piece:=&w.pieces[slot]
            if piece.flags&{.Debris,.Gone}=={.Debris} && piece.expire<=s.tick {
                breakable_stamp(w,i32(index))
                piece_remove(w,slot)
            }
        }
    }
}

// What the breakable could not get since its last step began: break events that did not fit in those of
// a step (World_Desc.event_capacity), whose damage was not done or not listed, and the capacities that
// refused it what a break or a cut needed.
breakable_shortfall :: proc(w:^World,h:Breakable_Handle) -> (events:int,refused:Break_Capacities) {
    d,index:=breakable_read(w,h)
    if d==nil {return}
    return int(w.breaking.lost[index]),w.breaking.refused[index]
}
