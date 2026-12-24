package physics

import "core:math/linalg"
import "mirai:core"
import render "mirai:engine/render"
import sim "plugins:physics/runtime/sim"
import mm "mirai:std/math"

// What looks into the world without knowing physics (the arm of a camera, the
// feet of a rig) casts against the shapes of its simulation; none until it is ready.
query_of :: proc(state:^Physics_State) -> (core.World_Query,bool) {
    if state==nil || !state.ready {return {},false}
    return {
        user=state,probe=query_probe,probe_all=query_probe_all,sweep_drawn=query_sweep_drawn,support=query_support,
        solid=query_solid,fluid=query_fluid,fluids=query_fluids,
    },true
}

world_query_open :: proc(w:core.World_Read) -> (core.World_Query,bool) {
    return query_of(core.world_storage_read_of(w,Physics_State).ptr)
}

@(private)
query_probe :: proc(user:rawptr,origin,direction:[3]f32,length,radius:f32,ignore:core.Entity,mask:u32) -> (found:core.World_Hit,ok:bool) {
    state:=core.ref(cast(^Physics_State)user)
    filter:=QUERY_FILTER_DEFAULT
    filter.filter.block=Collision_Layers(mask)
    if linalg.length(direction)<1e-12 {return}
    hit:Hit
    if radius>0 {
        hit=sweep(state,Sphere{radius},origin,1,direction,length,ignore,filter) or_return
    } else {hit=raycast(state,origin,direction,length,ignore,filter) or_return}
    return world_hit_of(state,hit),true
}

// A query that overlaps what probe is blocked by goes through it all. That
// also meets the sensors, which probe does not.
@(private)
query_probe_all :: proc(user:rawptr,origin,direction:[3]f32,length,radius:f32,ignore:core.Entity,mask:u32,hits:[]core.World_Hit) -> (count:int) {
    state:=core.ref(cast(^Physics_State)user)
    if len(hits)==0 || linalg.length(direction)<1e-12 {return}
    blocked:=QUERY_FILTER_DEFAULT
    blocked.filter.block=Collision_Layers(mask)
    through:=blocked
    through.filter.block,through.filter.overlap,through.include_sensors={},Collision_Layers(mask),true
    found:[QUERY_HIT_CAPACITY]Hit
    met:int
    if radius>0 {
        met=sweep_all(state,Sphere{radius},origin,1,direction,found[:],length,ignore,through)
    } else {met=raycast_all(state,origin,direction,found[:],length,ignore,through)}
    for hit in found[:met] {
        if count==len(hits) {break}
        if sim.query_filter_response(blocked,sim.shape_filter(&state.world,hit.shape))!=.Block {continue}
        hits[count]=world_hit_of(state,hit)
        count+=1
    }
    return
}

@(private)
world_hit_of :: proc(state:core.Ref(Physics_State),found:Hit) -> core.World_Hit {
    hit:=found
    support:=sim.body_transform(&state.world,hit.body)
    // Owned shapes carry instance keys. Only a compound child names a separate entity.
    if owner,owned:=owned_body_of(state.ptr,hit.body);owned {
        hit.entity,hit.collider=owner.entity,owner.entity
    } else if hit.collider!=hit.entity && body_of(state,hit.collider)!=hit.body {
        hit.collider=hit.entity
    }
    return {
        point=hit.point,normal=hit.normal,distance=hit.distance,
        entity=hit.entity,collider=hit.collider,
        support=u64(hit.body),support_transform={support.p,support.q,{1,1,1}},
    }
}

@(private)
Drawn_Bodies :: struct {state:^Physics_State,sample:^core.World_Sample}

@(private)
drawn_body :: proc(user:rawptr,data:u64) -> (sim.Transform,bool) {
    view:=cast(^Drawn_Bodies)user
    e:=core.Entity(data)
    world,ok:=core.view(view.sample.worlds,e)
    if !ok || world.previous==world.transform {return {},false}
    link:=link_find(view.state,e)
    if link==nil || link.kind==.Compound {return {},false}
    pose:=render.drawn_transform(world.ptr^,{alpha=view.sample.alpha})
    return link_body_pose(link,{pose.position,pose.rotation}),true
}

// Only a rotation needs the body's reach. For a translation look up the
// body only if it could grow the bound, excluding e.g. the camera itself.
@(private)
drawn_padding :: proc(view:^Drawn_Bodies) -> (padding:f32) {
    s:=view.sample
    moving:=s.worlds.entities[:core.count(s.worlds)]
    if s.propagation.ptr!=nil {moving=s.propagation.moving[:]}
    for e in moving {
        world,ok:=core.view(s.worlds,e)
        if !ok {continue}
        if world.rotation==world.previous.rotation {
            shift:=(world.previous.position-world.position)*(1-s.alpha)
            if linalg.length2(shift)<=padding*padding {continue}
        }
        body:=twin_body(view.state,e)
        if body=={} {continue}
        if pose,found:=drawn_body(view,u64(e));found {
            padding=max(padding,sim.cast_displacement(&view.state.world,body,pose))
        }
    }
    return
}

