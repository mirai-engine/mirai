package physics

import "core:math"
import "core:math/linalg"
import "core:strings"
import "core:testing"
import "mirai:core"
import scene "mirai:engine/scene"
import "mirai:std/base"
import "mirai:std/spatial"
import mm "mirai:std/math"
import sim "plugins:physics/runtime/sim"

@(test)
a_teleport_is_a_jump_by_what_takes_the_body_from_where_it_was :: proc(t:^testing.T) {
    f:=new(Physics_Test)
    defer free(f)
    if !physics_test_init(t,f) {return}
    defer physics_test_destroy(f)
    jumps:core.Jumps
    defer delete(jumps.queue.items)
    box:=physics_test_box(f,{1,2,3},{0.5,0.5,0.5},RIGID_BODY_DYNAMIC)
    physics_test_step(f,0)

    physics_test_place(f,box,{10,2,-4},mm.quat_axis_angle({0,1,0},math.PI/2))
    physics_test_settle(f)
    physics_places(&f.body_places,&f.requests,core.ref(&f.state),core.read(&f.rigids),core.read(&f.characters))
    physics_step(
        &f.state,core.ref(&f.settings),&f.requests,&f.events,&f.meshes,&f.app,{},
        core.read(&f.rigids),core.read(&f.colliders),core.read(&f.characters),&f.moves,
        &f.joints,core.read(&f.statics),core.read(&f.parents),core.read(&f.names),
        &f.transforms,&f.bodies,core.read(&f.replicas),&f.character_states,&f.joint_states,{},nil,{},{},nil,&jumps,&f.problems,{},{},{},{},{},core.ref(&f.hierarchy),{},{},{},{},nil,nil,
    )
    physics_test_settle(f)
    testing.expect_value(t,f.state.stats.teleports,u64(1))
    if !testing.expect_value(t,len(jumps.queue.items),1) {return}
    jumped:=jumps.queue.items[0]
    testing.expect(t,jumped.entity==box)
    // Where the body was is taken to where it was put, turned as it was turned.
    testing.expect(t,linalg.length(mm.transform_point(jumped.by,{1,2,3})-[3]f32{10,2,-4})<1e-4)
    testing.expect(t,linalg.length(mm.quat_rotate(jumped.by.rotation,[3]f32{0,0,1})-[3]f32{1,0,0})<1e-4)
    testing.expect(t,linalg.length(physics_test_pose(f,box).position-[3]f32{10,2,-4})<1e-4)

    // Who steps the simulation by hand, without jumps, is asked for none.
    physics_test_place(f,box,{0,2,0})
    physics_test_step(f,0)
    testing.expect_value(t,len(jumps.queue.items),1)
    testing.expect_value(t,f.state.stats.teleports,u64(2))
}

// A place at rest stops the body it puts; one that is not keeps its velocity,
// turned as the place turns the way it was going.
@(test)
a_place_at_rest_stops_the_body :: proc(t:^testing.T) {
    f:=new(Physics_Test)
    defer free(f)
    if !physics_test_init(t,f) {return}
    defer physics_test_destroy(f)
    box:=physics_test_box(f,{1,2,3},{0.5,0.5,0.5},RIGID_BODY_DYNAMIC)
    physics_test_step(f,0)
    body:=link_find(&f.state,box).body
    quarter:=mm.quat_axis_angle({0,1,0},math.PI/2)
    cases:=[]struct{at_rest:bool,turn:mm.Quat,velocity,spin:[3]f32}{
        {false,0,{5,0,0},{0,0,2}},{true,0,{},{}},{false,quarter,{0,0,-5},{2,0,0}},{true,quarter,{},{}},
    }
    for c,i in cases {
        set_velocity(&f.requests,box,{5,0,0},{0,0,2})
        physics_test_step(f,0)
        physics_test_place(f,box,{f32(i),2,0},at_rest=c.at_rest,turn=c.turn)
        physics_test_step(f,0)
        testing.expectf(t,linalg.length(sim.body_linear_velocity(&f.state.world,body)-c.velocity)<1e-4,"case %v goes at %v",i,sim.body_linear_velocity(&f.state.world,body))
        testing.expectf(t,linalg.length(sim.body_angular_velocity(&f.state.world,body)-c.spin)<1e-4,"case %v spins at %v",i,sim.body_angular_velocity(&f.state.world,body))
        testing.expect(t,linalg.length(physics_test_pose(f,box).position-[3]f32{f32(i),2,0})<1e-4)
    }
}

