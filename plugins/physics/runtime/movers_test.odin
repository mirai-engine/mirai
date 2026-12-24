package physics

import "core:math/linalg"
import "core:testing"
import "mirai:core"
import scene "mirai:engine/scene"
import volume "mirai:engine/volume"
import mm "mirai:std/math"
import sim "plugins:physics/runtime/sim"

@(private)
@(test_world)
Mover_World :: struct {
    using world:Test_World,
    using physics:Test_Physics,
    movers:core.Table(scene.Mover),
    states:core.Table(scene.Mover_State),
    targets:core.Table(scene.Mover_Target),
    bindings:core.Table(scene.Signals),
    remotes:core.Table(core.Remote),
    signals:scene.Signal_Requests,
    places:core.Places,
    jumps:core.Jumps,
    delivered:scene.Signal_Events,
    uses:scene.Interaction_Events,
    time:core.Time,
}

@(private)
mover_tick :: proc(w:^Mover_World,h:^Test_Physics_Host) {
    w.time.dt,w.time.playing=1.0/60,true
    test_world_settle(w)
    tables:=scene.Mover_Tables{core.read(&w.movers),&w.states,core.read(&w.bindings),&w.signals,&h.problems}
    clear(&w.delivered.items)
    scene.signals_dispatch(&w.signals,&w.delivered,tables.bindings,core.ref(&w.uses),
                           core.ref(&w.entities),core.read(&w.remotes),&h.problems)
    scene.mover_commands(tables,core.ref(&w.delivered),core.read(&w.transforms),w.time)
    test_world_settle(w)
    placer:=core.Placer{&w.transforms,core.read(&w.parents),&w.places,&w.jumps}
    scene.mover_step(tables,&w.targets,placer,core.read(&w.remotes),core.read(&w.replicas),w.time)
    test_world_settle(w)
    physics_places(&w.places,&w.requests,core.ref(&w.state),core.read(&w.rigids),core.read(&w.characters))
    physics_movers(&w.state,core.read(&w.targets),core.read(&w.states),core.read(&w.colliders),
                   core.read(&w.rigids),&w.transforms,core.read(&w.parents),&h.problems)
    test_world_settle(w)
    clear(&w.events.overlap_begin.items)
    clear(&w.events.overlap_end.items)
    test_step(&w.physics,h,w.time.dt,w.time.resimulating)
    test_world_settle(w)
    physics_signals(core.ref(&w.events),tables.bindings,&w.signals,core.read(&w.remotes))
    core.time_advance(&w.time)
}

@(private)
mover_box :: proc(w:^Mover_World,position,half:[3]f32,body:Rigid_Body) -> core.Entity {
    e:=core.create(&w.entities)
    core.add(&w.transforms,e,core.Transform{position,1,1})
    core.add(&w.rigids,e,body)
    core.add(&w.colliders,e,collider_box(half))
    return e
}

@(test)
a_moving_static_collider_reports_the_missing_body_once :: proc(t:^testing.T) {
    w:=new(Mover_World)
    defer free(w)
    if !test_world_init(t,w) {return}
    defer test_world_destroy(w)
    h:=new(Test_Physics_Host)
    defer free(h)
    defer test_host_destroy(h)
    w.settings={bodies=16,shapes=16,contacts=64,characters=2}
    deck:=core.create(&w.entities)
    core.add(&w.transforms,deck,core.TRANSFORM_IDENTITY)
    core.add(&w.colliders,deck,collider_box({4,0.25,4}))
    m:=scene.MOVER_DEFAULT
    m.points[0].position.x=2
    core.add(&w.movers,deck,m)
    mover_tick(w,h)
    testing.expect_value(t,h.problems.count,0)
    scene.signal(&w.signals,deck,.Activate)
    for _ in 0..<5 {mover_tick(w,h)}
    problem:=core.problem_find(&h.problems,deck,"physics.mover_body")
    testing.expect(t,problem!=nil && problem.count==1)
}

