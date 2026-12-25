package abilities_multiplayer

import "base:runtime"
import "core:mem"
import "core:testing"
import "mirai:core"
import "mirai:host"
import wire "mirai:net"
import "mirai:std/base"
import "mirai:transport"
import ab "plugins:abilities/runtime"
import anim "plugins:animation/runtime"
import rewind "plugins:animation_multiplayer/runtime"
import multiplayer "plugins:multiplayer/runtime"
import phys "plugins:physics/runtime"

@(private)
@(test_world)
Rewind_Test_World :: struct {
    using world:Test_World,
    marked:core.Table(multiplayer.Rewind),
    locals:core.Table(core.Transform),
    parents:core.Table(core.Parent),
    worlds:core.Table(core.World_Transform),
    hierarchy:core.Hierarchy,
    propagation:core.Propagation,
    jumps:core.Jumps,
    inputs:multiplayer.Remote_Inputs,
    time:core.Time,
    zone_sets:core.Table(anim.Hit_Zone_Set),
    zone_poses:core.Table(anim.Hit_Zone_Pose),
}

@(private="file") ZONE_TABLE :: base.Asset_Id{9,1}
@(private="file") RATE :: 60

// A player 150 ms behind the server (9 ticks at 60 Hz) saw a target that runs along +X at 10 m/s
// where it was then: its shot at that place hits its zone, and its shot at where the target is now
// misses it, through the collider the target has now. Judged now, the other way round.
@(test)
a_shooter_behind_hits_where_the_target_was :: proc(t:^testing.T) {
    w:Rewind_Test_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    physics:phys.Physics_State
    if !testing.expect(t,phys.test_state_make(&physics)) {return}
    defer phys.physics_state_free(&physics)
    history:rewind.Zone_History
    defer rewind.zone_history_free(&history)
    network:transport.Sim_Network
    if !testing.expect(t,transport.sim_init(&network,2)) {return}
    defer transport.sim_destroy(&network)
    session:=multiplayer.Net_Session{opened=true}
    defer multiplayer.net_session_free(&session)
    app:=host.App{info=&w.made_of,allocator=context.allocator,tick_dt=1.0/RATE}
    if !testing.expect(t,multiplayer.net_test_session(&session,&w,&w.made_of,&app,
        &network,0,.Server)) {return}
    rewinds:multiplayer.Rewind_History
    defer multiplayer.rewind_history_free(&rewinds)
    zones:[1]anim.Hit_Zones
    zones[0].zones[0]={shape=.Capsule,size={0.3,0.6,0}}
    rows:=[1]core.Record_Row{{table=ZONE_TABLE,row=1}}
    index:=[1]u32{0}
    set:=core.Record_Set{size=size_of(anim.Hit_Zones),rows=rows[:],index=index[:],values=mem.slice_to_bytes(zones[:])}
    target,shooter:=core.create(&w.entities),core.create(&w.entities)
    deck:=core.create(&w.entities)
    core.add(&w.locals,deck,core.TRANSFORM_IDENTITY)
    core.add(&w.locals,target,core.Transform{{0,0,-10},1,1})
    core.add(&w.parents,target,core.Parent{entity=deck})
    core.add(&w.marked,target,multiplayer.Rewind{})
    core.add(&w.zone_sets,target,anim.Hit_Zone_Set{zones={ZONE_TABLE,1}})
    core.add(&w.zone_poses,target,anim.Hit_Zone_Pose{placed_bits=1})
    test_world_settle(&w)
    core.hierarchy_settle(&w.hierarchy,core.read(&w.parents),&w.entities)
    NOW :: u64(100)
    problems:core.Problems
    client:wire.Host
    desc:=session.host.desc
    desc.channels=multiplayer.JOURNAL_CHANNELS
    desc.mode,desc.network=.Client,transport.sim_transport(&network,1)
    if !testing.expect_value(t,wire.host_init(&client,desc),wire.Error.None) {return}
    defer wire.host_destroy(&client)
    for i in 0..<2 {network.endpoints[i].line.conditions={latency=0.075}}
    testing.expect_value(t,wire.host_connect(&client,transport.address_memory(0)),wire.Error.None)
    // The shooter submits the nine-tick view delay with its input for tick 100.
    for tick in 1..=int(NOW) {
        now:=f64(tick)/RATE
        network.now=now
        wire.host_update(&session.host,now)
        wire.host_update(&client,now)
        multiplayer.net_test_poll(&session,test_world_ref(&w),&app,&w.inputs)
        wire.host_poll(&client)
        w.time={tick=u64(tick),dt=1.0/RATE}
        multiplayer.net_tick_head(test_world_ref(&w),&app,&session,&w.inputs,nil,nil,&problems)
        if tick==94 {
            packet:=multiplayer.Input_Packet{has_view=true,view_behind=0.150*RATE}
            testing.expect_value(t,wire.input_submit(&client,u32(NOW),&packet),wire.Error.None)
        }
        wire.host_publish(&client,u32(tick+6))
        wire.host_publish(&session.host,u32(tick))
        wire.host_update(&client,now)
        wire.host_update(&session.host,now)
    }
    connection:multiplayer.Connection
    for entry in w.inputs.entries {if entry.connection!=0 {connection=entry.connection}}
    viewed,known:=multiplayer.rewind_tick(core.ref(&w.inputs),connection,w.time)
    if !testing.expectf(t,known && viewed==91,"connection %v, viewed %v",connection,viewed) {return}
    at :: proc(tick:u64) -> [3]f32 {return {f32(tick-90)*10.0/RATE,1,-10}}
    for tick in u64(90)..=NOW {
        time:=core.Time{tick=tick,dt=1.0/RATE}
        core.edit(&w.locals,deck).position.x=f32(tick-90)*6/RATE
        if tick==96 {core.jump(&w.jumps,deck,{{0.1,0,0},1,1})}
        multiplayer.rewind_mark(core.ref(&session),time,core.ref(&w.jumps),core.read(&w.marked),
            core.ref(&w.hierarchy),&rewinds,context.allocator,&problems)
        core.transforms_propagate(core.read(&w.locals),core.ref(&w.hierarchy),&w.worlds,
            &w.propagation,&w.jumps,{phase=.Fixed})
        test_world_settle(&w)
        multiplayer.rewind_record(time,core.read(&w.worlds),&rewinds)
        world,_:=core.get(&w.worlds,target)
        offset:=[3]f32{f32(tick-90)*4/RATE,1,0}
        core.edit(&w.zone_poses,target).placed[0]={world.position+offset,1}
        rewind.zone_history_record(core.ref(&session),time,core.read(&w.zone_poses),
            core.ref(&rewinds),{&set},&history,context.allocator,&problems,
            core.read(&w.marked),core.read(&w.parents))
    }
    position,_,recorded:=multiplayer.rewind_pose(&rewinds,target,95.5)
    testing.expect(t,recorded && position=={0.5,0,-10})
    after,marked:=rewind.zones_at(&history,target,96)
    testing.expect(t,marked && after.jumped)
    // Its collider is where it is now.
    collision:=phys.COLLISION_SETTINGS_DEFAULT
    body,_:=phys.owned_body_create(&physics,{1,target,0},at(NOW),1)
    phys.owned_shape_create(&physics,&collision,body,{collider=phys.collider_capsule(0.3,0.6),rotation=1})
    rw:=Rewind_World{
        marked=core.read(&w.marked),physics=core.ref(&physics),zone_sets=core.read(&w.zone_sets),
        zone_poses=core.read(&w.zone_poses),zones={&set},history=core.ref(&history),
    }
    Case :: struct {aimed_at:u64,judged:f64,hits:bool}
    for c in ([]Case{{91,viewed,true},{NOW,viewed,false},{NOW,f64(NOW),true},{91,f64(NOW),false}}) {
        shot:=ab.Ability_Shot{user=shooter,aim=shooter,origin={at(c.aimed_at).x,1,0},direction={0,0,-1},range=50}
        hit:=shot_rewind(&rw,&shot,c.judged)
        testing.expectf(t,(hit.entity==target)==c.hits,"aimed at tick %d, judged at %v: %v",c.aimed_at,c.judged,hit)
        if c.hits {testing.expectf(t,hit.zone==0 && abs(hit.point.z+9.7)<1e-3,"%v: at the front of its zone: %v",c,hit)}
    }
    // Zones placed by definitions that loaded again since are of no shape the ray may test.
    aimed:=ab.Ability_Shot{user=shooter,aim=shooter,origin={at(91).x,1,0},direction={0,0,-1},range=50}
    set.generation+=1
    testing.expect(t,shot_rewind(&rw,&aimed,viewed).entity!=target,"the records loaded again")
    core.edit(&w.zone_poses,target).generation=set.generation
    testing.expect(t,shot_rewind(&rw,&aimed,viewed).entity!=target,"its zones were placed again since")
    set.generation-=1
    core.edit(&w.zone_poses,target).generation=set.generation
    testing.expect(t,shot_rewind(&rw,&aimed,viewed).entity==target)
    before,kept:=rewind.zones_at(&history,target,95.5)
    testing.expect(t,kept && abs(before.placed[0].position.x-at(95).x)<1e-5)
    // Between two ticks it is between their places.
    zones_now,found:=rewind.zones_at(&history,target,97.5)
    testing.expect(t,found && abs(zones_now.placed[0].position.x-at(97).x-5.0/RATE)<1e-4)
    testing.expect_value(t,problems.count,0)
}

