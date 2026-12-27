package core

import "core:slice"
import "mirai:std/base"
import "mirai:std/jobs"
import mm "mirai:std/math"

// Where an entity is relative to its parent. Several libraries move
// entities: a component that owns the Transform of its entity (a body, a
// replica) declares locks="core.Transform", and the others write with free.
@(component,shared,description="Position, rotation and scale relative to the parent entity.")
Transform :: struct {
    position:[3]f32,
    rotation:mm.Quat,
    scale:[3]f32,
}

TRANSFORM_IDENTITY :: Transform{{0,0,0},1,{1,1,1}}
TRANSFORM_DEFAULT :: TRANSFORM_IDENTITY

// Where an entity is in the world, and where it was at the tick before: the
// render draws it between the two. Only transform propagation writes it.
@(component,life="runtime",description="World position, rotation and scale computed from the entity hierarchy.")
World_Transform :: struct {
    using transform:mm.Transform `mirai:"transient"`,
    previous:mm.Transform `mirai:"transient"`,
}

// Several libraries hang entities from others: a section that something
// leaves gives it to the next one (streaming), a mount carries its rider
// (input.Mount).
@(component,shared,description="The parent entity whose transform this entity follows.")
Parent :: struct {
    entity:Entity,
    order:i32, // among its siblings
}

@(component,description="The entity name shown in the scene hierarchy.")
Name :: struct {
    text:[64]u8 `mirai:"text"`,
}

// The identity of an entity in its scene or prefab and on every end of a
// network session.
@(component,description="Persistent identity used to save and reference this entity.")
Id :: struct {
    value:base.Entity_Id,
}

// An entity that this tick puts somewhere else without passing through what
// is between (a teleport): it and what hangs from it are drawn as coming from
// where `by` takes where they were, not from where they were.
Jump :: struct {entity:Entity,by:mm.Transform}

@(storage,queue)
Jumps :: struct {
    queue:Queue(Jump),
}

jump :: proc(jumps:^Jumps,e:Entity,by:mm.Transform) {push(&jumps.queue,Jump{e,by})}

// A place of the world an entity is asked to be at, without passing through
// what is between. The library whose component owns its Transform takes it
// in the fixed phase before places_drop, in the stage simulate (physics
// teleports its bodies); what nobody took is reported then and dropped, and
// what is asked later waits for the next tick. turn: how the place turns what
// the entity carries from where it was, its velocity and what heads to it,
// which each owner of some turns as it takes the place (0: it turns nothing).
Place_Request :: struct {entity:Entity,position:[3]f32,rotation:mm.Quat,at_rest:bool,turn:mm.Quat}

@(storage,queue)
Places :: struct {
    queue:Queue(Place_Request),
}

// What placing an entity needs, for a step to receive in one parameter.
@(params)
Placer :: struct {
    transforms:^Table(Transform),
    parents:^Table(Parent,.Read),
    places:^Places,
    jumps:^Jumps,
}

// Puts an entity at a place of the world without knowing who owns its
// Transform: a free one is written now, under its parents; one that another
// component owns is asked of its owner. A teleport is a jump: who draws it
// takes it as coming from where it is put, not from where it was; a place
// that is not one moves it as it would have moved there (a cinematic).
// at_rest stops what its owner moves (a body): a respawn or a reset. Without it
// a body keeps its velocity, turned by `turn` when the place turns the way it
// was going, as what goes through a portal does.
// False when the entity has no Transform, or its parents cannot hold that place.
place :: proc(p:Placer,e:Entity,position:[3]f32,rotation:mm.Quat=1,teleport:=true,at_rest:=false,turn:mm.Quat=0) -> bool {
    row:=free(p.transforms,e)
    if row==nil {
        if !has(p.transforms,e) {return false}
        push(&p.places.queue,Place_Request{e,position,rotation,at_rest,turn})
        return true
    }
    was,_:=world_of(p.transforms,p.parents,e)
    world_set(row,p.transforms,p.parents,e,position,rotation) or_return
    if teleport {
        turn:=rotation*conj(was.rotation)
        jump(p.jumps,e,{position-mm.quat_rotate(turn,was.position),turn,{1,1,1}})
    }
    return true
}