@(test)
a_mover_translates_and_rotates_its_rider_with_less_than_a_centimeter_of_drift :: proc(t:^testing.T) {
    w:=new(Mover_World)
    defer free(w)
    if !test_world_init(t,w) {return}
    defer test_world_destroy(w)
    h:=new(Test_Physics_Host)
    defer free(h)
    defer test_host_destroy(h)
    h.gravity={0,-9.81,0}
    w.settings={bodies=16,shapes=16,contacts=64,characters=2}
    deck:=mover_box(w,{0,1,0},{4,0.25,4},RIGID_BODY_KINEMATIC)
    m:=scene.MOVER_DEFAULT
    m.auto_start,m.duration,m.start_delay=true,3,0.5
    m.points[0]={position={4.5,0,1.5},rotation_axis={0,1,0},rotation_angle_deg=135}
    core.add(&w.movers,deck,m)
    rider:=core.create(&w.entities)
    core.add(&w.transforms,rider,core.Transform{{2,1.25,1},1,1})
    core.add(&w.colliders,rider,collider_character())
    core.add(&w.characters,rider,character_default())
    relative :: proc(w:^Mover_World,deck,rider:core.Entity) -> [3]f32 {
        floor,_:=core.get(&w.transforms,deck)
        feet,_:=core.get(&w.transforms,rider)
        return mm.quat_rotate(conj(floor.rotation),feet.position-floor.position)
    }
    for _ in 0..<31 {mover_tick(w,h)}
    local:=relative(w,deck,rider)
    worst:f32
    for _ in 0..<180+30 { // include settling back to rest
        mover_tick(w,h)
        state,_:=core.get(&w.character_states,rider)
        if !testing.expect(t,state.standing) {return}
        worst=max(worst,linalg.length(relative(w,deck,rider)-local))
    }
    pose,_:=core.get(&w.transforms,deck)
    testing.expect(t,linalg.length(pose.position-[3]f32{4.5,1,1.5})<0.001)
    testing.expect(t,abs(pose.rotation.y)>0.92)
    testing.expectf(t,worst<0.01,"worst drift %v m",worst)
    testing.expect_value(t,w.state.stats.teleports,u64(0))
    testing.expect_value(t,h.problems.count,0)
}

@(test)
a_mover_takes_a_dynamic_body_pushes_a_box_and_releases_it_at_rest :: proc(t:^testing.T) {
    w:=new(Mover_World)
    defer free(w)
    if !test_world_init(t,w) {return}
    defer test_world_destroy(w)
    h:=new(Test_Physics_Host)
    defer free(h)
    defer test_host_destroy(h)
    w.settings={bodies=16,shapes=16,contacts=64,characters=2}
    door:=mover_box(w,{},{0.5,2,2},RIGID_BODY_DYNAMIC)
    box:=mover_box(w,{1.1,0,0},{0.5,0.5,0.5},RIGID_BODY_DYNAMIC)
    m:=scene.MOVER_DEFAULT
    m.duration,m.auto_start,m.on_deactivate=0.5,true,.Pause
    m.points[0].position.x=1
    core.add(&w.movers,door,m)
    for _ in 0..<11 {mover_tick(w,h)}
    body:=body_of(core.ref(&w.state),door)
    world:=&w.state.world
    testing.expect(t,sim.body_own_type(world,body)==.Dynamic && sim.body_type(world,body)==.Kinematic)
    scene.signal(&w.signals,door,.Deactivate)
    for _ in 0..<8 {mover_tick(w,h)}
    testing.expect(t,abs(sim.body_position(world,body).x-1.0/3)<0.001)
    testing.expect_value(t,sim.body_type(world,body),Body_Type.Kinematic)
    scene.signal(&w.signals,door,.Activate)
    for _ in 0..<21 {mover_tick(w,h)}
    testing.expect(t,abs(sim.body_position(world,body).x-1)<0.001)
    testing.expect_value(t,sim.body_type(world,body),Body_Type.Dynamic)
    testing.expect_value(t,sim.body_linear_velocity(world,body),[3]f32{})
    testing.expect(t,sim.body_position(world,body_of(core.ref(&w.state),box)).x>1.9)
    scene.signal(&w.signals,door,.Reset)
    mover_tick(w,h)
    testing.expect(t,sim.body_position(world,body)=={} && sim.body_type(world,body)==.Dynamic)
    scene.signal(&w.signals,door,.Activate)
    mover_tick(w,h)
    testing.expect_value(t,sim.body_type(world,body),Body_Type.Kinematic)
    core.remove(&w.movers,door)
    mover_tick(w,h)
    testing.expect_value(t,sim.body_type(world,body),Body_Type.Dynamic)
    testing.expect_value(t,h.problems.count,0)
}

