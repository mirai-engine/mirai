package physics

import "core:hash/xxhash"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "mirai:asset"
import "mirai:core"
import "mirai:host"
import "mirai:std/base"
import render "mirai:engine/render"
import sim "plugins:physics/runtime/sim"
import scene "mirai:engine/scene"
import volume "mirai:engine/volume"
import "mirai:std/jobs"
import mm "mirai:std/math"

// Keeps the simulation of a world equal to its Rigid_Body, Collider,
// Character and Joint rows, steps it and brings the poses back. The rows are
// the authority for what exists; the simulation is the authority for the pose
// of every entity that has a body or a character, which is why those
// components lock the Transform: the game moves them by requests.
//
// In the editor loop nothing is stepped: bodies follow the world transform of
// their entity and the Transform is never written.

POSE_EPSILON :: 1e-5 // m, and the same in the w of the rotation between two poses

// Bodies, compound shapes and characters a tick makes or lets go: what a
// section brings or takes in one settle spreads over the next ticks.
BODIES_PER_TICK :: 1024

@(private)
Parallel :: struct {jobs:^jobs.Job_System}

@(private)
jobs_parallel_for :: proc(link:^Parallel,count,grain:int,data:rawptr,body:proc(data:rawptr,first,last,worker:int)) {
    jobs.parallel_for(link.jobs,jobs.OWNER,count,max(grain,1),body,data)
}

@(private)
jobs_workers :: proc(job_system:^jobs.Job_System) -> int {return max(jobs.worker_count(job_system),1)}

@(private)
Sync :: struct {
    state:^Physics_State,
    app:^host.App,
    meshes:^Collider_Meshes,
    playing:bool,
    dt:f32,
    entities:^core.Entities,
    pending:^core.Table(scene.Prefab_Pending,.Read),
    instances:^core.Table(scene.Prefab_Instance,.Read),
    rigids:^core.Table(Rigid_Body,.Read),
    colliders:^core.Table(Collider,.Read),
    characters:^core.Table(Character,.Read),
    volumes:^core.Table(volume.Volume,.Read),
    splines:^core.Table(volume.Spline,.Read), // whose points close the loop of an Outline
    statics:^core.Table(render.Mesh_Renderer,.Read),
    fields:^core.Table(Collider_Field,.Read), // nil for whoever syncs without them
    parents:^core.Table(core.Parent,.Read),
    carried:^core.Table(core.Carried,.Read), // what rides a mount, and what hangs from it, has no body
    hierarchy:core.Ref(core.Hierarchy), // without it every sync is whole
    names:^core.Table(core.Name,.Read),
    collision:^Collision_Settings,
    collision_changed:bool, // the settings differ from those the filters were made with
    transforms:^core.Table(core.Transform),
    motions:^core.Table(core.Motion),
    targets:^core.Table(core.Pose_Target,.Read),
    grouped:bool, // Motion.island has the groups of this step
    character_states:^core.Table(Character_State),
    jumps:^core.Jumps, // nil for whoever steps the simulation by hand
    places:[]core.Place_Request,
    problems:^core.Problems,
    changes:[9]core.Changes, // of Rigid_Body, Collider, Character, Volume, Spline, Mesh_Renderer, Parent, Carried and Collider_Field since Physics_State.rows_seen
    written:core.Changes,    // of Transform since the last tick: what another function wrote
    budget:int,   // what the tick may still make or let go
    waiting:bool, // something waits for the next tick
    reason:Full_Sync_Reason, // when changed_sync returned false
    retry_all:bool, // a pending change cannot be recovered from the empty links
    unmade:bool,  // a body, a character or a shape found no room
}

// Makes the simulation of the world when it has none, before what asks of
// its bodies in the tick looks for them, and gives the queries of the world.
// Nothing moves in Edit, where every body is as its rows: one that outgrew its
// simulation makes it again, so Play starts with room for it.
@(step="fixed",prepare,loops="game editor",stage="simulate")
physics_prepare :: proc(
    state:^Physics_State,settings:core.Ref(Physics_Settings),queries:^core.World_Queries,job_system:^jobs.Job_System,problems:^core.Problems,
    demand:core.Ref(Physics_Demand),time:core.Time,rigids:^core.Table(Rigid_Body,.Read),colliders:^core.Table(Collider,.Read),
    characters:^core.Table(Character,.Read),joints:^core.Table(Joint,.Read),fluids:^core.Table(Fluid,.Read),
) {
    if editing:=!time.playing && time.dt<=0;!state.ready || editing {
        breaks:=demand.ptr^ if demand.ptr!=nil else {}
        asked:=world_demand(len(rigids.entities),len(colliders.entities),len(characters.entities),len(joints.entities),len(fluids.entities),breaks)
        if state.ready && capacities_outgrown(state.world.desc,settings_capacities(settings.ptr^,asked)) {physics_state_reset(state)}
        if state_make(state,settings.ptr,job_system,problems,asked) {queries.ready=true;return}
    }
    queries.ready=state.ready
}

@(private)
capacities_outgrown :: proc "contextless" (made:sim.World_Desc,wanted:Physics_Settings) -> bool {
    return made.body_capacity<int(wanted.bodies) || made.shape_capacity<int(wanted.shapes) || made.contact_capacity<int(wanted.contacts) ||
        made.joint_capacity<int(wanted.joints) || made.character_capacity<int(wanted.characters) || made.fluid_capacity<int(wanted.fluids) ||
        made.breakable_capacity<int(wanted.breakables) || made.piece_capacity<int(wanted.pieces) || made.bond_capacity<int(wanted.bonds) ||
        made.hull_capacity<int(wanted.hulls) || made.mesh_capacity<int(wanted.meshes) || made.heightfield_capacity<int(wanted.heightfields) || made.volume_capacity<int(wanted.volumes)
}

@(step="fixed",prepare,loops="game editor",stage="simulate",after="places_drop",stale="World_Transform")
physics_step :: proc(
    state:^Physics_State,settings:core.Ref(Physics_Settings),requests:^Body_Requests,events:^Physics_Events,meshes:^Collider_Meshes,
    app:^host.App,time:core.Time,
    rigids:^core.Table(Rigid_Body,.Read),colliders:^core.Table(Collider,.Read),characters:^core.Table(Character,.Read),moves:^core.Table(Character_Move),
    joints:^core.Table(Joint),statics:^core.Table(render.Mesh_Renderer,.Read),parents:^core.Table(core.Parent,.Read),names:^core.Table(core.Name,.Read),
    transforms:^core.Table(core.Transform),motions:^core.Table(core.Motion),targets:^core.Table(core.Pose_Target,.Read),
    character_states:^core.Table(Character_State),joint_states:^core.Table(Joint_State),fluids:^core.Table(Fluid,.Read),
    joint_requests:^Joint_Requests,
    collision:core.Ref(Collision_Settings),sync_check:core.Ref(core.Sync_Check),simulation_hash:^core.Simulation_Hash,
    jumps:^core.Jumps,problems:^core.Problems,
    gravities:^core.Table(volume.Gravity,.Read),volumes:^core.Table(volume.Volume,.Read),worlds:^core.Table(core.World_Transform,.Read),
    fluid_waves:^core.Table(Fluid_Waves,.Read),winds:^core.Table(volume.Wind,.Read),
    hierarchy:core.Ref(core.Hierarchy),splines:^core.Table(volume.Spline,.Read),ground:core.Ref(core.Ground_Queries),world:core.World_Ref,
    sections:^core.Table(scene.Scene_Reference,.Read),carried:^core.Table(core.Carried,.Read),fields:^core.Table(Collider_Field,.Read),
) {
    if !state_make(state,settings.ptr,&app.jobs,problems) {
        core.queue_clear(&requests.queue)
        core.queue_clear(&requests.pending_places)
        return
    }
    w:=&state.world
    defer sim.static_bounds_update(w)
    lying:=splines!=nil && core.count(splines)>0
    fluid_scope:=host.profile_part(app,"physics fluids")
    fluids_sync(state,fluids,volumes,transforms,parents,problems,fluid_waves,winds,worlds,splines,lying?core.ground_query(core.world_read(world),ground):{},lying && ground.ptr!=nil?ground.changed.items[:]:nil,sections)
    base.profile_end(fluid_scope)
    if !events_reserve(events,w.desc.event_capacity) {
        memory_problem(problems,core.NONE,"the events of the physics, so nothing is simulated in this tick")
        core.queue_clear(&requests.queue)
        core.queue_clear(&requests.pending_places)
        return
    }
    state.pass+=1
    s:=Sync{
        state=state,app=app,meshes=meshes,playing=time.playing && time.dt>0,dt=time.dt,
        rigids=rigids,colliders=colliders,characters=characters,volumes=volumes,splines=splines,statics=statics,fields=fields,parents=parents,hierarchy=hierarchy,names=names,carried=carried,
        transforms=transforms,motions=motions,targets=targets,character_states=character_states,jumps=jumps,problems=problems,
        budget=BODIES_PER_TICK,
    }
    // Bodies that wait for the next tick keep a load from being resident.
    defer host.load_report(app,.Physics,s.waiting)
    s.collision=settings_or_default(collision.ptr)
    if state.collision!=s.collision^ {
        state.collision=s.collision^
        s.collision_changed=true
        state.synced=0
    }
    if s.collision_changed || !state.pushes_set {
        rules:[COLLISION_PUSH_CAPACITY]sim.Push_Rule
        count:=collision_push_rules(s.collision,&rules)
        cap:=s.collision.character_push_force
        if !(cap>=0 && cap<=max(f32)) {
            core.report(problems,core.NONE,"physics.collision_push","Character push force must be finite and nonnegative; fix Collision_Settings.character_push_force")
            cap=COLLISION_SETTINGS_DEFAULT.character_push_force
        }
        sim.world_set_push_rules(w,rules[:count],cap)
        collision_surfaces_apply(w,s.collision,problems)
        state.pushes_set=true
        for push,i in s.collision.pushes {
            if push.force==0 || push.force>0 && push.force<=max(f32) && int(push.a)<COLLISION_CATEGORY_CAPACITY && int(push.b)<COLLISION_CATEGORY_CAPACITY {continue}
            core.report(problems,core.NONE,"physics.collision_push","push %d of Collision_Settings (categories '%s' and '%s', %v N) is not applied: both categories need to fit Collision_Layers, and the force finite; fix it, or clear its force",i,collision_name(app.info,Collision_Category,i64(push.a)),collision_name(app.info,Collision_Category,i64(push.b)),push.force)
        }
        at,undeclared:=0,0
        first_field:string
        first_index:int
        first_value:i64
        for field,index,value in collision_settings_undeclared(s.collision,app.info,&at) {
            if undeclared==0 {first_field,first_index,first_value=field,index,value}
            undeclared+=1
        }
        if undeclared>0 {
            core.report(problems,core.NONE,"physics.collision_settings","Collision_Settings.%s[%d] configures the value %d, which no code declares (%d entries configure undeclared values); declare it as a constant of Collision_Category or Collision_Preset (CATEGORY_NAME :: physics.Collision_Category(%d)), or remove the entry",first_field,first_index,first_value,undeclared,first_value)
        }
    }
    seen,transforms_seen:=state.rows_seen,state.transforms_seen
    s.changes={
        core.changes(rigids,&seen[0]),core.changes(colliders,&seen[1]),core.changes(characters,&seen[2]),
        volumes!=nil?core.changes(volumes,&seen[3]):{},splines!=nil?core.changes(splines,&seen[4]):{},
        core.changes(statics,&seen[5]),core.changes(parents,&seen[6]),carried!=nil?core.changes(carried,&seen[7]):{},
        fields!=nil?core.changes(fields,&seen[8]):{},
    }
    s.written=core.changes(s.transforms,&transforms_seen)
    // Nothing the bodies are made from was written: they are as they were.
    structure:=sync_structure(&s)
    synced:=state.sealed_key!=0 && !state.pending_links && sync_seen(&s,structure)==state.synced && !unmade_room(state)
    ran:=!synced
    // What the rows written since reach is all that changed, where they say what that is.
    syncing:host.Load_Scope
    if ran {syncing=host.load_phase_begin(app,.Physics,host.LOAD_NO_ZONE)}
    // Replay can consume the asset change before the next live sync.
    if !time.resimulating {collider_meshes_prune(meshes,app)}
    asked:=core.take(&requests.queue)
    s.places=core.take(&requests.pending_places)
    if world.info!=nil && (len(asked)>0 || len(state.deferred)>0) {
        s.entities=core.world_entities(world)
        s.pending=core.read(core.world_table_of(world,scene.Prefab_Pending))
        s.instances=core.read(core.world_table_of(world,scene.Prefab_Instance))
    }
    whole:=ran && !changed_sync(&s,asked)
    if ran && !whole {synced=!s.waiting}
    if whole {
        scope:=host.profile_part(app,"physics full sync")
        defer base.profile_end(scope)
        state.touched_all=true
        #reverse for &link,at in state.links.values {
            e:=state.links.entities[at]
            if link.kind==.Proxy || !core.carried_under(carried,parents,e) && (core.has(rigids,e) || core.has(colliders,e) || core.has(characters,e) || zone_collider(&s,e).kind!=.External) {continue}
            if link.kind!=.None {
                if s.budget==0 {
                    s.waiting,s.retry_all=true,true
                    continue
                }
                s.budget-=1
            }
            if link_moves(&s,&link) && !body_off(&s,e) {motion_stop(&s,e)}
            link_release(&s,&link)
            links_remove_at(state,at)
        }
        // Without room for their links the bodies wait for the next tick.
        if synced=links_reserve(&s);synced {
            creating:=full_body_scope(app,s.reason)
            requested_bodies_sync(&s,asked)
            // Of the rest, make the ground before the bodies that would fall through it.
            for row in 0..<core.count(colliders) {
                if e:=core.entity_at(colliders,row);!core.has(rigids,e) && !core.has(characters,e) {entity_sync(&s,e)}
            }
            for row in 0..<core.count(rigids) {
                if core.at(rigids,row).type==.Static {entity_sync(&s,core.entity_at(rigids,row))}
            }
            if volumes!=nil {
                for row in 0..<core.count(volumes) {
                    if e:=core.entity_at(volumes,row);zone_collider(&s,e).kind!=.External {entity_sync(&s,e)}
                }
            }
            for row in 0..<core.count(rigids) {entity_sync(&s,core.entity_at(rigids,row))}
            for row in 0..<core.count(colliders) {entity_sync(&s,core.entity_at(colliders,row))}
            for row in 0..<core.count(characters) {entity_sync(&s,core.entity_at(characters,row))}
            base.profile_end(creating)
            synced=!s.waiting
            state.unmade=s.unmade?{w.body_count,w.character_count,w.shape_count}:{}
            // Without them changed_sync and poses_write have no room and every tick looks at all the bodies.
            if reserve(&state.sealed,core.count(rigids)+core.count(colliders)+core.count(characters)+(volumes!=nil?core.count(volumes):0))!=nil || reserve(&state.touched,2*len(state.links.values))!=nil {
                memory_problem(problems,core.NONE,"the bodies whose Transform changes, so every tick looks at all of them")
            }
        } else {memory_problem(problems,core.NONE,"the links from entities to the simulation, so no body changes in this tick")}
    }
    if ran {host.load_phase_end(app,syncing,BODIES_PER_TICK-s.budget)}
    // A creation that waits for its mesh or its turn already has an empty link.
    // A deferred removal or edit still needs the original row stamps on retry.
    state.pending_links=s.waiting && !s.retry_all && state.unmade=={}
    if !synced && !state.pending_links {state.sealed_key=0}
    // What the tick writes itself, the poses of its bodies, is not a change to them.
    defer if synced || state.pending_links {
        state.synced=sync_seen(&s,sync_structure(&s))
        if ran {state.sealed_key=sealed_key(&s)}
        state.rows_seen=seen
        state.assets_seen=app.assets!=nil?{app.assets.structure,app.assets.revision}:{}
        _=core.changes(s.transforms,&state.transforms_seen)
    }

    // Only a Character or a Collider that came or went leaves a row of theirs without its owner.
    owners:=s.changes[1].written || len(s.changes[1].gone)>0 || s.changes[2].written || len(s.changes[2].gone)>0
    if whole || ran && owners {
        for row in 0..<core.count(moves) {
            e:=core.entity_at(moves,row)
            if !character_owner(characters,colliders,e) {core.remove(moves,e)}
        }
        for row in 0..<core.count(character_states) {
            e:=core.entity_at(character_states,row)
            if !character_owner(characters,colliders,e) {core.remove(character_states,e)}
        }
    }

    requests_resume(&s)
    requests_apply(&s,asked)
    places_apply(&s)
    if s.playing {joints_sync(&s,joints,joint_states)}
    joint_requests_apply(&s,joints,joint_states,joint_requests)
    tree_scope:=host.profile_part(app,"physics static tree")
    if !sim.world_rebuild_static(w) {memory_problem(problems,core.NONE,"the rebuild of the tree of the static shapes")}
    base.profile_end(tree_scope)
    if s.playing {
        for row in 0..<core.count(characters) {
            e:=core.entity_at(characters,row)
            l:=link_find(state,e)
            if l==nil || l.kind!=.Character {continue}
            move,has:=core.get(moves,e)
            if !has {move.value=sim.character_rest_move(w,l.character)}
            h:=held_of(state,e)
            ghosted:=.Ghosted in move.value.flags
            sim.character_set_held(w,l.character,h!=nil && h.by&HOLDS_STILL!={})
            if h!=nil && .Freeze in h.by {continue}
            if h!=nil && .Target in h.by {move.value={flags=move.value.flags&{.Ghosted}}}
            sim.character_set_move(w,l.character,move.value)
            if !ghosted {character_height_set(&s,l,e,core.at(characters,row),move.height)}
        }
    }

    events_forward(&s,events,&state.forwarded)
    if !s.playing {return}

    // A held body heads for its pose in every step; what nothing steers any more leaves the list.
    #reverse for h,at in state.held.values {
        l:=link_find(state,state.held.entities[at])
        if l==nil || h.by=={} && h.placed==0 {
            core.entity_map_remove_at(&state.held,at)
            continue
        }
        if (l.kind!=.Body && l.kind!=.Proxy) || !sim.body_valid(w,l.body) {continue}
        if h.by&HOLDS_STILL!={} {
            // A kinematic body still integrates the velocity it arrived with.
            sim.body_set_velocity(w,l.body,{},{})
        } else if .Target in h.by || .Mover in h.by || .Manipulation in h.by && h.follow {
            pose:=hold_pose(h)
            sim.body_set_kinematic_target(w,l.body,pose.p,pose.q,s.dt)
        }
    }
    parallel:=Parallel{&app.jobs}
    w.desc.parallel_user=&parallel
    if gravities!=nil {gravity_apply(state,gravities,{volumes,worlds,parents,sections,splines},problems)}
    solver:=host.profile_part(app,"physics solver")
    sim.world_step(w,time.dt)
    base.profile_end(solver)
    w.desc.parallel_user=nil
    if app!=nil && app.load_profile.control_pending && app.played_count==1 && !time.resimulating && synced && state.unmade=={} {
        body:=app.load_profile.driven
        if body!=core.NONE {
            at,active:=collision_position(state,body)
            if active && scene.ready_at(sections,worlds,at,allow_failed=false) {app.load_profile.colliding=body}
        }
    }
    strains_apply(w,asked)
    // Release only after the solver has driven the final pose through contacts.
    for &h,at in state.held.values {
        if .Mover in h.by && h.mover_release && .Freeze not_in h.by {
            e:=state.held.entities[at]
            if l:=link_find(state,e);l!=nil && l.kind==.Body {
                pose_write(&s,l,e,sim.body_transform(w,l.body))
                mover_release(state,&h,l,e,rigids)
            }
        }
        if !h.release || h.by!={.Manipulation} {continue}
        e:=state.held.entities[at]
        l:=link_find(state,e)
        if l==nil || !sim.body_valid(w,l.body) || pose_differs(sim.body_transform(w,l.body),h.pose[.Manipulation]) {continue}
        pose_write(&s,l,e,sim.body_transform(w,l.body))
        hold_end(state,&h,l,e,.Manipulation,rigids)
        link_touch(state,l)
    }

    // What another owner places has to reach what touches it: its groups are kept while some entity has a target.
    s.grouped=core.count(targets)>0
    if s.grouped {sim.bodies_group(w)}
    poses_write(&s)
    step_followed(&s)
    characters_write(&s)
    sleepers:=sim.world_events(w).sleep
    for event in sleepers {
        e:=core.Entity(event.user_data)
        l:=link_find(state,e)
        if l==nil || l.kind!=.Body || !sim.body_valid(w,l.body) {continue}
        pose_write(&s,l,e,sim.body_transform(w,l.body))
    }
    state.forwarded={}
    events_forward(&s,events,&state.forwarded)
    joints_events(&s,events,joint_states)
    if sync_check.ptr!=nil && sync_check.on {simulation_hash.value=sim.world_hash(w)}
}