// Without zones nothing is recorded or allocated, and without pellets nothing is judged.
@(test)
without_zones_or_pellets_lag_compensation_does_nothing :: proc(t:^testing.T) {
    w:Rewind_Test_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    history:rewind.Zone_History
    problems:core.Problems
    saved:=context
    context.allocator,context.temp_allocator=runtime.nil_allocator(),runtime.nil_allocator()
    rewind.zone_history_record({},{tick=5,dt=1.0/RATE},core.read(&w.zone_poses),{},{},&history,context.allocator,&problems,core.read(&w.marked),core.read(&w.parents))
    shots:ab.Ability_Shots
    abilities_rewind(&shots,{marked=core.read(&w.marked),history=core.ref(&history)})
    context=saved
    testing.expect(t,history.frames==nil && problems.count==0)
}

// The zones of a rig that hangs from the entity with Rewind are judged where they were, and the hit
// is of that entity: neither its collider nor that of the rig, where they are now, stops the shot.
@(test)
a_shot_at_the_rig_of_a_modular_character_hits_its_root :: proc(t:^testing.T) {
    w:Rewind_Test_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    physics:phys.Physics_State
    if !testing.expect(t,phys.test_state_make(&physics)) {return}
    defer phys.physics_state_free(&physics)
    session:=multiplayer.Net_Session{mode=.Server,host_ready=true}
    session.host.history,session.desc.rewind_entities=8,2
    rewinds:multiplayer.Rewind_History
    defer multiplayer.rewind_history_free(&rewinds)
    history:rewind.Zone_History
    defer rewind.zone_history_free(&history)
    zones:[1]anim.Hit_Zones
    zones[0].zones[0]={shape=.Sphere,size={0.3,0,0}}
    rows:=[1]core.Record_Row{{table=ZONE_TABLE,row=1}}
    index:=[1]u32{0}
    set:=core.Record_Set{size=size_of(anim.Hit_Zones),rows=rows[:],index=index[:],values=mem.slice_to_bytes(zones[:])}
    root,rig:=core.create(&w.entities),core.create(&w.entities)
    core.add(&w.parents,rig,core.Parent{entity=root})
    core.add(&w.marked,root,multiplayer.Rewind{})
    core.add(&w.worlds,root,core.World_Transform{transform={rotation=1,scale=1}})
    core.add(&w.zone_sets,rig,anim.Hit_Zone_Set{zones={ZONE_TABLE,1}})
    core.add(&w.zone_poses,rig,anim.Hit_Zone_Pose{placed_bits=1})
    test_world_settle(&w)
    problems:core.Problems
    for tick in u64(1)..=4 {
        time:=core.Time{tick=tick,dt=1.0/RATE}
        multiplayer.rewind_mark(core.ref(&session),time,core.ref(&w.jumps),core.read(&w.marked),{},&rewinds,context.allocator,&problems)
        multiplayer.rewind_record(time,core.read(&w.worlds),&rewinds)
        core.edit(&w.zone_poses,rig).placed[0]={{f32(tick),0,-10},1}
        rewind.zone_history_record(core.ref(&session),time,core.read(&w.zone_poses),core.ref(&rewinds),
            {&set},&history,context.allocator,&problems,core.read(&w.marked),core.read(&w.parents))
    }
    collision:=phys.COLLISION_SETTINGS_DEFAULT
    for e,i in ([2]core.Entity{root,rig}) {
        body,_:=phys.owned_body_create(&physics,{phys.Body_Owner(i+1),e,0},{4,0,-10},1)
        phys.owned_shape_create(&physics,&collision,body,{collider=phys.collider_capsule(0.4,0.6),rotation=1})
    }
    rw:=Rewind_World{
        marked=core.read(&w.marked),physics=core.ref(&physics),zone_sets=core.read(&w.zone_sets),
        zone_poses=core.read(&w.zone_poses),zones={&set},history=core.ref(&history),rewinds=core.ref(&rewinds),
    }
    for c in ([]struct{x:f32,tick:f64,hits:bool}{{1,1,true},{1.5,1.5,true},{4,1,false},{4,4,true}}) {
        shot:=ab.Ability_Shot{origin={c.x,0,0},direction={0,0,-1},range=50}
        hit:=shot_rewind(&rw,&shot,c.tick)
        testing.expectf(t,hit.entity==(root if c.hits else core.NONE),"at %v, judged at %v: %v",c.x,c.tick,hit)
        if c.hits {testing.expectf(t,hit.zone==0 && abs(hit.distance-9.7)<1e-3,"%v: %v",c,hit)}
    }
    testing.expect_value(t,problems.count,0)
}
