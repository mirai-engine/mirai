package destruct

import "core:math/linalg"
import sorting "core:slice"
import "core:strings"
import "mirai:asset"
import "mirai:core"
import render "mirai:engine/render"
import physics "plugins:physics/runtime"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"

// A destructible is a breakable body of the simulation of physics, so its
// pieces collide with everything else and break in the step that hits them,
// and its bodies name the entity of the destructible. This library makes the
// breakable again when what it is made from changes, applies the damage the
// game asks for, and keeps what draws it equal to what the simulation says
// became of its pieces: the revision of the breakable says when to look again,
// so a world that went back in time is drawn like any other. Physics writes
// the Transform of the destructible and of its groups, proxies of its bodies.
// The server of a network session is the one that damages.

@(private)
Ctx :: struct {
    state:^physics.Physics_State,
    view:core.Ref(physics.Physics_State),
    cache:^Destruct_Cache,
    events:^Destruct_Events,
    assets:^host.Assets,
    app:^host.App,
    time:core.Time,
    es:^core.Entities,
    authority:core.Network_Role, // in a network session the server damages, and a client only applies what it is told
    destructibles:^core.Table(Destructible,.Read),
    colliders:^core.Table(physics.Collider,.Read),
    rigids:^core.Table(physics.Rigid_Body,.Read),
    collision:^physics.Collision_Settings,
    meshes:^core.Table(render.Mesh_Renderer,.Read),
    parents:^core.Table(core.Parent,.Read),
    states:^core.Table(Destructible_State),
    groups:^core.Table(Destructible_Group),
    elsewhere:^core.Table(render.Drawn_Elsewhere),
    transforms:^core.Table(core.Transform),
    ids:^core.Table(core.Id),
    problems:^core.Problems,
}

// How many bonds a piece the mesh is cut into may ask for: with about fifteen neighbours, each shared by two.
@(private)
CUT_BONDS :: 8

// Counts what the Destructibles of the world will ask of its simulation, for the capacities left at zero
// in Physics_Settings: the pieces and bonds of their .fracture, or those their mesh may be cut into. Until
// the simulation is made and, in Edit, whenever they change.
@(step="fixed",loops="game editor",stage="simulate",before="physics_prepare")
destruct_demand :: proc(
    demand:^physics.Physics_Demand,counted:^Destruct_Counted,state:core.Ref(physics.Physics_State),
    destructibles:^core.Table(Destructible,.Read),app:^host.App,time:core.Time,
) {
    if state.ready && (time.playing || time.dt>0) {return}
    registry:=app.assets.registry.revision if app.assets!=nil else 0
    if !(core.touched(destructibles,&counted.seen) | (counted.registry!=registry)) {return}
    counted.registry=registry
    next:physics.Physics_Demand
    types:asset.Types
    asset.types_init(&types,context.temp_allocator)
    last:base.Asset_Id
    pieces,bonds:=0,0
    for row in 0..<core.count(destructibles) {
        d:=core.at(destructibles,row)
        if d.fracture=={} {pieces,bonds=int(d.pieces),int(d.pieces)*CUT_BONDS}
        else if d.fracture!=last {pieces,bonds=fracture_size(app.assets,&types,d.fracture)}
        last=d.fracture
        next.breakables+=1
        next.pieces=i32(min(int(next.pieces)+pieces,physics.CAPACITY_MOST))
        next.bonds=i32(min(int(next.bonds)+bonds,physics.CAPACITY_MOST))
    }
    demand^=next
}

// What Physics_Demand was counted from.
@(storage)
Destruct_Counted :: struct {seen:core.Seen `mirai:"transient"`,registry:u64 `mirai:"transient"`}

