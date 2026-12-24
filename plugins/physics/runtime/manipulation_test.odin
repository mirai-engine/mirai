package physics

import "core:math/linalg"
import "core:testing"
import "mirai:core"
import volume "mirai:engine/volume"
import "mirai:host"
import scene "mirai:engine/scene"
import sim "plugins:physics/runtime/sim"
import mm "mirai:std/math"

@(private)
@(test_world)
Physics_Test_World :: struct {
    using world:Test_World,
    using physics:Test_Physics,
    body_places:core.Places,
    instances:core.Table(scene.Prefab_Instance),
    pending:core.Table(scene.Prefab_Pending),
}

@(private)
Physics_Test :: struct {
    using w:Physics_Test_World,
    using host:Test_Physics_Host,
}

@(private)
physics_test_init :: proc(t:^testing.T,f:^Physics_Test) -> bool {
    if !test_world_init(t,&f.w) {return false}
    f.app.allocator=context.allocator
    f.settings={bodies=32,shapes=32,contacts=128,joints=8,characters=2}
    return true
}

@(private)
physics_test_destroy :: proc(f:^Physics_Test) {
    test_host_destroy(&f.host)
    host.app_content_destroy(&f.app)
    test_world_destroy(&f.w)
}

@(private)
physics_test_settle :: proc(f:^Physics_Test) {test_world_settle(&f.w)}

@(private)
physics_test_step :: proc(f:^Physics_Test,dt:f32=1.0/60) {
    physics_test_settle(f)
    // The logs of a tick, as their readers are handed them.
    e:=&f.events
    clear(&e.contact_begin.items);clear(&e.contact_end.items);clear(&e.overlap_begin.items);clear(&e.overlap_end.items);clear(&e.sleep.items);clear(&e.wake.items);clear(&e.joint_break.items)
    physics_test_run(f,dt)
    physics_test_settle(f)
}

// physics_step alone, on the rows as they are.
@(private)
physics_test_run :: proc(f:^Physics_Test,dt:f32) {
    physics_places(&f.body_places,&f.requests,core.ref(&f.state),core.read(&f.rigids),core.read(&f.characters))
    test_step(&f.physics,&f.host,dt,world=test_world_ref(&f.w))
}

@(private)
physics_test_box :: proc(f:^Physics_Test,position,half:[3]f32,rigid:Maybe(Rigid_Body)=nil) -> core.Entity {
    e:=core.create(&f.entities)
    core.add(&f.transforms,e,core.Transform{position,1,{1,1,1}})
    core.add(&f.colliders,e,collider_box(half))
    if body,has:=rigid.?;has {core.add(&f.rigids,e,body)}
    return e
}

// A Joint of a on an entity of its own, its frame at a place relative to a.
@(private)
physics_test_joint :: proc(f:^Physics_Test,a:core.Entity,at:[3]f32,joint:Joint,rotation:=mm.Quat(1)) -> core.Entity {
    e:=core.create(&f.entities)
    joint:=joint
    joint.a,joint.a_anchor,joint.a_rotation=a,at,rotation
    core.add(&f.joints,e,joint)
    return e
}

@(private)
physics_test_pose :: proc(f:^Physics_Test,e:core.Entity) -> core.Transform {
    pose,_:=core.get(&f.transforms,e)
    return pose
}