// The solver has the current pose even on the tick a seat creates its body,
// before transforms_propagate gives it a World_Transform.
@(private)
collision_position :: proc(state:^Physics_State,body:core.Entity) -> (at:[3]f32,active:bool) {
    l:=link_find(state,body)
    if l==nil || !link_made(state,l) {return}
    if h:=held_of(state,body);h!=nil && held_kinematic(h^) {return}
    w:=&state.world
    filter:sim.Filter
    #partial switch l.kind {
    case .Character:
        if .Ghosted in sim.character_move(w,l.character).flags {return}
        at=sim.character_position(w,l.character)
        filter=sim.character_desc(w,l.character).filter
    case .Body:
        if sim.body_type(w,l.body)==.Static || !sim.shape_valid(w,l.shape) {return}
        at=sim.body_transform(w,l.body).p
        filter=sim.shape_filter(w,l.shape)
    case: return
    }
    return at,filter.layers!=0 && filter.block!=0
}

// The vertical of every character, for what reads it outside physics: the
// camera that follows it, the game.
@(step="fixed",loops="game",stage="simulate",after="physics_step")
physics_verticals :: proc(state:core.Ref(Physics_State),characters:^core.Table(Character,.Read),verticals:^core.Table(core.Vertical)) {
    if state.ptr==nil || !state.ready {return}
    for row in 0..<core.count(characters) {
        e:=core.entity_at(characters,row)
        l:=link_find(state.ptr,e)
        if l==nil || l.kind!=.Character || !sim.character_valid(&state.world,l.character) {continue}
        found:=sim.character_state(&state.world,l.character)
        next:=core.Vertical{found.up_frame,found.ground_turn}
        if at:=core.row_of(verticals,e);at<0 {
            core.add(verticals,e,next)
        } else {core.edit_at(verticals,at)^=next}
    }
    for row:=core.count(verticals)-1;row>=0;row-=1 {
        if e:=core.entity_at(verticals,row);!core.has(characters,e) {core.remove(verticals,e)}
    }
}

// The versions of the tables and assets the bodies are made from.
@(private)
sync_seen :: proc(s:^Sync,structure:u64) -> u64 {return structure+core.version(s.transforms)}

@(private)
collider_versions :: proc(s:^Sync) -> u64 {
    seen:=core.version(s.rigids)+core.layout(s.rigids)+core.version(s.colliders)+core.layout(s.colliders)+core.version(s.characters)+core.layout(s.characters)
    seen+=core.version(s.statics)+core.layout(s.statics)+core.version(s.parents)+core.layout(s.parents)
    if s.fields!=nil {seen+=core.version(s.fields)+core.layout(s.fields)}
    return seen
}

// Those versions but the values of Transform.
@(private)
sync_structure :: proc(s:^Sync) -> u64 {
    seen:=collider_versions(s)+core.layout(s.transforms)
    if s.volumes!=nil {seen+=core.version(s.volumes)+core.layout(s.volumes)}
    if s.splines!=nil {seen+=core.version(s.splines)+core.layout(s.splines)}
    if s.carried!=nil {seen+=core.layout(s.carried)}
    return seen+u64(s.state.epoch)+(s.app.assets!=nil?s.app.assets.structure:0)
}

// What a sync reads of every body besides the rows and the assets it finds
// the changes of: whether it steps, the rows it gives them and the bodies of
// the simulation.
@(private)
sealed_key :: proc(s:^Sync) -> u64 {
    key:=u64(s.state.epoch)
    for value in ([4]u64{u64(s.playing),core.layout(s.motions),core.layout(s.character_states),u64(s.state.world.body_count)}) {
        key=base.hash_mix(key,value)
    }
    return key
}

// The order of a link that goes, with where it is: after every body, the last link first as a whole sync.
@(private) SEALED_GONE :: u64(1)<<63

@(private)
require_full_sync :: proc(s:^Sync,reason:Full_Sync_Reason) -> bool {
    s.reason=reason
    s.state.full_syncs[reason]+=1
    return false
}

@(private)
full_body_scope :: proc "contextless" (app:^host.App,reason:Full_Sync_Reason) -> base.Profile_Scope {
    switch reason {
    case .Initial:       return host.profile_part(app,"physics bodies initial")
    case .Retry:         return host.profile_part(app,"physics bodies retry")
    case .Hierarchy:     return host.profile_part(app,"physics bodies hierarchy")
    case .Capacity:      return host.profile_part(app,"physics bodies capacity")
    case .Settings:      return host.profile_part(app,"physics bodies settings")
    case .Rows:          return host.profile_part(app,"physics bodies row history")
    case .Bindings:      return host.profile_part(app,"physics bodies bindings")
    case .Asset_History: return host.profile_part(app,"physics bodies asset history")
    case .Reload:        return host.profile_part(app,"physics bodies reload")
    case .Scratch:       return host.profile_part(app,"physics bodies scratch")
    }
    return {}
}