// Destruct makes its destructibles and the proxies of their bodies in the
// simulation of physics (Physics_State is shared) and the entities of the
// bodies that come off. The step of the simulation that just ran damaged them
// already.
@(step="fixed",stage="react")
destruct_step :: proc(
    state:^physics.Physics_State,cache:^Destruct_Cache,requests:^Destruct_Requests,events:^Destruct_Events,
    authority:core.Ref(core.Network),app:^host.App,time:core.Time,commands:core.Commands,
    destructibles:^core.Table(Destructible,.Read),meshes:^core.Table(render.Mesh_Renderer,.Read),parents:^core.Table(core.Parent,.Read),
    states:^core.Table(Destructible_State),groups:^core.Table(Destructible_Group),
    elsewhere:^core.Table(render.Drawn_Elsewhere),transforms:^core.Table(core.Transform),ids:^core.Table(core.Id),
    colliders:^core.Table(physics.Collider,.Read),rigids:^core.Table(physics.Rigid_Body,.Read),collision:core.Ref(physics.Collision_Settings),jumps:core.Ref(core.Jumps),problems:^core.Problems,
) {
    assets:=app.assets
    if cache==nil || !state.ready || !time.playing || time.dt<=0 {return}
    room:=physics.breakable_room(core.ref(state))
    if !cache_make(cache,room) {
        core.report(problems,core.NONE,"destruct.memory","out of memory for the %d pieces and the %d bodies of Physics_Settings; no Destructible is made or mirrored until there is: lower them, or free memory",room.pieces,room.bodies)
        return
    }
    pending:=core.take(&requests.queue)
    waiting:=core.take(&requests.waiting)
    replays:=core.take(&requests.replays)
    states_asked:=core.take(&requests.states)
    poses_asked:=core.take(&requests.poses)
    pose_values:=core.take(&requests.pose_values)
    // A simulation that replaced the one the cache was made for holds the destructibles as they were there.
    replaced:=physics.simulation_replaced(state,&cache.epoch)
    if replaced {cache_remirror(cache)}
    cache.pass+=1
    c:=Ctx{
        state=state,view=core.ref(state),cache=cache,events=events,assets=assets,app=app,time=time,es=commands.entities,
        authority=authority.role,
        destructibles=destructibles,colliders=colliders,rigids=rigids,collision=collision.ptr,meshes=meshes,parents=parents,
        states=states,groups=groups,elsewhere=elsewhere,transforms=transforms,ids=ids,problems=problems,
    }
    if replaced {
        // The entries went with the cache: a destructible that left in the same tick is ended from its state.
        #reverse for e in states.entities[:core.count(states)] {
            if !core.has(destructibles,e) {entity_end(&c,e,nil)}
        }
    }
    if left:=core.changes(groups,&cache.seen[.Groups]);!left.all {
        for e in left.gone {physics.proxy_remove(state,e)}
    }
    gone,at:=core.changes(destructibles,&cache.seen[.Destructible]),0
    entry:Entry
    for e in core.entity_map_left(&cache.entries,destructibles,gone,&at,&entry) {
        entity_end(&c,e,&entry)
        entry_release(assets,&entry,time.tick)
    }
    // A change of what its pieces are of makes it again, whichever component says it; another value of its Destructible
    // it takes as it is. Without the geometry it was cut into nothing tells one from the other.
    for row in core.each_changed(destructibles,&gone) {
        e:=core.entity_at(destructibles,row)
        entry:=entry_find(cache,e)
        reconcile(&c,e,!replaced && (entry==nil || entry.prepared==nil))
    }
    rigid:=core.changes(rigids,&cache.seen[.Rigid_Body])
    for row in core.each_changed(rigids,&rigid) {reconcile(&c,core.entity_at(rigids,row),!replaced)}
    collider:=core.changes(colliders,&cache.seen[.Collider])
    for row in core.each_changed(colliders,&collider) {reconcile(&c,core.entity_at(colliders,row),false)}
    mesh:=core.changes(meshes,&cache.seen[.Mesh_Renderer])
    for row in core.each_changed(meshes,&mesh) {reconcile(&c,core.entity_at(meshes,row),false)}
    registry:=assets!=nil?assets.registry.revision:0
    if cache.role!=c.authority || cache.registry!=registry {
        cache.registry=registry
        cache.role=c.authority
        for e in states.entities[:core.count(states)] {reconcile(&c,e,false)}
    }
    if !time.resimulating {cuts_unpublish(cache,assets,app,time)}
    // Those whose pieces are being cut, and those a replayed state ended.
    for row in 0..<core.count(states) {
        st:=states.values[row]
        if st.waiting || !st.failed && !physics.breakable_valid(c.view,st.handle) {reconcile(&c,states.entities[row],false)}
    }
    events_apply(&c,waiting,pending,&requests.waiting)
    replays_apply(&c,states_asked,poses_asked,pose_values,replays)
    for row in 0..<core.count(states) {
        e:=states.entities[row]
        st:=states.values[row]
        shortfall_report(&c,e,st.handle)
        entry:=entry_find(cache,e)
        if entry==nil || entry.prepared==nil || !host.content_available(c.app,&entry.prepared.load) || entry.prepared.error!=.None || !physics.breakable_valid(c.view,st.handle) {continue}
        if revision:=physics.breakable_revision(c.view,st.handle);revision!=st.revision || !entry.mirrored || entry.restated {mirror(&c,e,core.edit_at(states,row),entry,revision)}
        if states.values[row].broken {bodies_pose(&c,entry,jumps.ptr!=nil?jumps.queue.items[:]:nil)}
    }
}