@(test)
moving_a_collider_only_wall_pushes_bodies_then_restores_static_motion :: proc(t:^testing.T) {
    f:=new(Physics_Test)
    defer free(f)
    if !physics_test_init(t,f) {return}
    defer physics_test_destroy(f)
    wall:=physics_test_box(f,{0,0,0},{0.5,2,2})
    box:=physics_test_box(f,{1.1,0,0},{0.5,0.5,0.5},RIGID_BODY_DYNAMIC)
    physics_test_step(f,0)
    testing.expect_value(t,manipulation_owner(core.ref(&f.state),wall),wall)
    testing.expect_value(t,body_of(core.ref(&f.state),wall),sim.Body_Handle{})
    for tick in 1..=30 {
        manipulation_target(&f.requests,wall,{f32(tick)/30,0,0})
        physics_test_step(f)
    }
    // The manipulation gave it a body of its own.
    wall_body:=body_of(core.ref(&f.state),wall)
    moved:=physics_test_pose(f,box).position.x
    testing.expect(t,moved>1.9)
    testing.expect_value(t,sim.body_type(&f.state.world,wall_body),Body_Type.Kinematic)
    testing.expect(t,abs(physics_test_pose(f,wall).position.x-1)<0.001)
    for _ in 0..<10 {physics_test_step(f)}
    testing.expect(t,abs(sim.body_position(&f.state.world,wall_body).x-1)<0.001)
    manipulation_target(&f.requests,wall,{1.1,0,0})
    manipulation_end(&f.requests,wall)
    physics_test_step(f)
    testing.expect_value(t,sim.body_type(&f.state.world,wall_body),Body_Type.Static)
    testing.expect(t,abs(physics_test_pose(f,wall).position.x-1.1)<0.001)
    testing.expect(t,!core.has(&f.rigids,wall))
    testing.expect_value(t,f.state.stats.teleports,u64(0))
    testing.expect_value(t,f.problems.count,0)
}

@(test)
followed_dynamic_bodies_restore_mass_gravity_and_copy_their_manipulation_state :: proc(t:^testing.T) {
    f:=new(Physics_Test)
    defer free(f)
    if !physics_test_init(t,f) {return}
    defer physics_test_destroy(f)
    f.gravity={0,-9.81,0}
    rigid:=RIGID_BODY_DYNAMIC
    rigid.mass=5
    box:=physics_test_box(f,{0,3,0},{0.5,0.5,0.5},rigid)
    physics_test_step(f,0)
    body:=body_of(core.ref(&f.state),box)
    manipulation_target(&f.requests,box,{1,3,0},follow=true)
    physics_test_step(f)
    copied:Physics_State
    physics_state_copy(&copied,&f.state)
    defer physics_state_free(&copied)
    held:=held_of(&copied,box)
    testing.expect(t,held!=nil && .Manipulation in held.by && held.pull=={})
    testing.expect_value(t,sim.body_type(&copied.world,body),Body_Type.Kinematic)
    for _ in 0..<10 {physics_test_step(f)}
    testing.expect(t,abs(physics_test_pose(f,box).position.y-3)<0.001)
    manipulation_target(&f.requests,box,{1,3,0},follow=true)
    manipulation_end(&f.requests,box)
    physics_test_step(f)
    actual_rigid,_:=core.get(&f.rigids,box)
    testing.expect_value(t,actual_rigid,rigid)
    testing.expect_value(t,sim.body_type(&f.state.world,body),Body_Type.Dynamic)
    testing.expect_value(t,sim.body_mass(&f.state.world,body),f32(5))
    testing.expect(t,abs(physics_test_pose(f,box).position.x-1)<0.001)
    for _ in 0..<10 {physics_test_step(f)}
    testing.expect(t,physics_test_pose(f,box).position.y<2.9)
}