// Syncs only what the rows written since the last sync reach, in the order a
// whole sync reaches it, after letting go of what has no body any more: an
// entity whose Rigid_Body, Collider, Character, Volume, Spline or
// Mesh_Renderer changed; what hangs from one whose Transform, Parent, Carried
// or Rigid_Body did, as a collider is where those above it put it, on the
// body of the nearest; and what shows a mesh of a file that came or went. A
// generated mesh is another asset each time it is made: who shows it had its
// Mesh_Renderer written. A whole sync leaves every other body as it is, so
// both give the same simulation. False when the sync has to be whole: the
// hierarchy has a cycle, an unmade body may have room now (unmade_room), the
// last sync deferred a removal or edit, the settings or what sealed_key reads changed, the
// changes of a table or of the assets were not kept, or what it let go left
// room for a body a whole sync left unmade; a whole sync goes on from there.
@(private)
changed_sync :: proc(s:^Sync,asked:[]Body_Request) -> bool {
    state:=s.state
    h:=s.hierarchy
    if state.sealed_key==0 {return require_full_sync(s,state.pass==1?.Initial:.Retry)}
    if h.ptr==nil || len(h.cut)>0 {return require_full_sync(s,.Hierarchy)}
    if unmade_room(state) {return require_full_sync(s,.Capacity)}
    if s.collision_changed {return require_full_sync(s,.Settings)}
    if s.written.all {return require_full_sync(s,.Rows)}
    if sealed_key(s)!=state.sealed_key {return require_full_sync(s,.Bindings)}
    for c in s.changes {if c.all {return require_full_sync(s,.Rows)}}
    scope:=host.profile_part(s.app,"physics changed sync")
    defer base.profile_end(scope)
    // The host already bounds this batch. Sort its exact ids once for membership tests.
    files:[host.ASSETS_STRUCTURE_LOG]u128=---
    count:=0
    if assets:=s.app.assets;assets!=nil && state.assets_seen!={assets.structure,assets.revision} {
        // A file may have left the registry before its unload reached us.
        changes,complete:=host.assets_structure_changes(assets,state.assets_seen[0])
        if !complete {return require_full_sync(s,.Asset_History)}
        if len(changes)==0 {return require_full_sync(s,.Reload)}
        for change in changes {
            if change.id=={} {return require_full_sync(s,.Reload)}
            if change.draw_only {continue}
            if file,found:=asset.registry_find(&assets.registry,change.id);found {
                if file.kind!=asset.KIND_MESH {continue}
            } else if host.assets_mesh_generated(assets,change.id) {continue}
            files[count]=transmute(u128)change.id
            count+=1
        }
    }
    clear(&state.sealed)
    if state.pending_links {
        for &link,i in state.links.values {
            if link.pending {changed_add(s,state.links.entities[i],false) or_return}
        }
    }
    changed_rows(s,s.rigids,s.changes[0],true) or_return
    changed_rows(s,s.colliders,s.changes[1],false) or_return
    changed_rows(s,s.characters,s.changes[2],false) or_return
    if s.volumes!=nil {changed_rows(s,s.volumes,s.changes[3],false) or_return}
    if s.splines!=nil {changed_rows(s,s.splines,s.changes[4],false) or_return}
    changed_rows(s,s.statics,s.changes[5],false) or_return
    changed_rows(s,s.parents,s.changes[6],true) or_return
    if s.carried!=nil {changed_rows(s,s.carried,s.changes[7],true) or_return}
    if s.fields!=nil {changed_rows(s,s.fields,s.changes[8],false) or_return}
    written:=s.written
    for row in core.each_changed(s.transforms,&written) {
        root:=core.entity_at(s.transforms,row)
        if !sealed_above(s.transforms,h,root,s.written) {changed_add(s,root,true) or_return}
    }
    for e in s.written.gone {changed_add(s,e,true) or_return}
    if count>0 {
        slice.sort(files[:count])
        for row in 0..<core.count(s.colliders) {
            if !uses_mesh(core.at(s.colliders,row).kind) {continue}
            e:=core.entity_at(s.colliders,row)
            static,has:=collider_static(s,e)
            if !has || static.mesh=={} {continue}
            if _,found:=slice.binary_search(files[:count],transmute(u128)static.mesh);found {changed_add(s,e,false) or_return}
        }
    }
    release:=host.profile_part(s.app,"physics order and release")
    slice.sort_by(state.sealed[:],proc(a,b:Sealed_Body) -> bool {return a.order<b.order})
    most,bodies:=0,0
    #reverse for body in state.sealed {
        e:=body.entity
        if body.order<SEALED_GONE {
            most=max(most,core.entity_index(e))
            bodies+=1
            continue
        }
        l:=link_find(state,e)
        if l==nil {continue}
        if l.kind!=.None {
            if s.budget==0 {
                s.waiting,s.retry_all=true,true
                continue
            }
            s.budget-=1
        }
        if link_moves(s,l) && !body_off(s,e) {motion_stop(s,e)}
        link_release(s,l)
        links_remove_at(state,link_index(state,l))
    }
    base.profile_end(release)
    // What went left room for what a whole sync left unmade: it is made in this tick.
    if unmade_room(state) {return require_full_sync(s,.Capacity)}
    applying:=host.profile_part(s.app,"physics changed bodies")
    defer base.profile_end(applying)
    // A link for each, and for the body one hangs from: no pointer to one is lost while they sync.
    if !links_room(state,len(state.links.values)+2*bodies,most+1) || resize(&state.visited,cap(state.links.values))!=nil {
        memory_problem(s.problems,core.NONE,"the links from entities to the simulation, so no body changes in this tick")
        s.waiting,s.retry_all=true,true
        return true
    }
    requested_bodies_sync(s,asked)
    for body in state.sealed {
        if body.order<SEALED_GONE {entity_sync(s,body.entity)}
    }
    if unmade_room(state) {return require_full_sync(s,.Capacity)}
    w:=&state.world
    if s.unmade {state.unmade={w.body_count,w.character_count,w.shape_count}}
    return true
}

// The entities of the rows of a table among its changes, and of those that left it. under: with what hangs
// from each. False without room for them.
@(private)
changed_rows :: proc(s:^Sync,t:^core.Table($T,.Read),c:core.Changes,under:bool) -> bool {
    c:=c
    for row in core.each_changed(t,&c) {changed_add(s,core.entity_at(t,row),under) or_return}
    for e in c.gone {changed_add(s,e,under) or_return}
    return true
}

// Has changed_sync go through root, and with under through what hangs from it: where a whole sync reaches
// each that has a body, and before any, each whose link a whole sync lets go. False without room.
@(private)
changed_add :: proc(s:^Sync,root:core.Entity,under:bool) -> bool {
    state:=s.state
    for at:=root;at!=core.NONE;at=under?core.subtree_next(s.hierarchy,root,at):core.NONE {
        order,body:=sync_order(s,at)
        if l:=link_find(state,at);l!=nil && l.kind!=.Proxy && (!body || core.carried_under(s.carried,s.parents,at)) {
            if len(state.sealed)==cap(state.sealed) {return require_full_sync(s,.Scratch)}
            append(&state.sealed,Sealed_Body{SEALED_GONE|u64(link_index(state,l)),at})
        }
        if !body {continue}
        if len(state.sealed)==cap(state.sealed) {return require_full_sync(s,.Scratch)}
        append(&state.sealed,Sealed_Body{order,at})
    }
    return true
}

// Whether a body, a character or a shape was let go since a whole sync left one unmade: the next sync is
// whole and tries it again. Until then a sync goes only through what changed.
@(private)
unmade_room :: proc "contextless" (state:^Physics_State) -> bool {
    w:=&state.world
    return w.body_count<state.unmade[0] || w.character_count<state.unmade[1] || w.shape_count<state.unmade[2]
}

// Whether something e hangs from has its Transform sealed since: its walk takes e.
@(private)
sealed_above :: proc(locals:^core.Table(core.Transform,$A),h:core.Ref(core.Hierarchy),e:core.Entity,c:core.Changes) -> bool {
    for at:=core.parent_of(h,e);at!=core.NONE;at=core.parent_of(h,at) {
        if row:=core.row_of(locals,at);row>=0 && core.changed(locals,c,row) {return true}
    }
    return false
}

// Where the loops of a whole sync reach an entity first; false for one without a body.
@(private)
sync_order :: proc(s:^Sync,e:core.Entity) -> (order:u64,body:bool) {
    rigid,collider,character:=core.row_of(s.rigids,e),core.row_of(s.colliders,e),core.row_of(s.characters,e)
    switch {
    case collider>=0 && rigid<0 && character<0:             return u64(collider),true
    case rigid>=0 && core.at(s.rigids,rigid).type==.Static: return 1<<32|u64(rigid),true
    case rigid>=0:                                          return 3<<32|u64(rigid),true
    case collider>=0:                                       return 4<<32|u64(collider),true
    case character>=0:                                      return 5<<32|u64(character),true
    case zone_collider(s,e).kind!=.External:                return 2<<32|u64(core.row_of(s.volumes,e)),true
    }
    return
}

// The sensor the Volume of an entity without a Collider, Rigid_Body or Character makes: its round shape, a box or
// the convex pieces of an outline or a cone (zone_pieces) that block nothing and report the bodies that go in and out
// of it (Physics_Events.overlap_begin and overlap_end), by the overlaps of the solver as every other shape.
// External without one: a plane or the whole world has no end the simulation can hold.
@(private)
zone_collider :: proc(s:^Sync,e:core.Entity) -> (collider:Collider) {
    collider.kind=.External
    if s.volumes==nil || core.has(s.colliders,e) || core.has(s.rigids,e) || core.has(s.characters,e) {return}
    v,found:=core.get(s.volumes,e)
    if !found || !volume.valid(v,mm.TRANSFORM_IDENTITY,volume.spline_outline(s.splines,e)) {return}
    #partial switch v.shape {
    case .Box:     collider=collider_box(v.extents)
    case .Sphere:  collider=collider_sphere(v.extents.x)
    case .Outline,.Cone: collider=collider_box(v.extents);collider.kind=.Hull
    case .Capsule: collider=v.extents.y>0?collider_capsule(v.extents.x,v.extents.y):collider_sphere(v.extents.x)
    case .Cylinder: collider=collider_cylinder(v.extents.x,v.extents.y)
    case:          return
    }
    collider.preset,collider.density=PRESET_TRIGGER,0
    return
}

@(private)
link_find :: proc(state:^Physics_State,e:core.Entity) -> ^Link {
    return state==nil?nil:core.entity_map_get(&state.links,e)
}

// Has the next step bring back the rows of a link the sync, a request or a pose target addressed: its body
// may have changed without a step moving it, as one left at rest. poses_write looks only at these and at the
// bodies the step moved; without room, at every link.
@(private)
link_touch :: proc(state:^Physics_State,l:^Link) {
    if state.touched_all {return}
    if len(state.touched)==cap(state.touched) {
        state.touched_all=true
        return
    }
    append(&state.touched,u32(link_index(state,l)))
}

@(private)
link_index :: proc "contextless" (state:^Physics_State,l:^Link) -> int {return int(mem.ptr_sub(l,&state.links.values[0]))}

// The link of an entity; the one of another generation of its index is
// released first. nil without memory.
@(private)
link_at :: proc(s:^Sync,e:core.Entity) -> ^Link {
    links:=&s.state.links
    if l:=core.entity_map_get(links,e);l!=nil {return l}
    if held:=core.entity_map_held(links,e);held!=core.NONE {link_release(s,core.entity_map_get(links,held))}
    return links_put(s.state,e,Link{})
}

// Gives an entity a link, or replaces the one of its index, stamping what it writes. nil without memory.
@(private)
links_put :: proc(state:^Physics_State,e:core.Entity,link:Link) -> ^Link {
    if !links_room(state,len(state.links.values)+1,core.entity_index(e)+1) {return nil}
    l,ok:=core.entity_map_put(&state.links,e,link)
    if !ok {return nil}
    slot_stamp(state,state.link_stamps[:],link_index(state,l))
    return l
}

// Takes out the link at an index of the values: the last one takes its place. Stamps what it moves.
@(private)
links_remove_at :: proc(state:^Physics_State,at:int) {
    slot_stamp(state,state.link_stamps[:],at)
    slot_stamp(state,state.link_stamps[:],len(state.links.values)-1)
    core.entity_map_remove_at(&state.links,at)
}

// Room for count links and for the entities of index below indices, with a stamp for each chunk of them.
@(private)
links_room :: proc(state:^Physics_State,count,indices:int) -> bool {
    return core.entity_map_reserve(&state.links,count,indices) && resize(&state.link_stamps,max(len(state.link_stamps),base.chunks_of(cap(state.links.values))))==nil
}

// Room for a link for every row the tick can reach, so that no pointer to one
// is lost while it runs. False without memory.
@(private)
links_reserve :: proc(s:^Sync) -> bool {
    most:=0
    for row in 0..<core.count(s.rigids) {most=max(most,core.entity_index(core.entity_at(s.rigids,row)))}
    for row in 0..<core.count(s.colliders) {most=max(most,core.entity_index(core.entity_at(s.colliders,row)))}
    for row in 0..<core.count(s.characters) {most=max(most,core.entity_index(core.entity_at(s.characters,row)))}
    rows:=core.count(s.rigids)+core.count(s.colliders)+core.count(s.characters)
    state:=s.state
    return links_room(state,len(state.links.values)+rows,most+1) && resize(&state.visited,cap(state.links.values))==nil
}

// Whether the row of e in a table is among the changes.
@(private)
row_changed :: proc "contextless" (r:^core.Table($T,$A),c:core.Changes,e:core.Entity) -> bool {
    row:=core.row_of(r,e)
    return row>=0 && core.changed(r,c,row)
}

@(private)
world_pose :: proc(s:^Sync,e:core.Entity) -> mm.Transform {
    world,_:=core.world_of(s.transforms,s.parents,e)
    return world
}

// The Transform values that put an entity at a world pose under its parent: what a library that moves an entity writes.
local_of :: proc(locals:^core.Table(core.Transform,$A),parents:^core.Table(core.Parent,$B),e:core.Entity,pose:sim.Transform) -> (position:[3]f32,rotation:mm.Quat,ok:bool) {
    parent,_:=core.get(parents,e)
    local:=core.local_under(locals,parents,parent.entity,{pose.p,pose.q,{1,1,1}}) or_return
    return local.position,local.rotation,true
}

@(private)
pose_differs :: proc "contextless" (current:sim.Transform,target:sim.Transform) -> bool {
    offset:=current.p-target.p
    a,b:=current.q,target.q
    alignment:=abs(a.w*b.w+a.x*b.x+a.y*b.y+a.z*b.z)
    return linalg.dot(offset,offset)>POSE_EPSILON*POSE_EPSILON || alignment<1-POSE_EPSILON
}

// Writes a world pose into the Transform of the entity.
@(private)
pose_write :: proc(s:^Sync,l:^Link,e:core.Entity,body:sim.Transform) {
    row:=core.row_of(s.transforms,e)
    if row<0 {return}
    pose:=link_entity_pose(l,body)
    position,rotation,ok:=local_of(s.transforms,s.parents,e,pose)
    if !ok {return}
    local:=s.transforms.values[row]
    if local.position==position && local.rotation==rotation {return}
    written:=core.edit_at(s.transforms,row)
    written.position,written.rotation=position,rotation
}