// Ends what exists for a destructible: its simulation destructible, its entities and the marks on its own.
@(private)
entity_end :: proc(c:^Ctx,e:core.Entity,entry:^Entry) {
    physics.proxy_remove(c.state,e)
    if handle:=physics.breakable_of(c.view,e);handle!=0 {physics.breakable_destroy(c.state,handle)}
    if core.has(c.states,e) {core.remove(c.states,e)}
    groups_end(c,e,entry)
    if core.has(c.elsewhere,e) {core.remove(c.elsewhere,e)}
}

// Ends the entities of the bodies that came off a destructible: those its entry tracks, or, for an entry
// that did not mirror it yet (the cache was made again), those of the table.
@(private)
groups_end :: proc(c:^Ctx,e:core.Entity,entry:^Entry) {
    if entry==nil || !entry.mirrored {
        for row in 0..<core.count(c.groups) {
            if c.groups.values[row].owner==e {group_drop(c,c.groups.entities[row])}
        }
    }
    if entry==nil {return}
    for b in entry.bodies {
        if b.group!=0 && b.entity!=core.NONE {group_drop(c,b.entity)}
    }
    clear(&entry.bodies)
}

@(private)
group_drop :: proc(c:^Ctx,e:core.Entity) {
    if !core.alive(c.es,e) {return}
    physics.proxy_remove(c.state,e)
    core.destroy(c.es,e)
}