@(private)
query_sweep_drawn :: proc(
    user:rawptr,sample:^core.World_Sample,from,to:mm.Vec3,radius:f32,ignore:core.Entity,
) -> (fraction:f32,hit:bool) {
    state:=cast(^Physics_State)user
    length:=linalg.length(to-from)
    if !(length>=1e-6 && radius>0 && radius<=max(f32)) {return}
    span,filter:=query_prepare(core.ref(state),to-from,length,ignore,QUERY_FILTER_DEFAULT) or_return
    view:=Drawn_Bodies{state,sample}
    poses:sim.Cast_Sample
    if sample!=nil && sample.worlds!=nil && sample.alpha>=0 && sample.alpha<1 {
        if !sample.prepared {
            sample.padding=drawn_padding(&view)
            sample.prepared=true
        }
        if sample.padding>0 {poses={&view,drawn_body,sample.padding}}
    }
    found:=sim.shape_cast_closest(
        &state.world,sim.Sphere{radius},{from,1},span,filter,poses,
    ) or_return
    return found.fraction,true
}

@(private)
query_support :: proc(user:rawptr,id:u64) -> (mm.Transform,bool) {
    state:=cast(^Physics_State)user
    body:=sim.Body_Handle(id)
    if !sim.body_valid(&state.world,body) {return {},false}
    transform:=sim.body_transform(&state.world,body)
    return {transform.p,transform.q,{1,1,1}},true
}

@(private)
query_fluid :: proc(user:rawptr,point:mm.Vec3) -> (core.World_Fluid,bool) {
    state:=cast(^Physics_State)user
    sample,ok:=sim.fluid_sample(&state.world,point)
    return {sample.current,sample.density},ok
}

@(private)
query_fluids :: proc(user:rawptr,out:[]core.World_Fluid_Region) -> (count:int,stamp:u64) {
    state:=cast(^Physics_State)user
    w:=&state.world
    stamp=state.fluids_synced
    for &link,at in state.fluids.values {
        if !sim.fluid_valid(w,link.fluid) {continue}
        if count<len(out) {
            e:=state.fluids.entities[at]
            region:=core.World_Fluid_Region{
                entity=e,
                priority=link.desc.priority,
                dry=link.desc.density<=0,
                plane=link.desc.shape==.Plane,
                position=link.desc.position,
                rotation=1,
            }
            if !region.plane {
                bounds:=sim.fluid_bounds(w,link.fluid)
                region.position=(bounds.min+bounds.max)*0.5
                region.extents=(bounds.max-bounds.min)*0.5
            }
            out[count]=region
        }
        count+=1
    }
    return
}

// A Collider on the static body of the world is solid too: a query that ignores it skips its shapes.
@(private)
query_solid :: proc(user:rawptr,e:core.Entity) -> bool {
    state:=cast(^Physics_State)user
    if body_of(core.ref(state),e)!=0 {return true}
    l:=link_find(state,e)
    return l!=nil && l.kind==.Compound && sim.shape_valid(&state.world,l.shape)
}

// The triangles of the static collision whose boxes meet `box`, in world space, that block `filter`, for
// whoever builds from the level (a navmesh): the rules of sim.shapes_triangles. colliders, when not empty,
// takes the entity of the Collider of each triangle and limits how many fit. Nothing while the simulation
// is not ready.
static_triangles :: proc(physics:core.Ref(Physics_State),box:mm.Aabb,vertices:[][3]f32,indices:[]u32,filter:=QUERY_FILTER_DEFAULT,colliders:[]core.Entity=nil) -> (vertex_count,index_count:int,complete:bool) {
    if physics.ptr==nil || !physics.ready {return 0,0,true}
    world:=&physics.world
    #assert(size_of(core.Entity)==size_of(sim.Shape_Handle))
    // The shapes go where their entities will be, each read before it is replaced.
    shapes:=transmute([]sim.Shape_Handle)colliders
    vertex_count,index_count,complete=sim.shapes_triangles(world,box,vertices,indices,filter,shapes)
    if len(colliders)>0 {
        for i in 0..<index_count/3 {colliders[i]=core.Entity(sim.shape_user_data(world,shapes[i]))}
    }
    return
}

// Where a reader of static_changes is: the simulation it read and how far. The zero cursor has read nothing.
Static_Cursor :: struct {
    epoch:u32,
    next:u64,
}

// The boxes where the static collision changed since the cursor, oldest first, by the rules of
// sim.static_changes, and the cursor to read from next. overflow also when the simulation of the world was
// made again, copied or swapped since the cursor was taken: the reader takes everything as changed. Nothing
// while the simulation is not ready.
static_changes :: proc(physics:core.Ref(Physics_State),since:Static_Cursor,boxes:[]mm.Aabb) -> (next:Static_Cursor,count:int,overflow:bool) {
    if physics.ptr==nil || !physics.ready {return since,0,false}
    // A cursor of another simulation is ahead of any log, which overflows.
    at:=since.epoch==physics.epoch?since.next:max(u64)
    at,count,overflow=sim.static_changes(&physics.world,at,boxes)
    return {physics.epoch,at},count,overflow
}

// The box around the static collision that blocks, without sensors, as of the last physics_step; false without
// any or while the simulation is not ready.
static_bounds :: proc(physics:core.Ref(Physics_State)) -> (box:mm.Aabb,ok:bool) {
    if physics.ptr==nil || !physics.ready {return}
    return sim.static_bounds(&physics.world)
}