// Whether another function moved e by its Transform since the last tick: it holds other than what the
// simulation, at pose, writes. A write that leaves it where the simulation has it (moved: false) is no
// teleport: it hangs from another parent, as a section that something left gives it to the next. Neither is
// one that is placed in this tick: who hangs it from another parent asks for its place and leaves its
// Transform, which after a rollback reads as written.
@(private)
foreign_write :: proc(s:^Sync,e:core.Entity,component:string,pose:sim.Transform,moved:bool) -> bool {
    if !moved || !row_changed(s.transforms,s.written,e) {return false}
    for request in s.places {if request.entity==e {return false}}
    if local,has:=core.get(s.transforms,e);has {
        if position,rotation,ok:=local_of(s.transforms,s.parents,e,pose);ok && local.position==position && local.rotation==rotation {return false}
    }
    core.fail(
        "Entity %q has a %s, which owns its Transform, but another function wrote its position or rotation: use core.place(placer,entity,position,rotation) (physics.move_kinematic for a kinematic body)",
        core.name_get(s.names,e),component,
    )
    return true
}

// A platform needs its first target this tick. Falling bodies wait for the static geometry.
@(private)
requested_bodies_sync :: proc(s:^Sync,asked:[]Body_Request) {
    platform :: proc(s:^Sync,e:core.Entity) {
        if l:=link_find(s.state,e);l!=nil && l.kind!=.None {return}
        if rigid,ok:=core.get(s.rigids,e);ok && rigid.type==.Kinematic && !core.has(s.characters,e) {
            entity_sync(s,e)
        }
    }
    for pending in s.state.deferred {
        if s.budget==0 {return}
        platform(s,pending.request.entity)
    }
    for request in asked {
        if s.budget==0 {break}
        #partial switch request.kind {
        case .Area_Force,.Area_Impulse,.Area_Strain,.Ripple: continue
        }
        platform(s,request.entity)
    }
}

// A new link can retry on its own. An edit needs the original row stamps on retry.
@(private)
link_wait :: proc(s:^Sync,l:^Link) {
    l.pending=l.kind==.None
    s.retry_all||=!l.pending
    s.waiting=true
}

@(private)
entity_sync :: proc(s:^Sync,e:core.Entity) {
    state:=s.state
    l:=link_at(s,e)
    // A proxy's body is another library's: a breakable replaces the Collider and Rigid_Body of its entity.
    if l==nil || l.kind==.Proxy {return}
    at:=link_index(state,l)
    if at>=len(state.visited) && resize(&state.visited,len(state.links.values))!=nil || state.visited[at]==state.pass {return}
    was:=l^
    defer if l^!=was {slot_stamp(state,state.link_stamps[:],at)}
    l.pending=false
    charged:=l.kind==.None
    if charged {
        if s.budget==0 {
            link_wait(s,l)
            return
        }
        s.budget-=1
    }
    // What it did not make, as a body that waits for its geometry, takes nothing of the budget.
    defer if charged && l.kind==.None {s.budget+=1}
    state.visited[at]=state.pass
    link_touch(state,l)
    if world:=world_pose(s,e);!sim.finite(world.position,world.scale) || !sim.finite(world.rotation) {
        core.report(s.problems,e,"physics.transform","its world Transform is not finite (position %v, rotation %v, scale %v), so the simulation keeps its body as it was: write finite values to its Transform and to those of its parents",world.position,world.rotation,world.scale)
        return
    }
    // A rider of a mount, and what hangs from it, rides with it: it has no body until it gets off.
    if core.carried_under(s.carried,s.parents,e) {
        if l.kind!=.None {link_release(s,l)}
        return
    }
    rigid,has_rigid:=core.get(s.rigids,e)
    collider,has_collider:=core.get(s.colliders,e)
    config,has_character:=core.get(s.characters,e)
    collider_changed:=row_changed(s.colliders,s.changes[1],e)
    if zone:=zone_collider(s,e);zone.kind!=.External {collider,has_collider,collider_changed=zone,true,row_changed(s.volumes,s.changes[3],e) || s.splines!=nil && row_changed(s.splines,s.changes[4],e)}
    if has_collider && collider.kind==.External {has_collider=false}
    owner:=core.NONE
    if !has_rigid && !has_character && has_collider {owner=compound_owner(s,e)}
    if has_collider && !has_character && collider.kind==.Auto {
        moving:=has_rigid && rigid.type!=.Static
        if held,on:=core.get(s.rigids,owner);owner!=core.NONE && on {moving=held.type!=.Static}
        kind,waiting:=auto_kind(s,e,moving)
        if waiting {
            link_wait(s,l)
            return
        }
        collider.kind=kind
    }
    moved:=link_moves(s,l)
    // A body that stops moving leaves no velocity in its Motion; the row stays, as navigation moves an
    // entity without a body by it.
    defer if moved && !link_moves(s,link_find(state,e)) && !has_character && !body_off(s,e) {motion_stop(s,e)}
    switch {
    case has_character:
        if l.kind!=.Character && l.kind!=.None {link_release(s,l)}
        character_sync(s,e,l,config,collider,has_collider,collider_changed || row_changed(s.characters,s.changes[2],e))
    case owner!=core.NONE || has_collider && !has_rigid && !l.own:
        compound_sync(s,e,l,collider,owner,collider_changed)
    case has_rigid || has_collider:
        if l.kind==.Compound || l.kind==.Character {link_release(s,l)}
        body_sync(s,e,l,rigid,has_rigid,row_changed(s.rigids,s.changes[0],e),collider,has_collider,collider_changed)
    case:
        // Only an External Collider left: its shapes are another entity's, and so is its body.
        if l.kind!=.None {link_release(s,l)}
    }
}

// Whether a link is a body of the entity's own that the simulation moves, so its Motion follows it.
@(private)
link_moves :: proc(s:^Sync,l:^Link) -> bool {
    w:=&s.state.world
    return l!=nil && l.kind==.Body && sim.body_valid(w,l.body) && sim.body_type(w,l.body)!=.Static
}

// Whether the Rigid_Body or the Collider of an entity is only off: on again, its body comes back with the
// velocity its Motion kept.
@(private)
body_off :: proc(s:^Sync,e:core.Entity) -> bool {
    for t in ([2]^core.Raw_Table{core.raw(s.rigids),core.raw(s.colliders)}) {
        if on,_,found:=core.raw_state(t,e);found && !on {return true}
    }
    return false
}

// The Motion of an entity whose body stopped moving: at rest, its row kept.
@(private)
motion_stop :: proc(s:^Sync,e:core.Entity) {
    if row:=core.row_of(s.motions,e);row>=0 {
        held:=core.edit_at(s.motions,row)
        held.linear,held.angular,held.island,held.awake={},{},0,false
    }
}

// Taking a row again, as after a rollback that brings it back, leaves the simulation as it is: each setter acts
// only where the simulation differs.
@(private)
body_sync :: proc(s:^Sync,e:core.Entity,l:^Link,rigid:Rigid_Body,has_rigid,rigid_changed:bool,collider:Collider,has_collider,collider_changed:bool) {
    state:=s.state
    w:=&state.world
    world:=world_pose(s,e)
    pose:=sim.Transform{world.position,world.rotation}
    scale:=world.scale
    // Its shape waits for its geometry: the body stays as it is until then.
    if has_collider && collider_geometry_waits(s,e,collider,scale) {
        link_wait(s,l)
        return
    }
    type:=has_rigid?rigid.type:Body_Type.Static
    created,mass_changed:=false,false
    if l.kind!=.Body || !sim.body_valid(w,l.body) {
        link_release(s,l)
        desc:=sim.BODY_DESC_DEFAULT
        desc.type,desc.position,desc.rotation,desc.user_data=type,pose.p,pose.q,u64(e)
        if has_rigid {
            desc.linear_damping,desc.angular_damping=rigid.linear_damping,rigid.angular_damping
            desc.gravity_scale,desc.locks,desc.bullet=rigid.gravity_scale,body_locks(rigid.locks),rigid.bullet
        }
        l.body=sim.body_create(w,desc)
        if l.body=={} {
            s.unmade=true
            core.report(s.problems,e,"physics.bodies","this entity has no body in the simulation: the %d bodies of Physics_Settings.bodies are in use; raise bodies, or remove bodies",w.desc.body_capacity)
            return
        }
        l.kind=.Body
        state.stats.bodies_created+=1
        created,mass_changed=true,true
        if linear,angular:=made_velocity(s,e);type!=.Static && (linear!={} || angular!={}) {
            sim.body_set_velocity(w,l.body,linear,angular)
        }
        target_made(s,l,e)
    } else {
        // A body held as kinematic takes the type when the last one that holds it lets go.
        if sim.body_own_type(w,l.body)!=type {
            sim.body_set_type(w,l.body,type)
            mass_changed=true
        }
        if has_rigid && rigid_changed {
            sim.body_set_damping(w,l.body,rigid.linear_damping,rigid.angular_damping)
            sim.body_set_bullet(w,l.body,rigid.bullet)
            if sim.body_gravity_scale(w,l.body)!=rigid.gravity_scale {sim.body_set_gravity_scale(w,l.body,rigid.gravity_scale)}
            if locks:=body_locks(rigid.locks);sim.body_locks(w,l.body)!=locks {sim.body_set_locks(w,l.body,locks)}
            mass_changed=true
        }
    }

    if !has_collider {
        if l.shape!={} {
            sim.shape_destroy(w,l.shape)
            l.shape={}
            state.stats.shapes_destroyed+=1+pieces_shapes_destroy(s,l)
            mass_changed=true
        }
        geometry_release(s,l)
        l.made=0
    } else {
        shown:=shown_of(s,e,collider)
        filter:=collision_of(s,e,collider,collider_changed)
        key:=shape_key(collider,scale,mm.TRANSFORM_IDENTITY,shown)
        changed:=created || l.made!=key
        if changed && !created && shown.generated && sim.shape_valid(w,l.shape) && (!collider_changed || shape_material_same(w,l.shape,collider)) && collider_geometry_unchanged(s,l,e,collider,scale) {
            l.made=key
            changed=false
        }
        if changed || link_shapes_lost(s,l) {
            if l.shape!={} {
                sim.shape_destroy(w,l.shape)
                state.stats.shapes_destroyed+=1+pieces_shapes_destroy(s,l)
            }
            geometry_release(s,l)
            if _,sheared:=compound_relative(s,e,core.NONE);sheared {shape_problem(s,e,collider,.Sheared)}
            failure:=collider_shapes_make(s,l,e,l.body,collider,scale,filter)
            if failure!=.None {shape_problem(s,e,collider,failure)}
            // Refused for room, it stays unmade: the sync after a shape is let go makes it (unmade_room).
            l.made=failure==.Shapes_Full?0:key
            mass_changed=true
        } else {shapes_restyle(s,l,collider,filter,collider_changed)}
    }
    if mass_changed {body_mass_update(w,l.body,rigid,has_rigid)}

    switch {
    case created:
    case s.playing && (has_rigid || sim.body_type(w,l.body)!=.Static):
        if at:=sim.body_transform(w,l.body);foreign_write(s,e,has_rigid?"Rigid_Body":"physics manipulation",at,pose_differs(at,pose)) {
            sim.body_set_transform(w,l.body,pose.p,pose.q)
            state.stats.teleports+=1
        }
    case pose_differs(sim.body_transform(w,l.body),pose):
        sim.body_set_transform(w,l.body,pose.p,pose.q)
        state.stats.teleports+=1
    }
}

// Whether a shape keeps the friction, restitution and density of a collider, as the simulation clamps them:
// with the same geometry where the collider puts it, a Collider taken again (a copy, a rollback) is the shape it has.
@(private)
shape_material_same :: proc(w:^sim.World,shape:sim.Shape_Handle,collider:Collider) -> bool {
    friction,restitution:=sim.shape_material(w,shape)
    return friction==max(collider.friction,0) && restitution==clamp(collider.restitution,0,1) && sim.shape_density(w,shape)==max(collider.density,0)
}

// What the shapes of a collider are made from, all but their filter and surface: where the entity is in the
// frame of its body, its scale and what it shows.
@(private)
shape_key :: proc(collider:Collider,scale:[3]f32,relative:mm.Transform,shown:Shown) -> u64 {
    Key :: struct {kind:Collider_Kind,size:[3]f32,convex_radius:f32,center:[3]f32,friction,restitution,density:f32,scale:[3]f32,relative:mm.Transform,shown:Shown}
    key:Key
    key.kind,key.size,key.convex_radius,key.center=collider.kind,collider.size,collider.convex_radius,collider.center
    key.friction,key.restitution,key.density,key.scale,key.relative,key.shown=collider.friction,collider.restitution,collider.density,scale,relative,shown
    return xxhash.XXH3_64_with_seed(mem.ptr_to_bytes(&key),0)
}

@(private)
compound_owner :: proc(s:^Sync,e:core.Entity) -> core.Entity {
    parent,_:=core.get(s.parents,e)
    return core.ancestor_with(s.parents,s.rigids,parent.entity)
}

// Where e is in the frame of the body of owner, which has no scale: its
// Transform and those between the two, under the world scale of owner. It
// does not depend on where the body is, so it only changes with them. With
// owner NONE, where e is in the world. sheared: a Transform of the chain turns
// under a scale that is not the same along the turned axes, a shear that a
// shape cannot take.
@(private)
compound_relative :: proc(s:^Sync,e,owner:core.Entity) -> (relative:mm.Transform,sheared:bool) {
    chain:[64]core.Entity
    depth:=0
    for at:=e;at!=owner && at!=core.NONE && depth<len(chain); {
        chain[depth]=at
        depth+=1
        parent,ok:=core.get(s.parents,at)
        at=ok?parent.entity:core.NONE
    }
    relative=mm.TRANSFORM_IDENTITY
    if above,ok:=core.world_of(s.transforms,s.parents,owner);ok {relative.scale=above.scale}
    #reverse for at in chain[:depth] {
        local,ok:=core.get(s.transforms,at)
        if !ok {continue}
        sheared||=!scale_turns(local.rotation,relative.scale)
        relative=mm.transform_compose(relative,core.to_math(local))
    }
    return
}