// The simulation destructible of one entity made match what it is made of:
// made, made again when that changed (always with remake), or given what
// changed without touching its pieces: their collision, how it takes damage,
// how long its debris lasts.
@(private)
reconcile :: proc(c:^Ctx,e:core.Entity,remake:bool) {
    cache:=c.cache
    d,configured:=core.get(c.destructibles,e)
    if !configured {return}
    entry:=entry_take(cache,e)
    if entry==nil {
        core.report(c.problems,e,"destruct.memory","out of memory for the Destructible of this entity; it waits for the next tick: free memory")
        return
    }
    if entry.pass==cache.pass {return}
    entry.pass=cache.pass
    held,has:=core.get(c.states,e)
    st:=held
    static,has_mesh:=core.get(c.meshes,e)
    world,placed:=core.world_of(c.transforms,c.parents,e)
    scale:=linalg.abs(world.scale)
    collider,has_collider:=core.get(c.colliders,e)
    if !has_collider {collider=physics.COLLIDER_DEFAULT}
    rigid,has_rigid:=core.get(c.rigids,e)
    if !has_rigid {rigid=physics.RIGID_BODY_DYNAMIC}
    filter:=physics.collision_filter(c.collision,collider)
    key:=Prepared_Key{pieces=d.pieces,seed=d.seed,pattern=d.pattern,mesh=static.mesh,fracture=d.fracture,shape=static.shape,scale=scale,geometry=host.file_stamp(c.assets,static.mesh),authored=host.file_stamp(c.assets,d.fracture)}
    same:=!remake && (entry.prepared==nil || entry.prepared.key==key) && st.anchored==d.anchored && st.passive==(c.authority==.Client)
    if density,friction,restitution,made_filter,valid:=physics.breakable_surface(c.view,st.handle);valid {
        if same && density==collider.density && friction==collider.friction && restitution==collider.restitution {
            if made_filter!=filter {physics.breakable_set_filter(c.state,st.handle,filter)}
            tuned:=physics.BREAKABLE_DESC_DEFAULT
            if tuning_of(c,e,d,&tuned) {
                if !physics.breakable_tune(c.state,st.handle,tuned) {destructible_problem(c,e,.Invalid_Desc)}
                // Its debris may last another time.
                entry.interior,entry.restated=d.interior,true
            }
            if entry.prepared==nil || st.waiting {cache_recover(c,e,d,key,entry)}
            return
        }
    }
    if !(st.waiting && same) {
        if physics.breakable_valid(c.view,st.handle) {physics.breakable_destroy(c.state,st.handle)}
        groups_end(c,e,entry)
        visuals_release(c.assets,entry)
        entry.mirrored=false
        if core.has(c.elsewhere,e) {core.remove(c.elsewhere,e)}
        st=Destructible_State{}
    }
    st.passive,st.anchored=c.authority==.Client,d.anchored
    st.failed,st.waiting=true,false
    defer {
        if !has {core.add(c.states,e,st)}
        else if st!=held {core.edit(c.states,e)^=st}
    }
    if !has_mesh || !placed || scale.x==0 || scale.y==0 || scale.z==0 {
        why:=!has_mesh?"it has no Mesh_Renderer":!placed?"it has no Transform":"its scale has a zero axis"
        core.report(c.problems,e,"destruct.mesh","its Destructible has nothing to fracture: %s; give it a Mesh_Renderer with a closed mesh and a scale without zero axes",why)
        return
    }
    if d.fracture=={} && (d.pieces==0 || u64(d.pieces)>u64(len(cache.infos))) {
        core.report(c.problems,e,"destruct.pieces","its Destructible asks for %d pieces, and the simulation holds %d (Physics_Settings.pieces); ask for 1 to %d, or raise pieces",d.pieces,len(cache.infos),len(cache.infos))
        return
    }
    if entry.prepared==nil || entry.prepared.key!=key {
        if !prepare_start(c,entry,key) {
            name:[base.ASSET_ID_TEXT]u8
            core.report(c.problems,e,"destruct.geometry","mesh %s of its Destructible has no geometry to fracture: the mesh is missing or has no triangles, or memory ran out; give Mesh_Renderer.mesh a closed mesh of the assets",host.assets_name(c.assets,static.mesh,&name))
            return
        }
    }
    p:=entry.prepared
    if !host.content_available(c.app,&p.load) {
        st.failed,st.waiting=false,true
        return
    }
    if p.error==.Out_Of_Memory {
        name:[base.ASSET_ID_TEXT]u8
        core.report(c.problems,e,"destruct.memory","no memory to fracture mesh %s of its Destructible: it stays whole; free memory or lower Destructible.pieces",host.assets_name(c.assets,static.mesh,&name))
        return
    }
    if p.error!=.None {
        name:[base.ASSET_ID_TEXT]u8
        core.report(c.problems,e,"destruct.fracture","mesh %s of its Destructible cannot be fractured (%v): a mesh breaks only when it is closed; close it in the modelling tool, or give Destructible.fracture a .fracture asset",host.assets_name(c.assets,static.mesh,&name),p.error)
        return
    }
    entry.slots,entry.interior=p.interior+1,d.interior
    lo,hi:=p.desc.lo,p.desc.hi
    desc:=physics.BREAKABLE_DESC_DEFAULT
    desc.fracture=&p.fracture
    desc.position,desc.rotation=world.position,world.rotation
    desc.density,desc.friction,desc.restitution=collider.density,collider.friction,collider.restitution
    desc.gravity_scale,desc.type=rigid.gravity_scale,physics.Body_Type(rigid.type)
    desc.filter=filter
    desc.piece_anchors,desc.bond_strength=p.anchors[:],p.connection_strength[:]
    if !tuning_of(c,e,d,&desc) {return}
    desc.user_data=u64(e)
    margin:=0.02*(hi-lo)+0.01
    base_box:=[1]mm.Aabb{{lo-margin,{hi.x+margin.x,lo.y+margin.y,hi.z+margin.z}}}
    if d.anchored {desc.anchors=base_box[:]}
    handle,error:=physics.breakable_create(c.state,desc)
    if error!=.None {
        destructible_problem(c,e,error)
        return
    }
    st.failed,st.handle=false,handle
    if core.has(c.transforms,e) {physics.proxy_set(c.state,e,physics.breakable_body(c.view,handle))}
    count:=min(physics.breakable_pieces(c.view,handle,cache.infos),len(cache.infos))
    visuals_source(cache,c.assets,c.problems,e,entry,cache.infos[:count])
}