// A manipulation drags a dynamic body at 20 m/s into what blocks it. The body stays dynamic and a spring of at
// most PULL_WEIGHTS times its weight pulls it: a static wall stops it, and a stack of boxes a hundred times its
// mass is barely pushed. A copy of the world keeps the spring.
@(test)
a_dragged_dynamic_body_collides_and_pushes_with_a_bounded_force :: proc(t:^testing.T) {
    cases:=[]struct{name:string,mass:f32}{{"a static wall",0},{"a stack of 100 kg boxes",100}}
    for c in cases {
        f:=new(Physics_Test)
        defer free(f)
        if !physics_test_init(t,f) {return}
        defer physics_test_destroy(f)
        f.gravity={0,-9.81,0}
        physics_test_box(f,{0,-0.5,0},{20,0.5,20})
        light:=RIGID_BODY_DYNAMIC
        light.mass=1
        box:=physics_test_box(f,{0,0.25,0},{0.25,0.25,0.25},light)
        far:=core.NONE
        if c.mass==0 {
            physics_test_box(f,{2.5,1,0},{0.25,1,2})
        } else {
            heavy:=RIGID_BODY_DYNAMIC
            heavy.mass=c.mass
            for i in 0..<3 {far=physics_test_box(f,{2.5+f32(i)*0.5,0.25,0},{0.25,0.25,0.25},heavy)}
        }
        for _ in 0..<30 {physics_test_step(f)}
        start:=physics_test_pose(f,far).position.x
        body:=body_of(core.ref(&f.state),box)
        for tick in 1..=60 {
            manipulation_target(&f.requests,box,{min(f32(tick)/3,10),0.25,0})
            physics_test_step(f)
        }
        x:=physics_test_pose(f,box).position.x
        testing.expectf(t,x<2.05,"%s: the dragged box went to x=%v",c.name,x)
        testing.expectf(t,sim.body_type(&f.state.world,body)==.Dynamic,"%s: the dragged box is not dynamic",c.name)
        if far!=core.NONE {
            moved:=physics_test_pose(f,far).position.x-start
            testing.expectf(t,moved<0.05,"%s: the far box was pushed %v m",c.name,moved)
        }
        copied:Physics_State
        physics_state_copy(&copied,&f.state)
        defer physics_state_free(&copied)
        held:=held_of(&copied,box)
        testing.expectf(t,held!=nil && sim.joint_valid(&copied.world,held.pull),"%s: the copy lost the spring",c.name)
        testing.expect_value(t,f.problems.count,0)
    }
}

// Let go while it moves, a dragged body keeps its velocity, pulled or held as kinematic (an animated ragdoll
// that goes limp), and nothing is held any more.
@(test)
a_released_body_keeps_its_velocity_and_nothing_is_held :: proc(t:^testing.T) {
    for follow in ([2]bool{false,true}) {
        f:=new(Physics_Test)
        defer free(f)
        if !physics_test_init(t,f) {return}
        defer physics_test_destroy(f)
        e:=physics_test_box(f,{},{0.2,0.2,0.2},RIGID_BODY_DYNAMIC)
        physics_test_step(f,0)
        for tick in 1..=30 {
            manipulation_target(&f.requests,e,{f32(tick)*0.05,0,0},follow=follow)
            physics_test_step(f)
        }
        body:=body_of(core.ref(&f.state),e)
        before:=sim.body_linear_velocity(&f.state.world,body)
        testing.expectf(t,before.x>2.5,"follow %v: it went at %v m/s",follow,before.x)
        manipulation_end(&f.requests,e)
        physics_test_step(f)
        testing.expect_value(t,sim.body_type(&f.state.world,body),sim.Body_Type.Dynamic)
        testing.expectf(t,abs(sim.body_linear_velocity(&f.state.world,body).x-before.x)<0.01,"follow %v: velocity was lost",follow)
        physics_test_step(f)
        testing.expectf(t,len(f.state.held.values)==0 && f.state.world.joint_count==0,"follow %v: %d held and %d joints are left",follow,len(f.state.held.values),f.state.world.joint_count)
    }
}