// place for an entity whose Parent the same function sets to parent (none:
// it hangs from nothing): a free Transform is written under that parent, as
// the settle will leave it. A mount seats its rider so.
place_under :: proc(p:Placer,e,parent:Entity,position:[3]f32,rotation:mm.Quat=1,teleport:=true,at_rest:=false) -> bool {
    row:=free(p.transforms,e)
    if row==nil {
        if !has(p.transforms,e) {return false}
        push(&p.places.queue,Place_Request{entity=e,position=position,rotation=rotation,at_rest=at_rest})
        return true
    }
    was,_:=world_of(p.transforms,p.parents,e)
    local:=local_under(p.transforms,p.parents,parent,{position,rotation,{1,1,1}}) or_return
    row.position,row.rotation=local.position,local.rotation
    if teleport {
        turn:=rotation*conj(was.rotation)
        jump(p.jumps,e,{position-mm.quat_rotate(turn,was.position),turn,{1,1,1}})
    }
    return true
}

@(step="fixed",loops="game editor",stage="simulate")
places_drop :: proc(places:^Places,problems:^Problems) {
    for asked in take(&places.queue) {
        report(problems,asked.entity,"core.place","a place asked for this entity was not taken: another component owns its Transform (a pose target, a camera, a viewer) and does not place it; ask that library, or place an entity whose Transform is free or has a body")
    }
}

// What transforms_propagate keeps between passes.
@(storage,life="transient")
Propagation :: struct {
    worlds:[dynamic]mm.Transform, // by entity index: the world of its last pass
    computed:[dynamic]u32,        // by entity index: the pass that computed it last
    listed:[dynamic]u32,          // by entity index: the tick its row was put in moving
    moving,spare:[dynamic]Entity, // rows computed since the tick whose previous is not their transform
    work:[dynamic]Transform_Work, // disjoint roots, then successive levels
    pass,ticks:u32,
    tick_started:bool,            // previous already advanced at the simulate/react boundary
    seen_locals:Seen,
    seen_worlds:Seen,             // of World_Transform, after the last pass: what changed since, another put back
    seen_tree:u64,                // of the links of the Hierarchy that moved
}

Transform_Work :: struct {entity:Entity,row:i32,changed,moving:bool}

// The most parents a walk up through Parent goes through (world_of,
// ancestor_with, is_under, depth_of): a chain of parents that goes round ends
// there. The Hierarchy has no cycles and no limit: what hangs deeper is still
// propagated from its parent.
HIERARCHY_DEPTH :: 256

to_math :: #force_inline proc "contextless" (t:Transform) -> mm.Transform {return transmute(mm.Transform)t}
from_math :: #force_inline proc "contextless" (t:mm.Transform) -> Transform {return transmute(Transform)t}

// The first reader of the simulated pose must see even a shared Transform
// written by the last simulate step. In react the World_Transform write
// orders this pass before its readers, without ordering the simulate writers.
@(step="fixed",loops="game editor",stage="react")
transforms_after_simulate :: proc(
    locals:^Table(Transform,.Read),hierarchy:Ref(Hierarchy),worlds:^Table(World_Transform),
    propagation:^Propagation,js:^jobs.Job_System=nil,
) {
    transforms_compute(locals,hierarchy,worlds,propagation,true,js)
    propagation.tick_started=true
}

// At the end of a tick or frame, include later changes without advancing
// previous twice. A standalone fixed pass advances it here.
@(step="fixed late",loops="game editor",stage="end")
transforms_propagate :: proc(
    locals:^Table(Transform,.Read),hierarchy:Ref(Hierarchy),worlds:^Table(World_Transform),
    propagation:^Propagation,jumps:^Jumps,frame:Frame_Time,js:^jobs.Job_System=nil,
) {
    tick:=frame.phase==.Fixed && !propagation.tick_started
    transforms_compute(locals,hierarchy,worlds,propagation,tick,js)
    if frame.phase!=.Fixed {return}
    propagation.tick_started=false
    defer _=changes(worlds,&propagation.seen_worlds)
    for jumped in take(&jumps.queue) {
        for e:=jumped.entity;e!=NONE; {
            if !has(locals,e) {
                e=subtree_next(hierarchy,jumped.entity,e,false)
                continue
            }
            if row:=row_of(worlds,e);row>=0 {
                old:=view_at(worlds,row)
                previous:=mm.transform_compose(jumped.by,old.previous)
                if previous!=old.previous {
                    edit_dirty_at(worlds,row).previous=previous
                    if previous!=old.transform {moving_track(propagation,e)}
                }
            }
            e=subtree_next(hierarchy,jumped.entity,e)
        }
    }
}