// What a Destructible says that its pieces do not depend on (physics.breakable_tune), into desc.
@(private)
tuning_of :: proc(c:^Ctx,e:core.Entity,d:Destructible,desc:^physics.Breakable_Desc) -> bool {
    if !(d.debris_lifetime>=0) || f64(d.debris_lifetime)/f64(c.time.dt)>f64(max(u32))-.5 {
        core.report(c.problems,e,"destruct.lifetime","Destructible.debris_lifetime (%v s) is negative, not finite or longer than the ticks can count; give 0 or more seconds",d.debris_lifetime)
        return false
    }
    desc.strength,desc.min_impact_speed,desc.brittleness=d.strength,d.min_impact_speed,d.brittleness
    desc.collapse,desc.impact_damage,desc.passive=d.collapse,d.impact_damage,c.authority==.Client
    desc.debris_ticks=u32(core.ticks_of(c.time,d.debris_lifetime))
    return true
}

@(private)
destructible_problem :: proc(c:^Ctx,e:core.Entity,error:physics.Breakable_Error) {
    why,fix:string
    switch error {
    case .None:
    case .Invalid_Desc: why,fix="a value of the Destructible or of its Collider is not valid","give it a strength and a min_impact_speed of 0 or more, a brittleness from 0 to 1, a positive density, and finite values"
    case .Invalid_Mesh: why,fix="its mesh has open, degenerate or non-convex pieces",
        "split complex concavities into closed convex solids and bond them in the .fracture asset"
    case .No_Pieces:    why,fix="its mesh gave no pieces","give it a closed mesh with volume"
    case .Capacity:     why,fix="the simulation has no room for it","raise the breakables, pieces, bonds, hulls, shapes or bodies of Physics_Settings"
    case .Out_Of_Memory: why,fix="there is no memory to cut its mesh","free memory or lower Destructible.pieces"
    }
    core.report(c.problems,e,"destruct.create","the simulation refused its Destructible: %s; %s",why,fix)
}

@(private,rodata)
CAPACITY_SETTINGS:=[physics.Break_Capacity]string{.Pieces="Physics_Settings.pieces",.Hulls="Physics_Settings.hulls",.Bonds="Physics_Settings.bonds",.Shapes="Physics_Settings.shapes",.Bodies="Physics_Settings.bodies"}

// What the simulation could not give a destructible in this tick, as its problems.
@(private)
shortfall_report :: proc(c:^Ctx,e:core.Entity,handle:physics.Breakable_Handle) {
    events,refused:=physics.breakable_shortfall(c.view,handle)
    if events>0 {
        core.report(c.problems,e,"destruct.events","%d fracture events of its Destructible did not fit in one tick, which lists %d of them (Physics_Settings.events): they were applied, and not told to the game or sent to the clients; raise events",events,physics.breakable_room(c.view).events)
    }
    if refused=={} {return}
    names:[160]u8
    b:=strings.builder_from_bytes(names[:])
    for capacity in refused {
        if strings.builder_len(b)>0 {strings.write_string(&b,", ")}
        strings.write_string(&b,CAPACITY_SETTINGS[capacity])
    }
    core.report(c.problems,e,"destruct.capacity","the simulation had no room for a fracture or a cut of its Destructible, which left those pieces as they were: raise %s; a destructible keeps every piece it cut, removed or let expire until it is destroyed, and a cut takes two pieces and two hulls",strings.to_string(b))
}

// The geometry of the pieces of a destructible the simulation kept while this cache did not: a world
// that went back in time, or a copy. Its groups draw again once it is cut.
@(private)
cache_recover :: proc(c:^Ctx,e:core.Entity,d:Destructible,key:Prepared_Key,entry:^Entry) {
    st:=core.edit(c.states,e)
    if st==nil {return}
    if entry.prepared==nil && !prepare_start(c,entry,key) {st.failed=true;return}
    st.waiting=!host.content_available(c.app,&entry.prepared.load)
    if st.waiting || entry.prepared.error!=.None {return}
    entry.slots,entry.interior=entry.prepared.interior+1,d.interior
    count:=min(physics.breakable_pieces(c.view,st.handle,c.cache.infos),len(c.cache.infos))
    visuals_source(c.cache,c.assets,c.problems,e,entry,c.cache.infos[:count])
}