// Whether a scale under a rotation is still a scale along the turned axes: R^T S R is diagonal (Jolt's
// ScaleHelpers::CanScaleBeRotated), up to SHEAR_TOLERANCE of the largest scale, so that the noise of a
// rotation the simulation wrote is no shear.
@(private) SHEAR_TOLERANCE :: 1e-4 // of the size: a shear below it moves no point of a shape 0.1 mm per meter
@(private)
scale_turns :: proc "contextless" (rotation:mm.Quat,scale:[3]f32) -> bool {
    r:=linalg.matrix3_from_quaternion(rotation)
    tolerance:=SHEAR_TOLERANCE*max(abs(scale.x),abs(scale.y),abs(scale.z))
    for i in 0..<3 {
        for j in i+1..<3 {
            if !(abs(r[0,i]*scale.x*r[0,j]+r[1,i]*scale.y*r[1,j]+r[2,i]*scale.z*r[2,j])<=tolerance) {return false}
        }
    }
    return true
}

// The shapes of a collider on the body of owner, or with owner NONE, those of a Collider without a body of
// its own on the static body of the world, where the entity is in the world: a level of static colliders
// takes shapes, not bodies.
@(private)
compound_sync :: proc(s:^Sync,e:core.Entity,l:^Link,collider:Collider,owner:core.Entity,collider_changed:bool) {
    state:=s.state
    w:=&state.world
    if l.kind==.Body || l.kind==.Character || l.kind==.Compound && l.owner!=owner {link_release(s,l)}
    holder:=sim.Body_Handle{}
    if owner==core.NONE {
        holder=world_body(state)
    } else if link:=link_at(s,owner);link!=nil {
        entity_sync(s,owner)
        if link.kind==.Body && sim.body_valid(w,link.body) {holder=link.body}
    }
    if holder=={} {
        link_release(s,l)
        s.unmade=true
        return
    }
    relative,sheared:=compound_relative(s,e,owner)
    scale:=relative.scale
    if collider_geometry_waits(s,e,collider,scale) {
        link_wait(s,l)
        return
    }
    shown:=shown_of(s,e,collider)
    filter:=collision_of(s,e,collider,collider_changed)
    // Where the shapes go is not what they are: on a static body they move where they are (shapes_place).
    pose:=sim.Transform{relative.position,relative.rotation}
    key:=shape_key(collider,scale,{rotation=1,scale=scale},shown)
    changed:=l.kind!=.Compound || l.made!=key || l.body!=holder
    if changed && l.kind==.Compound && l.body==holder && shown.generated && sim.shape_valid(w,l.shape) && (!collider_changed || shape_material_same(w,l.shape,collider)) && collider_geometry_unchanged(s,l,e,collider,scale,relative) {
        l.made=key
        changed=false
    }
    if !changed && !link_shapes_lost(s,l) && (l.pose==pose || shapes_place(s,l,pose)) {
        l.pose=pose
        shapes_restyle(s,l,collider,filter,collider_changed)
        return
    }
    if sim.shape_valid(w,l.shape) {
        sim.shape_destroy(w,l.shape)
        state.stats.shapes_destroyed+=1
    }
    state.stats.shapes_destroyed+=pieces_shapes_destroy(s,l)
    geometry_release(s,l)
    if sheared {shape_problem(s,e,collider,.Sheared)}
    failure:=collider_shapes_make(s,l,e,holder,collider,scale,filter,&relative)
    if failure!=.None {shape_problem(s,e,collider,failure)}
    l.kind,l.owner,l.body,l.made,l.pose=.Compound,owner,holder,failure==.Shapes_Full?0:key,pose
}

// Moves the shapes of a compound on a static body from where they are to pose, each keeping its offset. False
// on a body that moves, whose shapes are made again.
@(private)
shapes_place :: proc(s:^Sync,l:^Link,pose:sim.Transform) -> bool {
    w:=&s.state.world
    if sim.body_type(w,l.body)!=.Static {return false}
    place :: proc(w:^sim.World,shape:sim.Shape_Handle,from,to:sim.Transform) -> bool {
        local:=sim.shape_local_transform(w,shape)
        back:=mm.quat_inverse(from.q)
        offset:=sim.Transform{mm.quat_rotate(back,local.p-from.p),back*local.q}
        return sim.shape_set_local(w,shape,{to.p+mm.quat_rotate(to.q,offset.p),linalg.normalize(to.q*offset.q)})
    }
    placed:=place(w,l.shape,l.pose,pose)
    for piece in pieces_of(s.state,l) {placed&&=place(w,piece.shape,l.pose,pose)}
    return placed
}

// The mesh the collider of an entity takes its shape from: that of its
// Mesh_Renderer, or the heights its Collider_Field names.
@(private)
collider_static :: proc(s:^Sync,e:core.Entity) -> (static:render.Mesh_Renderer,has:bool) {
    if static,has=core.get(s.statics,e);has || s.fields==nil {return}
    field:Collider_Field
    if field,has=core.get(s.fields,e);has {static.mesh=field.mesh}
    return
}

@(private)
uses_mesh :: proc "contextless" (kind:Collider_Kind) -> bool {
    return kind==.Hull || kind==.Mesh || kind==.Heightfield || kind==.Auto || kind==.Volume
}

// What a Hull, Mesh or Heightfield collider shows. A mesh without a file is an immutable generated id, also
// once its asset is freed: other asset changes do not make its shapes again.
@(private)
shown_of :: proc(s:^Sync,e:core.Entity,collider:Collider) -> (shown:Shown) {
    if !uses_mesh(collider.kind) {return}
    if s.volumes!=nil && !core.has(s.colliders,e) {
        zone,_:=core.get(s.volumes,e)
        shown.zone=base.hash64(slice.to_bytes(volume.spline_outline(s.splines,e)),u64(zone.shape))
    }
    if static,has:=collider_static(s,e);has {shown.mesh,shown.shape=static.mesh,static.shape}
    if s.app.assets==nil {return}
    record,file:=asset.registry_find(&s.app.assets.registry,shown.mesh)
    shown.generated=host.assets_mesh_generated(s.app.assets,shown.mesh) || shown.mesh!={} && !file
    if file && !shown.generated {shown.size,shown.time=record.size,record.time}
    return
}

// A dynamic body weighs what its Rigid_Body says, or what its shapes do; they place its center and inertia,
// and the simulation keeps both as they change.
@(private)
body_mass_update :: proc(w:^sim.World,body:sim.Body_Handle,rigid:Rigid_Body,has_rigid:bool) {
    if !has_rigid || rigid.type!=.Dynamic {return}
    sim.body_set_mass(w,body,rigid.mass)
    if rigid.inertia.x>0 && rigid.inertia.y>0 && rigid.inertia.z>0 {
        mass,center,_:=sim.body_mass_properties(w,body)
        m:=rigid.mass>0?rigid.mass:mass
        inertia:=sim.Mat3{rigid.inertia.x,0,0, 0,rigid.inertia.y,0, 0,0,rigid.inertia.z}
        sim.body_set_mass_properties(w,body,m,center,inertia)
    }
}

// Ends what the link holds: the body, or the shape of a compound, and the geometry made for it. Whether the
// entity has a body of its own stays.
@(private)
link_release :: proc(s:^Sync,l:^Link) {
    state:=s.state
    w:=&state.world
    switch l.kind {
    case .None,.Proxy:
    case .Compound:
        destroyed:=pieces_shapes_destroy(s,l)
        if sim.shape_valid(w,l.shape) {
            sim.shape_destroy(w,l.shape)
            destroyed+=1
        }
        state.stats.shapes_destroyed+=destroyed
        geometry_release(s,l)
    case .Body:
        // A body the simulation ended by itself (debris, the bodies of a destructible) took its shapes with it, not their geometry.
        if sim.body_valid(w,l.body) {
            sim.body_destroy(w,l.body)
            state.stats.bodies_destroyed+=1
            if l.shape!={} {state.stats.shapes_destroyed+=1+u64(l.pieces.count)}
        }
        geometry_release(s,l)
    case .Character:
        if sim.character_valid(w,l.character) {
            sim.character_destroy(w,l.character)
            state.stats.characters_destroyed+=1
        }
    }
    l^={own=l.own}
}

HEIGHT_EPSILON :: f32(1e-4) // m of capsule height that are no change

// Makes the capsule of a character as tall as its move asks (0: that of its Collider, which it is
// never taller than) before it steps: shorter at once, taller when nothing over it is in the way.
// Kept shorter than asked by what is over it, it is cramped.
@(private)
character_height_set :: proc(s:^Sync,l:^Link,e:core.Entity,config:Character,asked:f32) {
    w:=&s.state.world
    capsule,_:=core.get(s.colliders,e)
    world,_:=core.world_of(s.transforms,s.parents,e)
    full:=character_desc(config,capsule,linalg.abs(world.scale),{},e).height
    want:=asked
    if !(want>0) || want>full {want=full}
    if abs(sim.character_desc(w,l.character).height-want)>HEIGHT_EPSILON {_=sim.character_set_height(w,l.character,want)}
    cramped:=sim.character_desc(w,l.character).height<want-HEIGHT_EPSILON
    if state:=core.edit(s.character_states,e);state!=nil {state.cramped=cramped}
}

// The capsule stands on the feet: its center and surface are those of the controller.
@(private)
character_desc :: proc "contextless" (c:Character,capsule:Collider,scale:[3]f32,filter:sim.Filter,e:core.Entity) -> sim.Character_Desc {
    desc:=sim.CHARACTER_DESC_DEFAULT
    radius:=capsule.size.x*max(scale.x,scale.z)
    half:=capsule.size.y*scale.y
    desc.radius,desc.height,desc.mass=radius,2*(radius+half),c.mass
    if desc.mass<=0 {desc.mass=capsule.density*(2*linalg.PI*radius*radius*half+4.0/3*linalg.PI*radius*radius*radius)}
    desc.max_slope,desc.step_height=c.max_slope,c.step_height
    desc.traction_force,desc.adhesion_force,desc.gravity_scale=c.traction_force,c.adhesion_force,c.gravity_scale
    desc.push_force,desc.density,desc.drag,desc.up_speed=c.push_force,c.density,capsule.drag,c.up_speed
    desc.filter=filter
    desc.user_data=u64(e)
    return desc
}

// What a character is made from; the rest of its Character and its Collider changes it as it is.
@(private)
character_key :: proc(c:Character,capsule:Collider,scale:[3]f32) -> u64 {
    return base.hash_mix(shape_key(capsule,scale,mm.TRANSFORM_IDENTITY,{}),u64(transmute(u32)c.mass)|u64(transmute(u32)c.step_height)<<32)
}

@(private)
yaw_of :: proc "contextless" (rotation:mm.Quat) -> f32 {
    forward:=mm.quat_forward(rotation)
    return mm.yaw_of_direction(forward)
}

// The look yaw of a character's body rotation (its -Z faces the look) in the frame of the vertical it has, or
// in the one it takes from its rotation when it is made from the identity.
look_yaw_of :: proc "contextless" (frame,rotation:mm.Quat) -> f32 {
    return sim.up_frame_yaw(sim.up_frame_turn(frame,mm.quat_rotate(rotation,{0,1,0})),rotation)
}

@(private)
character_sync :: proc(s:^Sync,e:core.Entity,l:^Link,config:Character,capsule:Collider,has_capsule,changed:bool) {
    state:=s.state
    w:=&state.world
    if !has_capsule || capsule.kind!=.Capsule {
        link_release(s,l)
        if changed {
            core.report(s.problems,e,"physics.character_capsule","its Character is not made: it moves as the Collider of kind Capsule of the entity, and it has %s; give it physics.collider_character() or a capsule of its own",has_capsule?"another kind":"none")
        }
        return
    }
    world:=world_pose(s,e)
    scale:=linalg.abs(world.scale)
    filter:=collision_of(s,e,capsule,changed)
    desc:=character_desc(config,capsule,scale,filter,e)
    key:=character_key(config,capsule,scale)
    if l.kind==.Character && sim.character_valid(w,l.character) && l.made==key {
        current:=sim.character_desc(w,l.character)
        next:=desc
        next.radius,next.height,next.mass,next.step_height,next.filter=current.radius,current.height,current.mass,current.step_height,current.filter
        if next.drag==0 {next.drag=sim.CD_HUMAN}
        if next!=current {sim.character_set_desc(w,l.character,desc)}
        body:=sim.character_body(w,l.character)
        // Its move turns it: the angular locks are always on.
        if locks:=body_locks(config.locks);sim.body_locks(w,body)!=locks+{.Lock_Angular_X,.Lock_Angular_Y,.Lock_Angular_Z} {sim.character_set_locks(w,l.character,locks)}
        if current.filter!=filter {sim.character_set_filter(w,l.character,filter)}
        if changed {surface_set(w,sim.character_shape(w,l.character),capsule)}
        held:=sim.body_rotation(w,body)
        offset:=sim.character_position(w,l.character)-world.position
        moved:=linalg.dot(offset,offset)>POSE_EPSILON*POSE_EPSILON
        if s.playing {
            // A write that turns it where it is cannot be taken: its turn is that of its move and its vertical.
            if !moved && row_changed(s.transforms,s.written,e) && pose_differs({world.position,held},{world.position,world.rotation}) {
                core.report(s.problems,e,"physics.character_turn","Character %q was turned by another function while it plays, and a Character turns with its move and its vertical: turn it with its move's look, or put it turned with core.place(placer,entity,position,rotation)",core.name_get(s.names,e))
            }
            if foreign_write(s,e,"Character",sim.body_transform(w,body),moved) {
                sim.character_set_position(w,l.character,world.position)
                state.stats.teleports+=1
            }
            return
        }
        if moved {
            sim.character_set_position(w,l.character,world.position)
            state.stats.teleports+=1
        }
        if pose_differs({world.position,held},{world.position,world.rotation}) {sim.character_set_rotation(w,l.character,world.rotation)}
        return
    }
    position,rotation,frame:=world.position,world.rotation,mm.QUAT_IDENTITY
    if l.kind==.Character && sim.character_valid(w,l.character) {
        position=sim.character_position(w,l.character)
        rotation=sim.body_rotation(w,sim.character_body(w,l.character))
        frame=sim.character_state(w,l.character).up_frame
    }
    link_release(s,l)
    l.character=sim.character_create(w,desc,position,rotation,frame)
    if l.character=={} {
        s.unmade=true
        core.report(s.problems,e,"physics.characters","its Character is not made: the %d characters of Physics_Settings.characters are in use, or its capsule, mass, max_slope, push_force or up_speed is not valid; raise characters, or fix the Character and its Collider",w.desc.character_capacity)
        return
    }
    state.stats.characters_created+=1
    if config.locks!={} {sim.character_set_locks(w,l.character,body_locks(config.locks))}
    if !collider_surface_same({},capsule) {surface_set(w,sim.character_shape(w,l.character),capsule)}
    if linear,_:=made_velocity(s,e);linear!={} {
        sim.body_set_linear_velocity(w,sim.character_body(w,l.character),linear)
    }
    l.kind,l.made=.Character,key
    target_made(s,l,e)
}