@(test)
manipulation_resolves_compounds_and_world_rotation_under_a_scaled_parent :: proc(t:^testing.T) {
    f:=new(Physics_Test)
    defer free(f)
    if !physics_test_init(t,f) {return}
    defer physics_test_destroy(f)
    parent:=core.create(&f.entities)
    core.add(&f.transforms,parent,core.Transform{{10,0,0},mm.quat_axis_angle({0,1,0},0.6),{2,3,4}})
    root:=physics_test_box(f,{1,1,1},{0.5,0.5,0.5},RIGID_BODY_STATIC)
    core.add(&f.parents,root,core.Parent{parent,0})
    child:=physics_test_box(f,{1,0,0},{0.2,0.2,0.2})
    core.add(&f.parents,child,core.Parent{root,0})
    physics_test_step(f,0)
    testing.expect_value(t,manipulation_owner(core.ref(&f.state),child),root)
    target:=mm.quat_axis_angle({0,0,1},0.3)
    manipulation_target(&f.requests,root,{11,4,2},target)
    physics_test_step(f,0)
    pose,ok:=core.world_of(&f.transforms,&f.parents,root)
    testing.expect(t,ok)
    wanted:=[3]f32{11,4,2}
    for i in 0..<3 {testing.expect(t,abs(pose.position[i]-wanted[i])<0.001)}
    testing.expect(t,abs(pose.rotation.w-target.w)<0.001)
    manipulation_end(&f.requests,root)
    physics_test_step(f,0)
    testing.expect_value(t,sim.body_type(&f.state.world,body_of(core.ref(&f.state),root)),Body_Type.Static)
    testing.expect(t,!step_world({},&f.app,0))
}

@(test)
large_manipulations_reach_the_target_before_releasing_and_can_return :: proc(t:^testing.T) {
    f:=new(Physics_Test)
    defer free(f)
    if !physics_test_init(t,f) {return}
    defer physics_test_destroy(f)
    wall:=physics_test_box(f,{0,0,0},{0.5,0.5,0.5})
    physics_test_step(f,0)
    rotation:=mm.quat_axis_angle({0,1,0},2)
    manipulation_target(&f.requests,wall,{50,0,0},rotation)
    manipulation_end(&f.requests,wall)
    physics_test_step(f)
    body:=body_of(core.ref(&f.state),wall)
    testing.expect_value(t,sim.body_type(&f.state.world,body),Body_Type.Kinematic)
    testing.expect(t,sim.body_position(&f.state.world,body).x<10)
    for _ in 0..<30 {physics_test_step(f)}
    testing.expect_value(t,sim.body_type(&f.state.world,body),Body_Type.Static)
    testing.expect(t,abs(sim.body_position(&f.state.world,body).x-50)<0.001)
    testing.expect(t,!pose_differs(sim.body_transform(&f.state.world,body),{p={50,0,0},q=rotation}))
    manipulation_target(&f.requests,wall,{0,0,0})
    manipulation_end(&f.requests,wall)
    for _ in 0..<30 {physics_test_step(f)}
    testing.expect_value(t,sim.body_type(&f.state.world,body),Body_Type.Static)
    testing.expect(t,!pose_differs(sim.body_transform(&f.state.world,body),{q=1}))
    testing.expect_value(t,f.state.stats.teleports,u64(0))
}

// A body that stops moving, by turning static or losing its Rigid_Body or all of its physics, leaves its Motion at
// rest and keeps the row, which navigation writes for an entity without a body.
@(test)
a_body_that_stops_moving_leaves_its_motion_at_rest :: proc(t:^testing.T) {
    f:=new(Physics_Test)
    defer free(f)
    if !physics_test_init(t,f) {return}
    defer physics_test_destroy(f)
    f.gravity={0,-9.81,0}
    Stop :: enum {Static,No_Rigid_Body,No_Physics}
    boxes:[Stop]core.Entity
    for &box,stop in boxes {
        box=physics_test_box(f,{f32(stop)*5,5,0},{0.2,0.2,0.2},RIGID_BODY_DYNAMIC)
        apply_angular_impulse(&f.requests,box,{0,0.01,0})
    }
    for _ in 0..<20 {physics_test_step(f)}
    static:=RIGID_BODY_DYNAMIC
    static.type=.Static
    for box,stop in boxes {
        motion,_:=core.get(&f.bodies,box)
        testing.expectf(t,motion.linear.y< -1 && motion.angular!={},"%v: it moves at %v, %v",stop,motion.linear,motion.angular)
        switch stop {
        case .Static: core.add(&f.rigids,box,static)
        case .No_Rigid_Body: core.remove(&f.rigids,box)
        case .No_Physics: core.remove(&f.rigids,box);core.remove(&f.colliders,box)
        }
    }
    physics_test_step(f)
    for box,stop in boxes {
        motion,kept:=core.get(&f.bodies,box)
        testing.expectf(t,kept,"%v: its Motion row is gone",stop)
        testing.expectf(t,motion.linear=={} && motion.angular=={} && !motion.awake,"%v: Motion %v",stop,motion)
    }
}