// Only what changed since the last pass and what
// hangs from it are computed again: the transforms written, the entities that
// gained a Transform, those whose link in the Hierarchy moved and the children
// of one that lost its Transform, and those whose World_Transform a restore
// put back, which the propagation of the later ticks no longer follows. All of
// them when the pass had not seen the rows or the tree there are, as after a
// World was copied over. An entity
// hangs from its parent in the Hierarchy when that one has a Transform too.
@(private)
transforms_compute :: proc(locals:^Table(Transform,.Read),h:Ref(Hierarchy),
                           worlds:^Table(World_Transform),p:^Propagation,tick:bool,
                           js:^jobs.Job_System) {
    p.pass+=1
    if p.pass==0 {slice.zero(p.computed[:]);p.pass=1}
    start:=len(worlds.pending)
    previous_moving:[]Entity
    if tick {
        p.ticks+=1
        if p.ticks==max(u32) {slice.zero(p.listed[:]);p.ticks=0}
        p.moving,p.spare=p.spare,p.moving
        clear(&p.moving)
        previous_moving=p.spare[:]
    }
    c:=changes(locals,&p.seen_locals)
    put_back:=changes(worlds,&p.seen_worlds)
    moved:[]Entity
    whole:=put_back.all
    if h.ptr!=nil {
        tree_whole:bool
        moved,tree_whole=log_since(h.moved,&p.seen_tree)
        whole||=tree_whole
    }
    size,rows:=raw_indices(raw(locals)),count(locals)
    if len(p.worlds)<size && (resize(&p.computed,size)!=nil || resize(&p.listed,size)!=nil ||
       resize(&p.worlds,size)!=nil) ||
       len(p.work)<rows && (reserve(&p.moving,rows)!=nil || reserve(&p.spare,rows)!=nil ||
       resize(&p.work,rows)!=nil) {
        p.seen_locals.gone=max(u64) // the next pass has not seen these rows
        return
    }
    n:=0
    if c.all || whole {
        for row in 0..<count(locals) {
            e:=entity_at(locals,row)
            if parent:=parent_of(h,e);parent==NONE || !has(locals,parent) {
                p.work[n].entity=e
                n+=1
            }
        }
        for i:=len(worlds.entities)-1;i>=0;i-=1 {
            if !has(locals,worlds.entities[i]) {remove(worlds,worlds.entities[i])}
        }
    } else {
        // Mark every candidate before pruning. A missing local breaks a branch.
        mark :: #force_inline proc(p:^Propagation,e:Entity,n:^int) {
            i:=entity_index(e)
            if p.computed[i]==p.pass {return}
            p.computed[i]=p.pass
            p.work[n^].entity=e
            n^+=1
        }
        for row in each_changed(locals,&c) {mark(p,entity_at(locals,row),&n)}
        for row in each_changed(worlds,&put_back) {
            if e:=entity_at(worlds,row);has(locals,e) {mark(p,e,&n)}
        }
        for e in moved {if has(locals,e) {mark(p,e,&n)}}
        for e in c.gone {
            if has(locals,e) {continue}
            remove(worlds,e)
            for child:=first_child(h,e);child!=NONE;child=next_sibling(h,child) {
                if has(locals,child) {mark(p,child,&n)}
            }
        }
        if n>1 {
            candidates:=p.work[:n]
            n=0
            roots: for item in candidates {
                for at:=parent_of(h,item.entity);at!=NONE;at=parent_of(h,at) {
                    if !has(locals,at) {break}
                    if p.computed[entity_index(at)]==p.pass {continue roots}
                }
                p.work[n].entity=item.entity
                n+=1
            }
        }
    }
    // Each level is disjoint. Only the owner stamps rows and queues structural changes.
    for first:=0;first<n; {
        level:=p.work[first:n]
        first=n
        batch:=Transform_Level{locals,h,read(worlds),p,level,tick}
        GRAIN :: 256
        if len(level)>=4*GRAIN && js!=nil && jobs.worker_count(js)>1 {
            jobs.parallel_for(js,jobs.OWNER,len(level),GRAIN,level_compute,&batch)
        } else {
            level_compute(&batch,0,len(level),jobs.OWNER)
        }
        for item in level {
            e:=item.entity
            row:=int(item.row)
            if row<0 {
                world:=p.worlds[entity_index(e)]
                add(worlds,e,World_Transform{world,world})
            } else {
                if item.changed {
                    current:=edit_dirty_at(worlds,row)
                    if tick {current.previous=current.transform}
                    current.transform=p.worlds[entity_index(e)]
                }
                if item.moving {moving_track(p,e)}
            }
            for child:=first_child(h,e);child!=NONE;child=next_sibling(h,child) {
                if !has(locals,child) {continue}
                p.work[n].entity=child
                n+=1
            }
        }
    }
    // A full walk after restore visits siblings in hierarchy order. Sparse
    // updates visit only dirty branches. Settle their row changes identically.
    if len(worlds.pending)-start>1 {
        slice.sort_by(worlds.pending[start:],proc(a,b:Pending) -> bool {return a.entity<b.entity})
    }
    // What moved the tick before and not in this one stops between two places.
    for e in previous_moving {
        if i:=entity_index(e);i<len(p.computed) && p.computed[i]==p.pass {continue}
        row:=row_of(worlds,e)
        if row>=0 && worlds.values[row].previous!=worlds.values[row].transform {
            world:=edit_dirty_at(worlds,row)
            world.previous=world.transform
        }
    }
    _=changes(worlds,&p.seen_worlds)
}