@(test)
a_place_at_rest_cancels_launch_requests_while_waiting_and_on_the_first_ready_step :: proc(t:^testing.T) {
    for reset in 0..=2 {
        f:=new(Physics_Test)
        defer free(f)
        if !physics_test_init(t,f) {return}
        defer physics_test_destroy(f)
        f.settings.shapes=2*BODIES_PER_TICK+1
        for i in 0..<2*BODIES_PER_TICK {physics_test_box(f,{f32(i)*3,-5,0},{1,0.1,1})}
        box:=physics_test_box(f,{},{0.5,0.5,0.5},RIGID_BODY_DYNAMIC)
        core.add(&f.instances,box,scene.Prefab_Instance{})
        physics_test_settle(f)
        set_velocity(&f.requests,box,{5,0,0},{0,0,2})
        apply_impulse(&f.requests,box,{2,0,0})
        apply_force(&f.requests,box,{120,0,0})
        apply_torque(&f.requests,box,{0,10,0})
        target:=[3]f32{4,2,1}
        for tick in 0..=2 {
            if tick==reset {physics_test_place(f,box,target,at_rest=true)}
            physics_test_step(f)
            testing.expect_value(t,len(f.state.deferred),tick<reset?4:0)
            if tick>=reset {testing.expect_value(t,physics_test_pose(f,box).position,target)}
        }
        l:=link_find(&f.state,box)
        if !testing.expect(t,l!=nil && l.kind==.Body) {return}
        testing.expect_value(t,sim.body_position(&f.state.world,l.body),target)
        testing.expect_value(t,sim.body_linear_velocity(&f.state.world,l.body),[3]f32{})
        testing.expect_value(t,sim.body_angular_velocity(&f.state.world,l.body),[3]f32{})
        testing.expect_value(t,f.problems.count,0)
    }
}

// A body that passes to another parent where it is (a section that it left
// gives it to the next) stays where the simulation has it: no teleport and
// no write of another function.
@(test)
a_body_that_changes_parent_where_it_is_is_no_teleport :: proc(t:^testing.T) {
    f:=new(Physics_Test)
    defer free(f)
    if !physics_test_init(t,f) {return}
    defer physics_test_destroy(f)
    box:=physics_test_box(f,{5,0,0},{0.5,0.5,0.5},RIGID_BODY_DYNAMIC)
    physics_test_step(f)
    section:=core.create(&f.entities)
    core.add(&f.transforms,section,core.Transform{{10,0,0},1,{1,1,1}})
    core.add(&f.parents,box,core.Parent{entity=section})
    core.edit(&f.transforms,box).position-={10,0,0}
    physics_test_step(f)
    physics_test_step(f)
    testing.expect_value(t,f.state.stats.teleports,u64(0))
    world,_:=core.world_of(&f.transforms,&f.parents,box)
    testing.expect(t,abs(world.position.x-5)<1e-3,"it stays where it was")
}

// Who hangs a body from another parent where it is and asks for its place leaves its Transform to
// the physics. After a rollback every row reads as written, and that Transform is still no write of
// another function: the simulation is that of a world that did not go back.
@(test)
a_body_placed_under_another_parent_goes_the_same_after_a_rollback :: proc(t:^testing.T) {
    for character in ([2]bool{false,true}) {
        hashes:[2]u64
        for &hash,back in hashes {
            f:=new(Physics_Test)
            defer free(f)
            if !physics_test_init(t,f) {return}
            defer physics_test_destroy(f)
            e:=physics_test_box(f,{5,0,0},{0.5,0.5,0.5},character?nil:RIGID_BODY_DYNAMIC)
            if character {
                core.add(&f.colliders,e,collider_character())
                core.add(&f.characters,e,character_default())
            }
            section:=core.create(&f.entities)
            core.add(&f.transforms,section,core.Transform{{10,0,0},1,{1,1,1}})
            physics_test_step(f)
            if back==1 {
                saved:=new(Physics_State)
                defer {physics_state_free(saved);free(saved)}
                testing.expect(t,physics_state_copy(saved,&f.state) && physics_state_copy(&f.state,saved))
            }
            at,_:=core.world_of(&f.transforms,&f.parents,e)
            core.add(&f.parents,e,core.Parent{entity=section})
            physics_test_place(f,e,at.position,at.rotation)
            physics_test_step(f)
            testing.expect_value(t,f.state.stats.teleports,u64(1))
            world,_:=core.world_of(&f.transforms,&f.parents,e)
            testing.expect(t,abs(world.position.x-5)<1e-3,"it stays where it was")
            hash=sim.world_hash(&f.state.world)
        }
        testing.expectf(t,hashes[0]==hashes[1],"character %v: the simulations differ",character)
    }
}