// The spring of a manipulation takes the force and the stiffness it is asked: too weak it does not lift the
// body, and stiffer it follows closer. Without them it is the default one, and values out of range are reported.
@(test)
a_manipulation_pulls_with_the_force_and_the_stiffness_it_is_asked :: proc(t:^testing.T) {
    run :: proc(t:^testing.T,max_force,hertz:f32) -> (rose,behind:f32,problems:int) {
        f:=new(Physics_Test)
        defer free(f)
        if !physics_test_init(t,f) {return}
        defer physics_test_destroy(f)
        f.gravity={0,-9.81,0}
        physics_test_box(f,{0,-0.5,0},{20,0.5,20})
        rigid:=RIGID_BODY_DYNAMIC
        rigid.mass=10
        box:=physics_test_box(f,{0,0.25,0},{0.25,0.25,0.25},rigid)
        for _ in 0..<10 {physics_test_step(f)}
        for tick in 1..=60 {
            manipulation_target(&f.requests,box,{f32(tick)*0.05,min(0.25+f32(tick)*0.1,2),0},max_force=max_force,hertz=hertz)
            physics_test_step(f)
        }
        at:=physics_test_pose(f,box).position
        return at.y-0.25,3-at.x,f.problems.count
    }
    default_rose,default_behind,_:=run(t,0,0)
    testing.expectf(t,default_rose>1.6,"the default lifts it: %v m",default_rose)
    // Its weight is 98 N.
    weak,_,_:=run(t,60,0)
    testing.expectf(t,weak<0.02,"60 N do not lift 10 kg: %v m",weak)
    same_rose,same_behind,_:=run(t,PULL_WEIGHTS*PULL_GRAVITY*10,PULL_HERTZ)
    testing.expectf(t,abs(same_rose-default_rose)<1e-4 && abs(same_behind-default_behind)<1e-4,"the default values asked for: %v and %v, not %v and %v",same_rose,same_behind,default_rose,default_behind)
    _,soft,_:=run(t,0,3)
    _,stiff,_:=run(t,0,20)
    testing.expectf(t,stiff<0.6*default_behind && default_behind<0.6*soft,"behind by %v m at 20 Hz, %v by default and %v at 3 Hz",stiff,default_behind,soft)
    nan:=f32(0)
    nan/=nan
    for bad in ([4][2]f32{{-1,0},{0,-1},{nan,0},{0,nan}}) {
        rose,_,problems:=run(t,bad.x,bad.y)
        testing.expectf(t,rose<0.02 && problems>0,"%v is refused: it rose %v m with %v problems",bad,rose,problems)
    }
}

// A body with its center of mass out of its middle, in motion.
@(private)
freeze_test_body :: proc(f:^Physics_Test,position:[3]f32) -> core.Entity {
    rigid:=RIGID_BODY_DYNAMIC
    rigid.mass=2
    e:=physics_test_box(f,position,{0.2,0.4,0.3},rigid)
    physics_test_settle(f)
    core.edit(&f.colliders,e).center={0.5,0,0}
    return e
}