@(private)
Transform_Level :: struct {
    locals:^Table(Transform,.Read),
    hierarchy:Ref(Hierarchy),
    worlds:^Table(World_Transform,.Read),
    propagation:^Propagation,
    items:[]Transform_Work,
    tick:bool,
}

@(private)
level_compute :: proc(level:^Transform_Level,first,last,worker:int) {
    p:=level.propagation
    for &item in level.items[first:last] {
        e:=item.entity
        local,_:=get(level.locals,e)
        world:=to_math(local)
        if parent:=parent_of(level.hierarchy,e);parent!=NONE && has(level.locals,parent) {
            world=mm.transform_compose(p.worlds[entity_index(parent)],world)
        }
        i:=entity_index(e)
        p.worlds[i]=world
        p.computed[i]=p.pass
        row:=row_of(level.worlds,e)
        item.row=i32(row)
        if row>=0 {
            current:=level.worlds.values[row]
            previous:=level.tick?current.transform:current.previous
            item.moving=previous!=world
            item.changed=level.tick ? item.moving || previous!=current.previous :
                                     world!=current.transform
        }
    }
}

@(private)
moving_track :: proc(p:^Propagation,e:Entity) {
    i:=entity_index(e)
    if i>=len(p.listed) || p.listed[i]==p.ticks+1 {return}
    p.listed[i]=p.ticks+1
    append(&p.moving,e)
}

// The world transform of an entity from its locals, without waiting for the
// next propagation: for a function that moved something and needs it now.
world_of :: proc(locals:^Table(Transform,$A),parents:^Table(Parent,$B),e:Entity) -> (world:mm.Transform,ok:bool) {
    chain:[HIERARCHY_DEPTH+1]Entity
    n:=0
    at:=e
    for at!=NONE && n<len(chain) {
        if !has(locals,at) {break}
        chain[n]=at
        n+=1
        parent,has_parent:=get(parents,at)
        at=has_parent?parent.entity:NONE
    }
    if n==0 {return mm.TRANSFORM_IDENTITY,false}
    world=mm.TRANSFORM_IDENTITY
    for i:=n-1;i>=0;i-=1 {
        local,_:=get(locals,chain[i])
        world=mm.transform_compose(world,to_math(local))
    }
    return world,true
}

name_get :: proc(names:^Table(Name,$A),e:Entity) -> string {
    if row:=row_of(names,e);row>=0 {return base.text_get(names.values[row].text[:])}
    return ""
}

// The first entity with that name; NONE without one. It walks the names.
entity_named :: proc(names:^Table(Name,$A),text:string) -> Entity {
    for row in 0..<count(names) {
        if base.text_equal(names.values[row].text[:],text) {return entity_at(names,row)}
    }
    return NONE
}

name_make :: proc(text:string) -> (name:Name) {
    base.text_set(name.text[:],text)
    return
}