// The velocities a body is made with: those of its pose target, or those a saved
// game left in its Motion.
@(private)
made_velocity :: proc(s:^Sync,e:core.Entity) -> (linear,angular:[3]f32) {
    if target,on:=core.get(s.targets,e);on {return target.linear,target.angular}
    if held,ok:=core.get(s.motions,e);ok {return held.linear,held.angular}
    return
}

@(private)
body_locks :: proc "contextless" (locks:Body_Locks) -> (flags:sim.Body_Flags) {
    if .Linear_X in locks {flags+={.Lock_Linear_X}}
    if .Linear_Y in locks {flags+={.Lock_Linear_Y}}
    if .Linear_Z in locks {flags+={.Lock_Linear_Z}}
    if .Angular_X in locks {flags+={.Lock_Angular_X}}
    if .Angular_Y in locks {flags+={.Lock_Angular_Y}}
    if .Angular_Z in locks {flags+={.Lock_Angular_Z}}
    return
}

// The filter of a collider under the settings of the world. A preset the code does not declare is
// reported once, when the collider or the settings change; it is the Default category colliding with
// every category.
@(private)
collision_of :: proc(s:^Sync,e:core.Entity,collider:Collider,changed:bool) -> sim.Filter {
    filter:=collision_filter(s.collision,collider)
    if !changed && !s.collision_changed {return filter}
    info:=s.app!=nil?s.app.info:nil
    if collider.preset!=PRESET_CUSTOM && !collision_declared(info,Collision_Preset,i64(collider.preset)) {
        core.report(s.problems,e,"physics.collision","its Collider uses collision preset %d, which no code declares; choose a declared preset, or declare it (PRESET_NAME :: physics.Collision_Preset(%d))",collider.preset,collider.preset)
    }
    return filter
}

// A negative axis of the scale mirrors the collider: its center goes to the other side, and a symmetric
// primitive keeps its size.
@(private)
collider_desc :: proc "contextless" (collider:Collider,scale:[3]f32,filter:sim.Filter,e:core.Entity) -> sim.Shape_Desc {
    desc:=sim.SHAPE_DESC_DEFAULT
    size:=linalg.abs(scale)
    switch collider.kind {
    case .Hull,.Mesh,.Heightfield,.External,.Auto,.Volume:
    case .Box:     desc.geometry=sim.Box{collider.size*size}
    case .Sphere:  desc.geometry=sim.Sphere{collider.size.x*max(size.x,size.y,size.z)}
    case .Capsule: desc.geometry=sim.Capsule{collider.size.x*max(size.x,size.z),collider.size.y*size.y}
    case .Cylinder: desc.geometry=sim.Cylinder{collider.size.x*max(size.x,size.z),collider.size.y*size.y}
    }
    desc.convex_radius=collider_round(collider,scale)
    desc.transform.p=collider.center*scale
    desc.friction,desc.restitution,desc.density=collider.friction,collider.restitution,collider.density
    desc.filter,desc.user_data=filter,u64(e)
    desc.surface_speed,desc.one_way,desc.dominance=collider.surface_speed,collider.one_way,collider.dominance
    desc.drag=collider.drag
    return desc
}

// Makes the shapes of a collider on body: one, or one per convex piece of a Hull whose mesh has several, all
// alike but for their hull. An Auto collider is as auto_kind resolved it: still Auto, the pieces of a
// decomposition of its mesh, or one hull when it has fewer than two. Those of a compound go where relative
// puts the entity. Nothing stays made when one fails.
@(private)
collider_shapes_make :: proc(s:^Sync,l:^Link,e:core.Entity,body:sim.Body_Handle,collider:Collider,scale:[3]f32,filter:sim.Filter,relative:^mm.Transform=nil) -> Shape_Failure {
    state:=s.state
    w:=&state.world
    desc:=collider_desc(collider,scale,filter,e)
    failure:=collider_round_fits(collider,scale)?Shape_Failure.None:.Convex_Radius
    pieces:bool
    hulls:=collider.kind==.Hull || collider.kind==.Auto
    if failure==.None && hulls {
        pieces,failure=collider_pieces_make(s,l,e,scale,collider.convex_radius,collider.kind==.Auto)
        if pieces {desc.geometry=hull_or_mesh(l.hull,l.mesh)}
    }
    if failure==.None && !pieces && (hulls || collider.kind==.Mesh || collider.kind==.Heightfield || collider.kind==.Volume) {
        origin:[3]f32
        desc.geometry,origin,failure=collider_geometry(s,l,hulls?.Hull:collider.kind,e,scale,hulls?collider.convex_radius:desc.convex_radius)
        desc.transform.p+=origin
    }
    // A hull is made at the signs of the scale (hull_signs): its shapes take the sizes, which the mesh of a
    // flat one, made at the scale, ignores.
    if hulls {desc.scale=linalg.abs(scale)}
    if relative!=nil {desc.transform={relative.position+mm.quat_rotate(relative.rotation,desc.transform.p),relative.rotation}}
    l.shape=failure==.None?sim.shape_create(w,body,desc):{}
    if failure==.None && l.shape=={} {failure=int(w.shape_count)<w.desc.shape_capacity?.Shapes:.Shapes_Full}
    for &piece in pieces_of(state,l) {
        if failure!=.None {break}
        desc.geometry=hull_or_mesh(piece.hull,piece.mesh)
        piece.shape=sim.shape_create(w,body,desc)
        if piece.shape=={} {failure=int(w.shape_count)<w.desc.shape_capacity?.Shapes:.Shapes_Full}
    }
    if failure==.Shapes_Full {s.unmade=true}
    if failure!=.None {
        if l.shape!={} {sim.shape_destroy(w,l.shape)}
        l.shape={}
        pieces_shapes_destroy(s,l)
        geometry_release(s,l)
        return failure
    }
    state.stats.shapes_created+=1+u64(l.pieces.count)
    return .None
}

// Destroys the shapes of the pieces after the first of a link: how many there were.
@(private)
pieces_shapes_destroy :: proc(s:^Sync,l:^Link) -> (count:u64) {
    w:=&s.state.world
    for &piece in pieces_of(s.state,l) {
        if sim.shape_valid(w,piece.shape) {
            sim.shape_destroy(w,piece.shape)
            count+=1
        }
        piece.shape={}
    }
    return
}

// A shape of the link is gone from the simulation without the link letting it go.
@(private)
link_shapes_lost :: proc(s:^Sync,l:^Link) -> bool {
    w:=&s.state.world
    if l.shape!={} && !sim.shape_valid(w,l.shape) {return true}
    for piece in pieces_of(s.state,l) {
        if !sim.shape_valid(w,piece.shape) {return true}
    }
    return false
}

// Gives the shapes of a link the filter of its collider, and its surface when it changed.
@(private)
shapes_restyle :: proc(s:^Sync,l:^Link,collider:Collider,filter:sim.Filter,changed:bool) {
    w:=&s.state.world
    restyle :: proc(w:^sim.World,shape:sim.Shape_Handle,collider:Collider,filter:sim.Filter,changed:bool) {
        if sim.shape_filter(w,shape)!=filter {sim.shape_set_filter(w,shape,filter)}
        if changed {surface_set(w,shape,collider)}
    }
    restyle(w,l.shape,collider,filter,changed)
    for piece in pieces_of(s.state,l) {restyle(w,piece.shape,collider,filter,changed)}
}

// Whether two colliders give their contacts the same rules; a change is applied to the shape as it is.
@(private)
collider_surface_same :: proc "contextless" (a,b:Collider) -> bool {
    return a.surface_speed==b.surface_speed && a.one_way==b.one_way && a.dominance==b.dominance && a.drag==b.drag
}

// Wakes the body only when the surface differs.
@(private)
surface_set :: proc(w:^sim.World,shape:sim.Shape_Handle,collider:Collider) {
    if speed,one_way,dominance:=sim.shape_surface(w,shape);speed!=collider.surface_speed || one_way!=collider.one_way || dominance!=collider.dominance {
        sim.shape_set_surface(w,shape,collider.surface_speed,collider.one_way,collider.dominance)
    }
    sim.shape_set_drag(w,shape,collider.drag)
}

// What the game asked for since the last tick.
// A teleport is a jump: who draws the entity between two ticks takes it as
// coming from where it is put, turned as it was turned, and not from where
// it was.
@(private)
jumped :: proc(s:^Sync,e:core.Entity,from:[3]f32,turn:mm.Quat,to:[3]f32) {
    if s.jumps!=nil {core.jump(s.jumps,e,{to-mm.quat_rotate(turn,from),turn,{1,1,1}})}
}

// A volume where it is, for the simulation to ask how much of it a point is in.
@(private)
Area_Place :: struct {
    area:volume.Volume,
    pose:mm.Transform,
    blend:f32,
    outline:[]mm.Path_Point,
    state:^Physics_State,
    per_mass:bool,
}

// Applies a request of an area, which names no entity; false for any other request.
@(private)
area_apply :: proc(s:^Sync,request:Body_Request) -> bool {
    if request.kind==.Area_Strain {return true}
    if request.kind!=.Area_Force && request.kind!=.Area_Impulse {return false}
    place:=Area_Place{request.area,{request.position,request.rotation==0?mm.QUAT_IDENTITY:request.rotation,request.scale=={}?[3]f32{1,1,1}:request.scale},request.blend,volume.spline_outline(s.splines,request.entity),s.state,request.override}
    weight :: proc "contextless" (user:rawptr,point:[3]f32) -> f32 {
        p:=(^Area_Place)(user)
        return volume.weight(p.area,p.pose,point,p.blend,p.outline)
    }
    held :: proc(user:rawptr,body:sim.Body_Handle,impulse:[3]f32) -> bool {
        p:=(^Area_Place)(user)
        return frozen_impulse(p.state,body,impulse,p.per_mass)
    }
    ok:=volume.valid(place.area,place.pose,place.outline) && request.blend>=0 && request.blend<=max(f32) && request.strength>=-max(f32) && request.strength<=max(f32)
    for value in request.linear {ok=ok && value>=-max(f32) && value<=max(f32)}
    if ok {
        radial:=request.linear=={}
        force:=radial?[3]f32{request.strength,0,0}:linalg.normalize0(request.linear)*request.strength
        // Away from a plane is along its normal.
        if radial && place.area.shape==.Plane {radial,force=false,mm.quat_rotate(place.pose.rotation,[3]f32{0,1,0})*request.strength}
        area:=sim.Area{bounds=volume.bounds(place.area,place.pose,place.outline),center=place.pose.position,weight=weight,held=held,user=&place}
        // From the middle of a cone, what is near its apex would go back to it.
        if apex,opens:=volume.cone_apex(place.area,place.pose);opens {area.center=apex}
        _,ok=sim.world_apply_area(&s.state.world,area,force,radial,request.kind==.Area_Impulse,request.override,request.filter)
    }
    if !ok {area_problem(s,request)}
    return true
}

@(private)
place_pose :: proc(request:core.Place_Request) -> (pose:sim.Transform,ok:bool) {
    if !sim.finite(request.position) || !sim.finite(request.rotation) {return}
    return {request.position,request.rotation==0?mm.QUAT_IDENTITY:request.rotation},true
}