// Frozen, a body stays where it is, kinematic, whatever pushes it; thawed, it goes on as one that had its
// velocity and took at once all it was given meanwhile. A set_velocity replaces what it kept. Restored from a
// copy taken while it was frozen, it goes on the same.
@(test)
a_frozen_body_goes_on_with_its_velocity_and_the_impulses_it_took :: proc(t:^testing.T) {
    for replaced in ([2]bool{false,true}) {
        f:=new(Physics_Test)
        defer free(f)
        if !physics_test_init(t,f) {return}
        defer physics_test_destroy(f)
        w:=&f.state.world
        moving:=[2][3]f32{{1,0,-2},{0,0.5,0.25}}
        frozen,free_one:=freeze_test_body(f,{}),freeze_test_body(f,{20,0,0})
        physics_test_step(f,0)
        a,b:=body_of(core.ref(&f.state),frozen),body_of(core.ref(&f.state),free_one)
        push :: proc(f:^Physics_Test,e:core.Entity,origin:[3]f32,replaced:bool) {
            apply_impulse(&f.requests,e,{0,3,0},origin+{1,0.2,0.3})
            apply_angular_impulse(&f.requests,e,{0.1,0,0.2})
            if replaced {set_velocity(&f.requests,e,{0,0,4},{0,1,0})}
            apply_impulse(&f.requests,e,{1,0,0})
            // Around its center of mass, 0.5 from its origin, which the sphere leaves out.
            apply_area(&f.requests,volume.sphere(0.3),{position=origin+{0.6,0,0}},2,impulse=true)
            apply_area(&f.requests,volume.sphere(0.3),{position=origin+{0.5,0.1,0}},1.5,{0,0,1},impulse=true,per_mass=true)
        }
        // Asked in the tick of its freeze, a velocity is the one it keeps.
        set_velocity(&f.requests,frozen,moving[0],moving[1])
        body_freeze(&f.requests,frozen,true)
        physics_test_step(f)
        held:=physics_test_pose(f,frozen)
        push(f,frozen,held.position,replaced)
        for tick in 0..<30 {
            apply_force(&f.requests,frozen,{500,0,0})
            if tick%10==0 {body_freeze(&f.requests,frozen,true)}
            physics_test_step(f)
        }
        testing.expect_value(t,physics_test_pose(f,frozen),held)
        testing.expect_value(t,sim.body_type(w,a),Body_Type.Kinematic)
        motion,_:=core.get(&f.bodies,frozen)
        testing.expect(t,motion.linear=={} && motion.angular=={},"it is at rest while it is frozen")
        apart:=physics_test_pose(f,free_one)
        saved:Physics_State
        defer physics_state_free(&saved)
        testing.expect(t,physics_state_copy(&saved,&f.state))
        thawed:[2][2][3]f32
        for &velocity,round in thawed {
            if round==1 {
                testing.expect(t,physics_state_copy(&f.state,&saved))
                core.edit(&f.transforms,frozen)^=held
                core.edit(&f.transforms,free_one)^=apart
            } else {
                set_velocity(&f.requests,free_one,moving[0],moving[1])
                push(f,free_one,{20,0,0},replaced)
            }
            body_freeze(&f.requests,frozen,false)
            physics_test_step(f)
            velocity={sim.body_linear_velocity(w,a),sim.body_angular_velocity(w,a)}
            if round==1 {continue}
            wanted:=[2][3]f32{sim.body_linear_velocity(w,b),sim.body_angular_velocity(w,b)}
            for v,i in velocity {testing.expectf(t,linalg.distance(v,wanted[i])<1e-3,"replaced %v: thawed it goes at %v, and one never frozen at %v",replaced,velocity,wanted)}
            testing.expect(t,sim.body_type(w,a)==.Dynamic && sim.body_mass(w,a)==2 && linalg.length(wanted[0])>1)
        }
        testing.expect_value(t,thawed[1],thawed[0])
        physics_test_step(f)
        testing.expect(t,held_of(&f.state,frozen)==nil && f.problems.count==0,"nothing is held any more")
    }
}