@(test)
a_volume_sends_entry_and_exit_signals_from_the_overlapping_collider :: proc(t:^testing.T) {
    w:=new(Mover_World)
    defer free(w)
    if !test_world_init(t,w) {return}
    defer test_world_destroy(w)
    h:=new(Test_Physics_Host)
    defer free(h)
    defer test_host_destroy(h)
    w.settings={bodies=16,shapes=16,contacts=64,characters=2}
    trigger:=core.create(&w.entities)
    core.add(&w.transforms,trigger,core.TRANSFORM_IDENTITY)
    core.add(&w.volumes,trigger,volume.box({1,1,1}))
    target:=core.create(&w.entities)
    core.add(&w.bindings,trigger,scene.Signals{outputs={
        0={event=.On_Entered,target=target,action=.Activate},
        1={event=.On_Exited,target=target,action=.Deactivate},
    }})
    actor:=mover_box(w,{-3,0,0},{0.25,0.25,0.25},RIGID_BODY_DYNAMIC)
    set_velocity(&w.requests,actor,{6,0,0})
    count:=0
    for _ in 0..<60 {
        mover_tick(w,h)
        for item in w.delivered.items {
            testing.expect(t,item.target==target && item.source==trigger)
            testing.expect(t,item.action==(count==0?scene.Signal_Action.Activate:.Deactivate))
            count+=1
        }
    }
    testing.expect_value(t,count,2)
    testing.expect_value(t,h.problems.count,0)
}

// A deck frozen on its way stays there past the end of its Mover, and thawed goes to where that ended.
@(test)
a_frozen_deck_reaches_the_end_of_its_mover_once_it_thaws :: proc(t:^testing.T) {
    w:=new(Mover_World)
    defer free(w)
    if !test_world_init(t,w) {return}
    defer test_world_destroy(w)
    h:=new(Test_Physics_Host)
    defer free(h)
    defer test_host_destroy(h)
    w.settings={bodies=16,shapes=16,contacts=64,characters=2}
    deck:=mover_box(w,{},{1,0.25,1},RIGID_BODY_DYNAMIC)
    m:=scene.MOVER_DEFAULT
    m.auto_start,m.duration=true,1
    m.points[0]={position={3,0,0}}
    core.add(&w.movers,deck,m)
    for _ in 0..<30 {mover_tick(w,h)}
    body_freeze(&w.requests,deck,true)
    mover_tick(w,h)
    held,_:=core.get(&w.transforms,deck)
    for _ in 0..<90 {mover_tick(w,h)}
    now,_:=core.get(&w.transforms,deck)
    testing.expectf(t,now==held && held.position.x>0.5 && held.position.x<2.5,"frozen at %v it went to %v",held.position,now.position)
    body_freeze(&w.requests,deck,false)
    for _ in 0..<30 {mover_tick(w,h)}
    now,_=core.get(&w.transforms,deck)
    body:=body_of(core.ref(&w.state),deck)
    testing.expectf(t,linalg.distance(now.position,[3]f32{3,0,0})<1e-3,"thawed it reached %v",now.position)
    testing.expect(t,sim.body_type(&w.state.world,body)==.Dynamic && sim.body_linear_velocity(&w.state.world,body)=={},"and was let go at rest")
}