@(private)
places_apply :: proc(s:^Sync,platform:=core.NONE) {
    w:=&s.state.world
    for request,i in s.places {
        e:=request.entity
        if e==core.NONE || platform!=core.NONE && platform!=e {continue}
        if platform!=core.NONE {s.places[i].entity=core.NONE}
        pose,valid:=place_pose(request)
        if !valid {
            core.report(s.problems,e,"physics.place","its requested place is not finite; send a finite position and rotation to core.place")
            continue
        }
        l:=link_find(s.state,e)
        rotation:=pose.q
        frozen:=held_of(s.state,e)
        if frozen!=nil && .Freeze not_in frozen.by {frozen=nil}
        if frozen!=nil && (request.at_rest || request.turn!=0) {
            // What it goes on with when it thaws is turned as its velocity would be.
            for v in ([4]^[3]f32{&frozen.saved_linear,&frozen.saved_angular,&frozen.stored_impulse,&frozen.stored_angular_impulse}) {
                v^=request.at_rest?{}:mm.quat_rotate(request.turn,v^)
            }
        }
        if l==nil || !link_made(s.state,l) {
            // Without a body (it rides a mount, or waits for its geometry) its Transform goes there, and its body
            // is made there.
            if row:=core.row_of(s.transforms,e);row>=0 {
                if position,turned,ok:=local_of(s.transforms,s.parents,e,pose);ok {
                    was,_:=core.world_of(s.transforms,s.parents,e)
                    written:=core.edit_at(s.transforms,row)
                    written.position,written.rotation=position,turned
                    jumped(s,e,was.position,rotation*conj(was.rotation),request.position)
                    if request.at_rest {motion_stop(s,e)}
                    continue
                }
            }
            core.report(s.problems,e,"physics.place","its body was not made and its Transform cannot hold the place; read the problems of the entity about its body and fix them")
            continue
        }
        if l.kind==.Character {
            body:=sim.character_body(w,l.character)
            was:=sim.body_transform(w,body)
            sim.character_set_position(w,l.character,request.position)
            sim.character_set_rotation(w,l.character,rotation)
            rotation=sim.body_rotation(w,body)
            if request.at_rest {
                sim.character_launch(w,l.character,{},true)
            } else if request.turn!=0 && frozen==nil {
                sim.character_launch(w,l.character,mm.quat_rotate(request.turn,sim.character_velocity(w,l.character)),true)
            }
            jumped(s,e,was.p,rotation*conj(was.q),request.position)
            link_touch(s.state,l)
            pose_write(s,l,e,{request.position,rotation})
        } else {
            was:=link_entity_pose(l,sim.body_transform(w,l.body))
            at:=link_body_pose(l,pose)
            sim.body_set_transform(w,l.body,at.p,at.q)
            if request.at_rest {
                sim.body_set_velocity(w,l.body,{},{})
            } else if request.turn!=0 {
                sim.body_set_velocity(w,l.body,mm.quat_rotate(request.turn,sim.body_linear_velocity(w,l.body)),mm.quat_rotate(request.turn,sim.body_angular_velocity(w,l.body)))
            }
            jumped(s,e,was.p,rotation*conj(was.q),request.position)
            link_touch(s.state,l)
            pose_write(s,l,e,at)
        }
        s.state.stats.teleports+=1
    }
}

// Cancel before replay: zeroing velocity alone cannot
// undo a force accumulated on the step that made the body.
@(private)
request_stopped :: proc(s:^Sync,request:Body_Request) -> bool {
    if len(s.places)==0 {return false}
    #partial switch request.kind {
    case .Velocity,.Impulse,.Force,.Kinematic:
        e:=request.entity
        for place in s.places {
            if place.entity!=e || !place.at_rest {continue}
            pose,valid:=place_pose(place)
            if !valid {continue}
            if l:=link_find(s.state,e);l!=nil && link_made(s.state,l) {return true}
            if !core.has(s.transforms,e) {return false}
            if _,_,ok:=local_of(s.transforms,s.parents,e,pose);ok {return true}
        }
    }
    return false
}

// A launch force belongs to the prefab's first step. Other forces are per-step input.
@(private)
request_defer :: proc(s:^Sync,request:Body_Request,prefab:=false) {
    state:=s.state
    if request.kind==.Force && !prefab &&
       (s.instances==nil || !core.has(s.instances,request.entity)) {return}
    #partial switch request.kind {
    case .Force:
        #reverse for &old,i in state.deferred {
            if old.request.entity==request.entity && old.request.kind==.Force && old.pass!=state.pass {
                ordered_remove(&state.deferred,i)
            }
        }
    case .Velocity,.Kinematic,.Manipulate,.Freeze:
        for &old,i in state.deferred {
            if old.request.entity==request.entity && old.request.kind==request.kind {
                ordered_remove(&state.deferred,i)
                break
            }
        }
    }
    if len(state.deferred)>=BODIES_PER_TICK {
        request_problem(s,request.entity,request.kind,"physics.deferred_capacity",
            "too many requests are waiting for bodies","send fewer requests until the bodies are ready")
        return
    }
    append(&state.deferred,Deferred_Request{request,state.pass,prefab})
}

// A removed link cancels its requests. Replay ready ones before this tick's input.
@(private)
requests_resume :: proc(s:^Sync) {
    state:=s.state
    kept:=0
    for pending in state.deferred {
        request:=pending.request
        e:=request.entity
        if s.entities!=nil && !core.alive(s.entities,e) {continue}
        if s.pending!=nil && core.raw_row(core.raw(s.pending),e)>=0 {
            if request_stopped(s,request) {continue}
            state.deferred[kept]=pending
            kept+=1
            continue
        }
        l:=link_find(state,e)
        next:=pending
        if pending.prefab {
            // The body creation budget starts when the prefab has placed its rows.
            next.pass,next.prefab=state.pass,false
        } else if l==nil {continue}
        if l==nil || !l.pending {
            requests_apply(s,{request})
        } else if request_stopped(s,request) {
            continue
        } else if state.pass-next.pass>REQUEST_WAIT_TICKS {
            request_problem(s,request.entity,request.kind,"physics.deferred_expired",
                "its body took too long to load","check collider loading or spawn fewer bodies at once")
        } else {
            state.deferred[kept]=next
            kept+=1
        }
    }
    base.truncate(&state.deferred,kept)
}

@(private)
requests_apply :: proc(s:^Sync,requests:[]Body_Request) {
    state:=s.state
    w:=&state.world
    for request in requests {
        if area_apply(s,request) {continue}
        e:=request.entity
        if request.kind==.Ripple {
            l:=core.entity_map_get(&state.fluids,e)
            if l==nil || !sim.fluid_ripple_push(w,l.fluid,request.position.x,request.position.z,request.linear.x,request.linear.y) {
                request_problem(s,e,request.kind,"physics.request_ripples","it has no Fluid with ripples whose grid holds that disc, or the radius or the volume is out of range","send it to the entity of a Fluid whose Fluid_Waves have a ripple_cell, with a radius over 0 within the grid")
            }
            continue
        }
        if !sim.finite(request.linear,request.angular,request.point,request.position) || !sim.finite(request.rotation) || !sim.finite(request.max_force,request.hertz) || request.max_force<0 || request.hertz<0 {
            request_problem(s,e,request.kind,"physics.request_value","its position, rotation, linear, angular, point, max_force or hertz values are not finite, or one of the last two is below 0","send finite values")
            continue
        }
        if s.entities!=nil && e!=core.NONE && !core.alive(s.entities,e) {continue}
        if request_stopped(s,request) {continue}
        if s.pending!=nil && core.raw_row(core.raw(s.pending),e)>=0 {
            request_defer(s,request,true)
            continue
        }
        l:=link_find(state,e)
        if s.instances!=nil && core.has(s.instances,e) && !core.has(s.rigids,e) &&
           !core.has(s.characters,e) && (l==nil || l.kind!=.Proxy) {
            request_problem(s,e,request.kind,"physics.request_body",
                "the prefab root has no Rigid_Body","add a Rigid_Body to the root or target its body")
            continue
        }
        if l!=nil && l.pending {
            request_defer(s,request)
            continue
        }
        if l!=nil && l.kind==.Compound && l.owner==core.NONE {
            // A body that does not move takes no velocity, impulse or force.
            if request.kind!=.Kinematic && request.kind!=.Manipulate {continue}
            l=body_own(s,e,l)
        }
        if l==nil || l.kind==.None || l.kind==.Compound {
            why:=l!=nil && l.kind==.Compound?"its Collider is part of the body of an ancestor":"it has no body in the simulation"
            request_problem(s,e,request.kind,"physics.request_body",why,"send it to an entity with a Rigid_Body, a Collider of its own or a Character")
            continue
        }
        rotation:=request.rotation==0?mm.QUAT_IDENTITY:request.rotation
        // What places the entity of a proxy places its body behind it.
        at:=link_body_pose(l,{request.position,rotation})
        h:=held_of(state,e)
        frozen:=h!=nil && .Freeze in h.by
        if l.kind==.Character {
            switch request.kind {
            // Frozen, it takes its launches when it thaws.
            case .Velocity:         sim.character_launch(w,l.character,request.linear,true)
            case .Impulse:          sim.character_launch(w,l.character,request.linear/sim.character_desc(w,l.character).mass)
            case .Force:            sim.body_apply_force(w,sim.character_body(w,l.character),request.linear)
            case .Freeze:           body_freeze_apply(s,e,l,request.override)
            case .Area_Force,.Area_Impulse,.Area_Strain,.Ripple:
            case .Kinematic,.Manipulate,.Release_Manipulation: request_problem(s,e,request.kind,"physics.request_character","a Character moves by its Character_Move","teleport it, give it a velocity or an impulse, or write its Character_Move")
            }
            continue
        }
        if !sim.body_valid(w,l.body) {
            request_problem(s,e,request.kind,"physics.request_body","its body was not made","read the problems of the entity about its body and fix them")
            continue
        }
        link_touch(state,l)
        switch request.kind {
        case .Freeze: body_freeze_apply(s,e,l,request.override)
        case .Velocity:
            if frozen {
                h.saved_linear,h.saved_angular,h.stored_impulse,h.stored_angular_impulse=request.linear,request.angular,{},{}
                continue
            }
            sim.body_set_velocity(w,l.body,request.linear,request.angular)
        case .Impulse:
            if frozen {
                h.stored_impulse+=request.linear
                h.stored_angular_impulse+=request.angular
                if request.at_point {h.stored_angular_impulse+=linalg.cross(request.point-sim.body_own_center(w,l.body),request.linear)}
                continue
            }
            if request.linear!={} {
                if request.at_point {sim.body_apply_impulse_at(w,l.body,request.linear,request.point)} else {sim.body_apply_impulse(w,l.body,request.linear)}
            }
            if request.angular!={} {sim.body_apply_angular_impulse(w,l.body,request.angular)}
        case .Force:
            if request.at_point {sim.body_apply_force_at(w,l.body,request.linear,request.point)} else {sim.body_apply_force(w,l.body,request.linear)}
            if request.angular!={} {sim.body_apply_torque(w,l.body,request.angular)}
        case .Area_Force,.Area_Impulse,.Area_Strain,.Ripple:
        case .Kinematic:
            // A world target starts from the placed pose, even when the body is ready on tick zero.
            if len(s.places)>0 {places_apply(s,e)}
            if s.playing {
                sim.body_set_kinematic_target(w,l.body,at.p,at.q,s.dt)
            } else {
                sim.body_set_transform(w,l.body,at.p,at.q)
                pose_write(s,l,e,at)
            }
        case .Manipulate:
            qscale:=max(abs(rotation.x),abs(rotation.y),abs(rotation.z),abs(rotation.w))
            rotation=linalg.normalize(quaternion(x=rotation.x/qscale,y=rotation.y/qscale,z=rotation.z/qscale,w=rotation.w/qscale))
            h=held_take(state,e)
            if h==nil {memory_problem(s.problems,e,"what physics holds, so the manipulation does not take the body");continue}
            was:=held_kinematic(h^)
            // Another link of the same body hands over its manipulation and its spring; the holds it ends
            // let go once this one holds.
            ended:=0
            for &other,at in state.held.values {
                if &other==h || .Manipulation not_in other.by {continue}
                if by:=link_find(state,state.held.entities[at]);by==nil || by.body!=l.body {continue}
                other_was:=held_kinematic(other)
                if h.by=={} {
                    h.pull=other.pull
                    h.by+={.Manipulation}
                } else if sim.joint_valid(w,other.pull) {sim.joint_destroy(w,other.pull)}
                other.by-={.Manipulation}
                other.release,other.pull=false,{}
                if other_was && !held_kinematic(other) {ended+=1}
            }
            h.follow=request.override || sim.body_own_type(w,l.body)!=.Dynamic
            h.by+={.Manipulation}
            h.pose[.Manipulation]=link_body_pose(l,{request.position,rotation})
            h.max_force,h.hertz=request.max_force,request.hertz
            h.release=false
            pulled:=hold_type(state,h,l,e,was,s.rigids)
            for _ in 0..<ended {sim.body_hold(w,l.body,false)}
            if !pulled {
                core.report(s.problems,e,"physics.joints","a manipulation does not pull it: the %d joints of Physics_Settings.joints are in use; raise joints, or remove joints",w.desc.joint_capacity)
                hold_end(state,h,l,e,.Manipulation,s.rigids)
                continue
            }
            // A body its pose target holds heads for the manipulation once the target lets it go.
            if .Target in h.by {continue}
            pose:=h.pose[.Manipulation]
            if !s.playing {
                sim.body_set_transform(w,l.body,pose.p,pose.q)
                sim.body_set_velocity(w,l.body,{},{})
                pose_write(s,l,e,sim.body_transform(w,l.body))
            } else if h.follow {
                sim.body_set_kinematic_target(w,l.body,pose.p,pose.q,s.dt)
            }
        case .Release_Manipulation:
            if h!=nil && .Manipulation in h.by {
                h.release=true
                if !s.playing || !h.follow || .Target in h.by || !pose_differs(sim.body_transform(w,l.body),h.pose[.Manipulation]) {hold_end(state,h,l,e,.Manipulation,s.rigids)}
            }
        }
    }
}

// Takes a Collider off the static body of the world, as a kinematic move, a manipulation or a joint does:
// it gets a body of its own, static, which it keeps.
@(private)
body_own :: proc(s:^Sync,e:core.Entity,l:^Link) -> ^Link {
    l.own=true
    // A sync in the tick already went through it.
    if at:=link_index(s.state,l);at<len(s.state.visited) {s.state.visited[at]=s.state.pass-1}
    entity_sync(s,e)
    return link_find(s.state,e)
}