// Makes the bodies of a destructible what its pieces are on now: each with the pieces drawn on it, and
// each that came off, debris aside, with an entity of its own. What the entry had of a body that stays,
// its entity and its poses, is kept.
@(private)
mirror :: proc(c:^Ctx,e:core.Entity,st:^Destructible_State,entry:^Entry,revision:u32) {
    cache:=c.cache
    count:=min(physics.breakable_pieces(c.view,st.handle,cache.infos),len(cache.infos))
    pieces:=cache.infos[:count]
    if !entry.mirrored {visuals_source(cache,c.assets,c.problems,e,entry,pieces)}
    // Every half gets its geometry, in the world or not: a later cut starts from it.
    for piece in pieces {
        if piece.parent>=0 && !visual_cut(cache,c.assets,entry,piece) {
            core.report(c.problems,e,"destruct.cut","a piece of its Destructible has no geometry: cutting the mesh of the piece it came from left nothing, or memory ran out; it collides, and is not drawn")
        }
    }
    cache.mark+=1
    clear(&cache.bodies)
    detached:u32
    for piece in pieces {
        if piece.body=={} {
            detached+=u32(.Debris in piece.flags)
            continue
        }
        slot:=base.handle_index(base.Handle(piece.body))
        if cache.marks[slot]!=cache.mark {
            cache.marks[slot],cache.body_of[slot]=cache.mark,i32(len(cache.bodies))
            append(&cache.bodies,Body_Draw{body=piece.body,group=piece.group,fade={1,1},posed=max(u64),expire=max(u64)})
        }
        b:=&cache.bodies[cache.body_of[slot]]
        b.count+=1
        b.debris||=.Debris in piece.flags
        // Read again each time: a state or poses replayed may have given it another life.
        if piece.remaining!=max(u32) {b.expire=min(b.expire,c.time.tick+u64(piece.remaining))}
        b.center+=piece.center*piece.volume
        b.volume+=piece.volume
        detached+=u32(piece.group!=0)
    }
    first:i32
    for &b in cache.bodies {
        b.first=first
        first+=b.count
        b.count=0
        if b.volume>0 {b.center/=b.volume}
    }
    if resize(&entry.drawn,int(first))!=nil {
        core.report(c.problems,e,"destruct.memory","out of memory for the pieces of its broken Destructible: they collide, and are not drawn; free memory")
        clear(&entry.drawn)
        for &b in cache.bodies {b.first,b.count=0,0}
    } else {
        unmade:=false
        for piece in pieces {
            if piece.body=={} {continue}
            b:=&cache.bodies[cache.body_of[base.handle_index(base.Handle(piece.body))]]
            visual,at:=visual_find(cache,entry,piece.id)
            entry.drawn[b.first+b.count]=at
            b.count+=1
            if visual!=nil && revision!=0 && c.assets!=nil && visual_mesh_of(c.assets,entry,visual)=={} && len(visual_mesh(entry,visual).indices)>0 {unmade=true}
        }
        if unmade {
            core.report(c.problems,e,"destruct.piece_mesh","the mesh of a piece of its broken Destructible was not made: memory ran out; that piece collides and is not drawn: free memory, or use fewer pieces")
        }
    }
    // An entry made again for a destructible that kept its groups (a simulation that was replaced, a world
    // that went back in time) finds their entities in the table, once; those of no body end.
    if !entry.mirrored && len(entry.bodies)==0 && (revision!=0 || st.broken || st.revision!=0) {
        for row in 0..<core.count(c.groups) {
            group,held:=c.groups.values[row],c.groups.entities[row]
            if group.owner!=e || !core.alive(c.es,held) {continue}
            found:=false
            for &b in cache.bodies {
                if b.group!=group.group || b.group==0 || b.debris || b.entity!=core.NONE {continue}
                b.entity,found=held,true
                break
            }
            if !found {group_drop(c,held)}
        }
    }
    // What stays of the bodies it had; the entities of the others end.
    for old in entry.bodies {
        found:=-1
        if revision!=0 {
            slot:=base.handle_index(base.Handle(old.body))
            if int(slot)<len(cache.marks) && cache.marks[slot]==cache.mark && cache.bodies[cache.body_of[slot]].group==old.group {
                found=int(cache.body_of[slot])
            } else {
                // A state that made its bodies again keeps the groups, not the handles.
                for b,at in cache.bodies {if b.group==old.group {found=at;break}}
            }
        }
        if found<0 || cache.bodies[found].debris!=old.debris {
            if old.group!=0 && old.entity!=core.NONE {group_drop(c,old.entity)}
            continue
        }
        b:=&cache.bodies[found]
        b.entity,b.previous,b.current,b.posed,b.fade=old.entity,old.previous,old.current,old.posed,old.fade
    }
    for &b in cache.bodies {
        switch {
        case b.group==0: b.entity=e
        case b.debris: b.entity=core.NONE
        case: group_sync(c,e,&b)
        }
        physics.breakable_body_name(c.state,b.body,b.entity!=core.NONE?b.entity:e)
    }
    clear(&entry.bodies)
    if _,err:=append(&entry.bodies,..cache.bodies[:]);err!=nil {
        core.report(c.problems,e,"destruct.memory","out of memory for the bodies of its broken Destructible: they collide, and are not drawn; free memory")
    }
    if revision!=0 {
        if !core.has(c.elsewhere,e) {core.add(c.elsewhere,e,render.Drawn_Elsewhere{})}
    } else if core.has(c.elsewhere,e) {
        core.remove(c.elsewhere,e)
    }
    if detached>st.detached && entry.event_tick==c.time.tick {
        core.push(&c.events.fractured,Fracture{entity=e,kind=entry.event.kind,point=entry.event.point,impulse=entry.event.vector,pieces=detached-st.detached})
    }
    st.revision,st.broken,st.detached=revision,revision!=0,detached
    entry.mirrored,entry.restated=true,false
}