// While it plays, a write that only turns a Character is not taken, and the
// problem says how to turn it; one that puts it elsewhere is a teleport.
@(test)
a_write_that_only_turns_a_character_is_a_problem_that_says_how :: proc(t:^testing.T) {
    f:=new(Physics_Test)
    defer free(f)
    if !physics_test_init(t,f) {return}
    defer physics_test_destroy(f)
    e:=core.create(&f.entities)
    core.add(&f.transforms,e,core.Transform{{0,1,0},1,{1,1,1}})
    core.add(&f.colliders,e,collider_character())
    core.add(&f.characters,e,character_default())
    physics_test_step(f)
    physics_test_step(f)
    turned:=mm.quat_axis_angle({0,1,0},math.PI/2)
    core.edit(&f.transforms,e).rotation=turned
    physics_test_step(f)
    reported:=false
    for &p in f.problems.entries[:f.problems.count] {
        if base.text_get(p.code[:])=="physics.character_turn" && p.entity==e {reported=strings.contains(base.text_get(p.text[:]),"core.place")}
    }
    testing.expect(t,reported,"the turn that is not taken is reported, with what to do")
    testing.expect(t,abs(linalg.dot(quaternion_vector(physics_test_pose(f,e).rotation),quaternion_vector(turned)))<0.999,"the rotation stays that of the simulation")
}

@(private="file")
quaternion_vector :: proc(q:mm.Quat) -> [4]f32 {return {real(q),imag(q),jmag(q),kmag(q)}}

// A Transform or a request that is not finite is a problem of its entity, and the body stays where it was.
@(test)
values_that_are_not_finite_leave_a_body_where_it_was_with_a_problem :: proc(t:^testing.T) {
    f:=new(Physics_Test)
    defer free(f)
    if !physics_test_init(t,f) {return}
    defer physics_test_destroy(f)
    e:=physics_test_box(f,{0,2,0},{0.5,0.5,0.5},RIGID_BODY_DYNAMIC)
    physics_test_step(f)
    l:=link_find(&f.state,e)
    if !testing.expect(t,l!=nil && l.kind==.Body) {return}
    was:=sim.body_position(&f.state.world,l.body)
    core.edit(&f.transforms,e).position={math.nan_f32(),2,0}
    physics_test_step(f)
    testing.expect(t,core.problem_find(&f.problems,e,"physics.transform")!=nil)
    testing.expect_value(t,sim.body_position(&f.state.world,l.body),was)
    set_velocity(&f.requests,e,{1,0,0})
    physics_test_place(f,e,{0,math.inf_f32(1),0},at_rest=true)
    apply_impulse(&f.requests,e,{math.nan_f32(),0,0})
    physics_test_step(f)
    testing.expect(t,core.problem_find(&f.problems,e,"physics.place")!=nil)
    testing.expect(t,sim.body_linear_velocity(&f.state.world,l.body).x>0)
    testing.expect(t,core.problem_find(&f.problems,e,"physics.request_value")!=nil)
    testing.expect(t,sim.finite(sim.body_position(&f.state.world,l.body),sim.body_linear_velocity(&f.state.world,l.body)))
    for &tree in f.state.world.trees {testing.expect(t,spatial.dynamic_tree_validate(&tree))}
}

@(private)
physics_test_place :: proc(f:^Physics_Test,e:core.Entity,position:[3]f32,rotation:mm.Quat=1,at_rest:=false,turn:mm.Quat=0) {
    core.place({&f.transforms,core.read(&f.parents),&f.body_places,nil},e,position,rotation,at_rest=at_rest,turn=turn)
}