// A force or impulse over a volume that the simulation refused.
@(private)
area_problem :: proc(s:^Sync,request:Body_Request) {
    core.report(s.problems,core.NONE,"physics.request_area","a %v request of Body_Requests did nothing: its volume has no size or a pose that is not finite, or its blend, its strength or its direction is not finite; send apply_area a volume of volume.box, volume.sphere, volume.capsule, volume.cylinder, volume.cone, volume.plane or volume.outline (with outline_of the entity of its Spline) with a positive size and finite values",request.kind)
}

// Brings back into the rows what the step left: the pose, the Motion and the state of the bodies it moved or
// woke, of the links something else addressed (link_touch) and of the proxies, in link order.
@(private)
poses_write :: proc(s:^Sync) {
    state:=s.state
    w:=&state.world
    integrated,woken:=sim.world_stepped(w)
    for slots in ([2][]i32{integrated,woken}) {
        for slot in slots {
            body,user:=sim.body_at(w,slot)
            if l:=link_find(state,core.Entity(user));l!=nil && l.kind==.Body && l.body==body {link_touch(state,l)}
        }
    }
    #reverse for e,at in state.proxies {
        if l:=link_find(state,e);l!=nil && l.kind==.Proxy {link_touch(state,l)} else {unordered_remove(&state.proxies,at)}
    }
    if state.touched_all {
        clear(&state.touched)
        state.touched_all=false
        for &l,at in state.links.values {
            if link_write(s,&l,state.links.entities[at]) {link_touch(state,&l)}
        }
        return
    }
    slice.sort(state.touched[:])
    // A link to write again takes the place of one already written: what is left is the list of the next step.
    again,last:=0,max(u32)
    for at in state.touched {
        if at==last || int(at)>=len(state.links.values) {continue}
        last=at
        if link_write(s,&state.links.values[at],state.links.entities[at]) {
            state.touched[again]=at
            again+=1
        }
    }
    base.truncate(&state.touched,again)
}

// What the step left of one link. True when its rows change again without the step moving its body: one that
// fell asleep keeps for this tick the group it moved in.
@(private)
link_write :: proc(s:^Sync,l:^Link,e:core.Entity) -> (again:bool) {
    w:=&s.state.world
    switch l.kind {
    case .None,.Compound,.Character:
    case .Body,.Proxy:
        // A held body is kinematic: one static is as its rows say.
        if !sim.body_valid(w,l.body) || l.kind==.Body && sim.body_type(w,l.body)==.Static {return}
        awake:=sim.body_is_awake(w,l.body)
        // A proxy is touched when its center changes, asleep or not.
        if awake || l.kind==.Proxy {pose_write(s,l,e,sim.body_transform(w,l.body))}
        return motion_write(s,e,l.body,awake,l.kind==.Proxy,l.kind==.Proxy?l.pose.p:{})!=0 && !awake
    }
    return
}

// A character's local pose and follow target both need its parent's pose from this step.
@(private)
characters_write :: proc(s:^Sync) {
    w:=&s.state.world
    for row in 0..<core.count(s.characters) {
        e:=core.entity_at(s.characters,row)
        l:=link_find(s.state,e)
        if l==nil || l.kind!=.Character || !sim.character_valid(w,l.character) {continue}
        found:=sim.character_state(w,l.character)
        next:=Character_State{
            standing=.Standing in found.ground,walkable=.Walkable in found.ground,ground_distance=found.ground_distance,
            ground_normal=found.ground_normal,ground_velocity=found.ground_velocity,ground_turn=found.ground_turn,wall_normal=found.wall_normal,
            fluid=found.fluid,submersion=found.submersion,head_depth=found.head_depth,depth=found.depth,fluid_velocity=found.fluid_velocity,
            height=sim.character_desc(w,l.character).height,
        }
        if result:=core.edit(s.character_states,e);result!=nil {
            next.cramped=result.cramped
            result^=next
        } else if !core.add(s.character_states,e,next) {
            memory_problem(s.problems,e,"the state of the character")
        }
        body:=sim.character_body(w,l.character)
        motion_write(s,e,body,sim.body_is_awake(w,body),false)
        pose_write(s,l,e,sim.body_transform(w,body))
    }
    return
}

// The core.Motion of what a body moves, including the first step of a new body.
// Returns the group it wrote. The entity stands at offset (m) in the frame of the body.
@(private)
motion_write :: proc(s:^Sync,e:core.Entity,body:sim.Body_Handle,awake,proxy:bool,offset:=[3]f32{}) -> u32 {
    w:=&s.state.world
    _,center,_:=sim.body_mass_properties(w,body)
    next:=core.Motion{
        linear=sim.body_linear_velocity(w,body),angular=sim.body_angular_velocity(w,body),
        center=center-offset,island=s.grouped?sim.body_group(w,body):0,awake=awake,
    }
    if motion:=core.edit(s.motions,e);motion!=nil {
        motion^=next
    } else if (proxy || sim.body_own_type(w,body)!=.Static) && !core.add(s.motions,e,next) {
        memory_problem(s.problems,e,"the motion of the body")
    }
    return next.island
}

// What steers an entity; nil when nothing does.
@(private)
held_of :: proc "contextless" (state:^Physics_State,e:core.Entity) -> ^Held {
    return core.entity_map_get(&state.held,e)
}

@(private)
held_take :: proc(state:^Physics_State,e:core.Entity) -> ^Held {
    if h:=held_of(state,e);h!=nil {return h}
    h,_:=core.entity_map_put(&state.held,e,Held{})
    return h
}

@(private)
held_kinematic :: proc "contextless" (h:Held) -> bool {
    return h.by&(HOLDS_STILL+{.Target,.Mover})!={} || .Manipulation in h.by && h.follow
}

// A source lets go.
@(private)
hold_end :: proc(state:^Physics_State,h:^Held,l:^Link,e:core.Entity,source:Hold_Source,rigids:^core.Table(Rigid_Body,.Read)) {
    if source not_in h.by {return}
    was:=held_kinematic(h^)
    h.by-={source}
    if source==.Manipulation {h.release=false}
    hold_type(state,h,l,e,was,rigids)
}

// Freezes a body or a character, or thaws it: it goes on from the velocity it had, with what it was given while
// it was frozen, unless something else still holds it.
@(private)
body_freeze_apply :: proc(s:^Sync,e:core.Entity,l:^Link,frozen:bool) {
    state:=s.state
    w:=&state.world
    h:=held_of(state,e)
    if frozen==(h!=nil && .Freeze in h.by) {return}
    body:=l.kind==.Character?sim.character_body(w,l.character):l.body
    if !frozen {
        hold_end(state,h,l,e,.Freeze,s.rigids)
        if held_kinematic(h^) {return}
        sim.body_set_velocity(w,body,h.saved_linear,h.saved_angular)
        if h.stored_impulse!={} {sim.body_apply_impulse(w,body,h.stored_impulse)}
        if h.stored_angular_impulse!={} {sim.body_apply_angular_impulse(w,body,h.stored_angular_impulse)}
        return
    }
    h=held_take(state,e)
    if h==nil {
        memory_problem(s.problems,e,"what physics holds, so it is not frozen")
        return
    }
    h.saved_linear,h.saved_angular=sim.body_linear_velocity(w,body),sim.body_angular_velocity(w,body)
    h.stored_impulse,h.stored_angular_impulse={},{}
    was:=held_kinematic(h^)
    h.by+={.Freeze}
    hold_type(state,h,l,e,was,s.rigids)
    sim.body_set_velocity(w,body,{},{})
}

// Keeps an impulse for a frozen body until it thaws (N s; with per_mass, m/s); false when it is not frozen.
@(private)
frozen_impulse :: proc(state:^Physics_State,body:sim.Body_Handle,impulse:[3]f32,per_mass:bool) -> bool {
    w:=&state.world
    for &h,at in state.held.values {
        if .Freeze not_in h.by {continue}
        l:=link_find(state,state.held.entities[at])
        if l==nil {continue}
        if l.kind==.Character {
            if sim.character_body(w,l.character)!=body {continue}
            return sim.character_launch(w,l.character,per_mass?impulse:impulse/sim.character_desc(w,l.character).mass)
        }
        if l.body!=body || sim.body_own_type(w,body)!=.Dynamic {continue}
        if per_mass {h.saved_linear+=impulse} else {h.stored_impulse+=impulse}
        return true
    }
    return false
}

// Gives the body the type its holds ask (was: whether they held it as kinematic before) and the spring of a
// manipulation that pulls. Held as kinematic, it holds the body once (sim.body_hold); let go, the body has
// its own type again unless something else holds it: moving as it was when it is dynamic, else at rest.
// false when no joint is left for the spring.
@(private)
hold_type :: proc(state:^Physics_State,h:^Held,l:^Link,e:core.Entity,was:bool,rigids:^core.Table(Rigid_Body,.Read)) -> bool {
    w:=&state.world
    if l.kind==.Character {
        sim.character_set_held(w,l.character,h.by&HOLDS_STILL!={})
        return true
    }
    if !sim.body_valid(w,l.body) {return true}
    now:=held_kinematic(h^)
    if now && !was {
        sim.body_hold(w,l.body,true)
    } else if was && !now {
        sim.body_hold(w,l.body,false)
        if sim.body_type(w,l.body)!=.Dynamic {sim.body_set_velocity(w,l.body,{},{})}
        if l.kind!=.Proxy {
            rigid,has_rigid:=core.get(rigids,e)
            body_mass_update(w,l.body,rigid,has_rigid)
        }
    }
    if !now && .Manipulation in h.by {return pull_set(state,h,l)}
    if sim.joint_valid(w,h.pull) {sim.joint_destroy(w,h.pull)}
    h.pull={}
    return true
}

// Box2D's mouse drag: a soft drive of PULL_HERTZ, critically damped, whose force is bounded by the weight
// of the body unless the manipulation asks for another, and whose torque by that force at the radius of gyration.
@(private) PULL_HERTZ :: 7.5
PULL_WEIGHTS :: 10 // times its weight a manipulation pulls a dynamic body with at the most
@(private) PULL_GRAVITY :: 9.81 // m/s2 of that weight, whatever the gravity where the body is

// Makes or tunes the spring that pulls a dynamic body toward its manipulation, from the world body.
@(private)
pull_set :: proc(state:^Physics_State,h:^Held,l:^Link) -> bool {
    w:=&state.world
    mass,_,inertia:=sim.body_mass_properties(w,l.body)
    force:=h.max_force>0?h.max_force:PULL_WEIGHTS*PULL_GRAVITY*mass
    hertz:=h.hertz>0?h.hertz:PULL_HERTZ
    gyration:=mass>0?math.sqrt((inertia[0,0]+inertia[1,1]+inertia[2,2])/(3*mass)):0
    // A proxy is pulled by where its entity stands, its center, not by the origin of its body.
    center:=l.kind==.Proxy?l.pose.p:{}
    desc:=sim.Joint_Desc{body_a=world_body(state),body_b=l.body,frame_b={center,sim.QUAT_IDENTITY},collide_connected=true}
    pose:=link_entity_pose(l,h.pose[.Manipulation])
    if sim.joint_drive_pose(&desc,pose.p,pose.q,hertz,1,force,force*gyration)!=.None {return false}
    if sim.joint_valid(w,h.pull) {
        if _,b:=sim.joint_bodies(w,h.pull);b==l.body && h.pull_center==center {return sim.joint_set_axes(w,h.pull,desc.linear,desc.angular)==.None}
        sim.joint_destroy(w,h.pull)
    }
    h.pull_center=center
    h.pull=sim.joint_create(w,desc)
    return h.pull!={}
}

// Where a held body heads: its pose target first.
@(private)
hold_pose :: proc "contextless" (h:Held) -> sim.Transform {
    if .Target in h.by {return h.pose[.Target]}
    if .Mover in h.by {return h.pose[.Mover]}
    return h.pose[.Manipulation]
}

// Sends the events of the simulation not sent yet. The step clears them, so
// what woke or slept between two steps is sent before the next one.
@(private)
events_forward :: proc(s:^Sync,events:^Physics_Events,sent:^[6]int) {
    w:=&s.state.world
    list:=sim.world_events(w)
    lengths:=[6]int{len(list.contact_begin),len(list.contact_end),len(list.overlap_begin),len(list.overlap_end),len(list.sleep),len(list.wake)}
    for &count,i in sent {count=min(count,lengths[i])}
    for event in list.contact_begin[sent[0]:] {
        core.push(&events.contact_begin,Contact_Begin{
            a=user_entity(event.users.body_a,event.users.shape_a),b=user_entity(event.users.body_b,event.users.shape_b),collider_a=core.Entity(event.users.shape_a),collider_b=core.Entity(event.users.shape_b),
            point=event.point,normal=event.normal,impulse=event.impulse,material=base.Asset_Id(event.surface),
        })
    }
    for event in list.contact_end[sent[1]:] {core.push(&events.contact_end,Contact_End{user_entity(event.users.body_a,event.users.shape_a),user_entity(event.users.body_b,event.users.shape_b),core.Entity(event.users.shape_a),core.Entity(event.users.shape_b)})}
    for event in list.overlap_begin[sent[2]:] {core.push(&events.overlap_begin,Overlap_Event{user_entity(event.users.body_a,event.users.shape_a),user_entity(event.users.body_b,event.users.shape_b),core.Entity(event.users.shape_a),core.Entity(event.users.shape_b),event.crossed})}
    for event in list.overlap_end[sent[3]:] {core.push(&events.overlap_end,Overlap_Event{user_entity(event.users.body_a,event.users.shape_a),user_entity(event.users.body_b,event.users.shape_b),core.Entity(event.users.shape_a),core.Entity(event.users.shape_b),event.crossed})}
    for event in list.sleep[sent[4]:] {core.push(&events.sleep,Body_Event{core.Entity(event.user_data)})}
    for event in list.wake[sent[5]:] {core.push(&events.wake,Body_Event{core.Entity(event.user_data)})}
    sent^=lengths
}