// The entity of a body that came off a destructible: at the center of mass of its pieces, with the axes
// of the destructible, a proxy of the body.
@(private)
group_sync :: proc(c:^Ctx,owner:core.Entity,b:^Body_Draw) {
    if b.entity==core.NONE || !core.alive(c.es,b.entity) || !core.has(c.groups,b.entity) {
        b.entity=core.create(c.es)
        if b.entity==core.NONE {
            core.report(c.problems,owner,"destruct.memory","out of memory for the entity of a body that came off its Destructible: it collides and is drawn, and nothing names it; free memory")
            return
        }
        body,_:=physics.body_pose(c.view,b.body)
        pose:=core.TRANSFORM_IDENTITY
        pose.position,pose.rotation=body.p+mm.quat_rotate(body.q,b.center),body.q
        core.add(c.transforms,b.entity,pose)
        core.add(c.groups,b.entity,Destructible_Group{owner=owner,group=b.group})
        group_identify(c,owner,b.entity,b.group)
    }
    // The rows of an entity made in this tick land at the settle: its proxy does not wait for them.
    physics.proxy_set(c.state,b.entity,b.body,b.center)
}

// Where each body of a broken destructible is at this tick, and how much of it shows: what the frames
// until the next tick draw.
// A body whose entity jumped this tick (core.Jumps: a teleport) is drawn from where it was, moved as it was.
@(private)
bodies_pose :: proc(c:^Ctx,entry:^Entry,jumped:[]core.Jump) {
    tick:=c.time.tick
    for &b in entry.bodies {
        if b.posed==tick {continue}
        pose,ok:=physics.body_pose(c.view,b.body)
        if !ok {continue}
        fade:f32=1
        if b.expire!=max(u64) {fade=clamp(f32(core.seconds_of(c.time,b.expire>tick?b.expire-tick:0))/DEBRIS_FADE_SECONDS,0,1)}
        if b.posed!=max(u64) && b.posed+1==tick {
            b.previous,b.fade[0]=b.current,b.fade[1]
            for jump in jumped {
                if jump.entity!=b.entity || b.entity==core.NONE {continue}
                moved:=mm.transform_compose(jump.by,{b.previous.p,b.previous.q,{1,1,1}})
                b.previous={moved.position,moved.rotation}
            }
        } else {
            b.previous,b.fade[0]=pose,fade
        }
        b.current,b.fade[1],b.posed=pose,fade,tick
    }
}