// A freeze goes over what steers a body: a manipulation that pulls or follows, a pose target. They have it
// again once it thaws, and one that let go meanwhile leaves it as it was when it froze.
@(test)
a_freeze_goes_over_what_steers_a_body :: proc(t:^testing.T) {
    Steer :: enum {Pull,Follow,Target,Pull_Let_Go}
    for steer in Steer {
        f:=new(Physics_Test)
        defer free(f)
        if !physics_test_init(t,f) {return}
        defer physics_test_destroy(f)
        e:=physics_test_box(f,{},{0.2,0.2,0.2},RIGID_BODY_DYNAMIC)
        physics_test_step(f,0)
        tick :: proc(f:^Physics_Test,e:core.Entity,steer:Steer,x:f32,steered:=true) {
            switch steer {
            case .Pull,.Pull_Let_Go: if steered {manipulation_target(&f.requests,e,{x,0,0})}
            case .Follow:            manipulation_target(&f.requests,e,{x,0,0},follow=true)
            case .Target:            core.add(&f.replicas,e,core.Pose_Target{follow=true,placed=1,position={x,0,0},rotation=1,scale=1})
            }
            physics_test_settle(f)
            physics_pose_targets(&f.state,core.read(&f.replicas),&f.transforms,core.read(&f.parents),core.read(&f.rigids),core.read(&f.characters))
            physics_test_step(f)
        }
        for i in 1..=20 {tick(f,e,steer,f32(i)*0.05)}
        body:=body_of(core.ref(&f.state),e)
        speed:=sim.body_linear_velocity(&f.state.world,body).x
        body_freeze(&f.requests,e,true)
        tick(f,e,steer,1)
        at:=physics_test_pose(f,e).position
        if steer==.Pull_Let_Go {manipulation_end(&f.requests,e)}
        for i in 1..=20 {tick(f,e,steer,1+f32(i)*0.05,steer!=.Pull_Let_Go)}
        testing.expectf(t,physics_test_pose(f,e).position==at,"%v: frozen at %v it went to %v",steer,at,physics_test_pose(f,e).position)
        testing.expectf(t,f.state.world.joint_count==0,"%v: no spring pulls it",steer)
        body_freeze(&f.requests,e,false)
        if steer==.Pull_Let_Go {
            tick(f,e,steer,0,false)
            now:=sim.body_linear_velocity(&f.state.world,body).x
            testing.expectf(t,speed>2 && abs(now-speed)<0.05,"let go meanwhile, it goes on at %v m/s, not %v",now,speed)
        } else {
            for _ in 0..<60 {tick(f,e,steer,2)}
            testing.expectf(t,abs(physics_test_pose(f,e).position.x-2)<0.01,"%v: thawed it heads for its pose again: %v",steer,physics_test_pose(f,e).position)
        }
        testing.expect_value(t,f.problems.count,0)
    }
}

// core.place moves a frozen body, turns what it goes on with as it would turn its velocity, and at_rest ends it.
@(test)
a_place_moves_a_frozen_body_and_turns_what_it_kept :: proc(t:^testing.T) {
    for at_rest in ([2]bool{false,true}) {
        f:=new(Physics_Test)
        defer free(f)
        if !physics_test_init(t,f) {return}
        defer physics_test_destroy(f)
        rigid:=RIGID_BODY_DYNAMIC
        rigid.mass=2
        e:=physics_test_box(f,{},{0.2,0.2,0.2},rigid)
        physics_test_step(f,0)
        set_velocity(&f.requests,e,{3,0,0})
        body_freeze(&f.requests,e,true)
        physics_test_step(f)
        apply_impulse(&f.requests,e,{0,0,2})
        physics_test_step(f)
        physics_test_place(f,e,{0,5,0},at_rest=at_rest,turn=mm.quat_axis_angle({0,1,0},0.5*mm.PI))
        for _ in 0..<5 {physics_test_step(f)}
        testing.expect_value(t,physics_test_pose(f,e).position,[3]f32{0,5,0})
        body_freeze(&f.requests,e,false)
        physics_test_step(f)
        got:=sim.body_linear_velocity(&f.state.world,body_of(core.ref(&f.state),e))
        wanted:=at_rest?[3]f32{}:[3]f32{1,0,-3}
        testing.expectf(t,linalg.distance(got,wanted)<1e-4,"at rest %v: it goes on at %v, not %v",at_rest,got,wanted)
    }
}