// What damaged the destructibles in this tick: the contacts of the step and what the game asked for. What is
// asked of one destructible to strain it applies at once, however many requests and bodies, between its cuts.
@(private)
events_apply :: proc(c:^Ctx,waiting,requests:[]Destruct_Request,retry:^core.Queue(Destruct_Request)) {
    cache:=c.cache
    listed:=physics.breakable_events(c.view)
    for first:=0;first<len(listed); {
        last:=first+1
        for last<len(listed) && listed[last].breakable==listed[first].breakable {last+=1}
        if e:=physics.breakable_entity(c.view,listed[first].breakable);core.has(c.states,e) {
            if entry:=entry_find(cache,e);entry!=nil {events_note(c,e,entry,listed[first:last])}
        }
        first=last
    }
    if c.authority==.Client {return}
    clear(&cache.asked)
    for batch in ([2][]Destruct_Request{waiting,requests}) {for request in batch {
        asked:=Asked{request=request}
        if group,has:=core.get(c.groups,request.entity);has {
            asked.body,asked.entity=physics.body_of(c.view,request.entity),group.owner
            if asked.body==0 {
                if core.has(c.destructibles,group.owner) {core.push(retry,request)}
                continue
            }
        } else if request.kind==.Remove {continue}
        st,has:=core.get(c.states,asked.entity)
        if !has || entry_find(cache,asked.entity)==nil || !physics.breakable_valid(c.view,st.handle) {
            if core.has(c.destructibles,asked.entity) && (!has || st.waiting || !st.failed) {core.push(retry,request)}
            continue
        }
        if _,err:=append(&cache.asked,asked);err!=nil {
            core.report(c.problems,asked.entity,"destruct.memory","out of memory for what is asked of its Destructible in a tick; it waits for the next: free memory")
            core.push(retry,request)
        }
    }}
    // Those of one destructible keep their order.
    sorting.stable_sort_by(cache.asked[:],proc(a,b:Asked) -> bool {return u64(a.entity)<u64(b.entity)})
    for first:=0;first<len(cache.asked); {
        last:=first+1
        if physics.break_strains_kind(cache.asked[first].kind) {
            for last<len(cache.asked) && cache.asked[last].entity==cache.asked[first].entity && physics.break_strains_kind(cache.asked[last].kind) {last+=1}
        }
        asked_apply(c,cache.asked[first:last])
        first=last
    }
}

// Applies what was asked of one destructible: a cut or a removal, or strains, at once. One event per request
// and body, so each can travel in the frame of its body.
@(private)
asked_apply :: proc(c:^Ctx,asked:[]Asked) {
    cache:=c.cache
    e:=asked[0].entity
    st,_:=core.get(c.states,e)
    entry:=entry_find(cache,e)
    count:=min(physics.breakable_pieces(c.view,st.handle,cache.infos),len(cache.infos))
    cache.mark+=1
    bodies:=0
    for piece,at in cache.infos[:count] {
        if piece.body=={} || .Debris in piece.flags {continue}
        slot:=base.handle_index(base.Handle(piece.body))
        if cache.marks[slot]==cache.mark {continue}
        cache.marks[slot]=cache.mark
        cache.firsts[bodies]=i32(at)
        bodies+=1
    }
    clear(&cache.strains)
    for request in asked {
        for first in cache.firsts[:bodies] {
            piece:=&cache.infos[first]
            if request.body!={} && piece.body!=request.body {continue}
            event:=request.event
            event.breakable,event.piece=st.handle,piece.id
            if _,err:=append(&cache.strains,event);err!=nil {
                core.report(c.problems,e,"destruct.memory","out of memory for the damage asked of its Destructible in a tick: part of it was not done; free memory")
                break
            }
        }
    }
    if physics.break_strains_kind(asked[0].kind) {
        events_note(c,e,entry,physics.break_strains(c.state,cache.strains[:]))
        return
    }
    for event in cache.strains {
        applied,changed,_:=physics.break_apply(c.state,event)
        if changed {events_note(c,e,entry,{applied})}
    }
}

// Keeps the strongest event of the tick: what Fracture tells.
@(private)
event_applied :: proc(c:^Ctx,entry:^Entry,event:physics.Break_Event) {
    if entry.event_tick!=c.time.tick || linalg.length2(event.vector)>linalg.length2(entry.event.vector) || event.kind==.Slice {
        entry.event=event
        entry.event_tick=c.time.tick
    }
}
