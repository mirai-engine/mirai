package physics

import "core:math/linalg"
import "core:testing"
import "mirai:core"
import mm "mirai:std/math"
import sim "plugins:physics/runtime/sim"

// The entity of a proxy stands at its center in the frame of the body, with the axes of the body: a step
// writes it there, and what places the entity (a place, a Pose_Target, a kinematic move, still or playing)
// places the body that far behind it. Its Motion.center is the center of mass in the frame of the entity.
@(test)
the_entity_of_a_proxy_stands_at_its_center_and_what_places_it_places_the_body_behind :: proc(t:^testing.T) {
    Ask :: enum {Step,Place,Pose_Target,Pose_Target_Follow,Kinematic_Still,Kinematic_Playing}
    center:=[3]f32{0.5,-0.25,1}
    mass_center:=[3]f32{0.1,0.2,-0.3}
    placed:=mm.Transform{position={1.4,2.3,2.6},rotation=mm.quat_axis_angle(linalg.normalize([3]f32{1,2,0}),0.8),scale={1,1,1}}
    near :: proc(a,b:[3]f32) -> bool {return linalg.length(a-b)<1e-4}
    turned :: proc(a,b:mm.Quat) -> bool {return abs(linalg.dot(a,b))>1-1e-5}
    for ask in Ask {
        given:=placed
        f:=new(Physics_Test)
        defer free(f)
        if !physics_test_init(t,f) {return}
        defer physics_test_destroy(f)
        physics_test_step(f,0)
        kinematic:=ask==.Kinematic_Still || ask==.Kinematic_Playing
        desc:=sim.BODY_DESC_DEFAULT
        desc.type=kinematic?.Kinematic:.Dynamic
        desc.position,desc.rotation=[3]f32{1,2,3},mm.quat_axis_angle({0,1,0},mm.PI*.5)
        desc.gravity_scale,desc.sleep_disabled=0,true
        if !kinematic {desc.linear_velocity,desc.angular_velocity=[3]f32{0.5,0,0},[3]f32{0,0.7,0.2}}
        body:=sim.body_create(&f.state.world,desc)
        shape:=sim.SHAPE_DESC_DEFAULT
        shape.geometry=sim.Box{{0.5,0.5,0.5}}
        sim.shape_create(&f.state.world,body,shape)
        if !kinematic {sim.body_set_mass_properties(&f.state.world,body,2,mass_center,sim.Mat3{1,0,0,0,1,0,0,0,1})}
        // A Rigid_Body locks the Transform, as Destructible_Group does: a place goes through physics.
        e:=core.create(&f.entities)
        core.add(&f.transforms,e,core.TRANSFORM_IDENTITY)
        core.add(&f.rigids,e,kinematic?RIGID_BODY_KINEMATIC:RIGID_BODY_DYNAMIC)
        physics_test_step(f,0)
        if !testing.expect(t,proxy_set(&f.state,e,body,center)) {return}
        switch ask {
        case .Step:
            physics_test_step(f)
        case .Place:
            physics_test_place(f,e,given.position,given.rotation)
            physics_test_step(f,0)
        case .Pose_Target,.Pose_Target_Follow:
            follow:=ask==.Pose_Target_Follow
            if follow {given.rotation=desc.rotation}
            core.add(&f.replicas,e,core.Pose_Target{follow=follow,placed=follow?0:1,rest=true,position=given.position,rotation=given.rotation,scale={1,1,1}})
            physics_test_settle(f)
            physics_pose_targets(&f.state,core.read(&f.replicas),&f.transforms,core.read(&f.parents),core.read(&f.rigids),core.read(&f.characters))
            physics_test_step(f,follow?1.0/60:0)
        case .Kinematic_Still:
            move_kinematic(&f.requests,e,given.position,given.rotation)
            physics_test_step(f,0)
        case .Kinematic_Playing:
            // One tick of a kinematic move integrates its turn to first order: it moves, it does not turn.
            given.rotation=desc.rotation
            move_kinematic(&f.requests,e,given.position,given.rotation)
            physics_test_step(f)
        }
        pose:=sim.body_transform(&f.state.world,body)
        entity:=physics_test_pose(f,e)
        // Wherever the body went, its entity stands at its center.
        testing.expectf(t,near(entity.position,pose.p+mm.quat_rotate(pose.q,center)) && turned(entity.rotation,pose.q),"%v: the entity at %v is not at the center of the body at %v",ask,entity.position,pose.p)
        if ask!=.Step {
            want:=given.position-mm.quat_rotate(given.rotation,center)
            testing.expectf(t,near(pose.p,want) && turned(pose.q,given.rotation),"%v: the body is at %v, not %v behind the entity",ask,pose.p,want)
            testing.expectf(t,near(entity.position,given.position),"%v: the entity is at %v, not where it was placed",ask,entity.position)
        }
        // A playing step writes the Motion of what it moved.
        if ask!=.Step && ask!=.Kinematic_Playing && ask!=.Pose_Target_Follow {continue}
        if motion,has:=core.get(&f.bodies,e);testing.expectf(t,has,"%v: the proxy has a Motion",ask) {
            _,local,_:=sim.body_mass_properties(&f.state.world,body)
            testing.expectf(t,near(motion.center,local-center),"%v: Motion.center %v is not the center of mass %v in the frame of the entity",ask,motion.center,local-center)
        }
    }
}

// The entity of a proxy of a body of one box of half `half` at `at` in the frame of the body, its center.
@(private="file")
proxy_test_box :: proc(f:^Physics_Test,desc:sim.Body_Desc,half,at,center:[3]f32) -> (e:core.Entity,body:sim.Body_Handle,ok:bool) {
    body=sim.body_create(&f.state.world,desc)
    shape:=sim.SHAPE_DESC_DEFAULT
    shape.geometry,shape.transform=sim.Box{half},{at,sim.QUAT_IDENTITY}
    sim.shape_create(&f.state.world,body,shape)
    e=core.create(&f.entities)
    sim.body_set_user_data(&f.state.world,body,u64(e))
    core.add(&f.transforms,e,core.TRANSFORM_IDENTITY)
    core.add(&f.rigids,e,desc.type==.Kinematic?RIGID_BODY_KINEMATIC:RIGID_BODY_DYNAMIC)
    physics_test_step(f,0)
    return e,body,proxy_set(&f.state,e,body,center)
}

@(private="file")
proxy_test_at_center :: proc(f:^Physics_Test,e:core.Entity,body:sim.Body_Handle,center:[3]f32) -> bool {
    pose:=sim.body_transform(&f.state.world,body)
    entity:=physics_test_pose(f,e)
    return linalg.length(entity.position-(pose.p+mm.quat_rotate(pose.q,center)))<1e-4 && abs(linalg.dot(entity.rotation,pose.q))>1-1e-5
}

// The step that puts the body of a proxy to sleep writes where it stopped, and a new center given to a body
// asleep moves its entity there at the next step, though the body does not move.
@(test)
a_proxy_asleep_stands_at_the_center_of_where_its_body_stopped_and_follows_a_new_center :: proc(t:^testing.T) {
    f:=new(Physics_Test)
    defer free(f)
    if !physics_test_init(t,f) {return}
    defer physics_test_destroy(f)
    physics_test_step(f,0)
    // At 1 m/s under a sleep threshold of 5 m/s, it falls asleep 1.7 cm from where the step before left it.
    desc:=sim.BODY_DESC_DEFAULT
    desc.gravity_scale,desc.linear_velocity,desc.sleep_threshold=0,{1,0,0},5
    center:=[3]f32{0.5,-0.25,1}
    e,body,made:=proxy_test_box(f,desc,{0.5,0.5,0.5},{},center)
    if !testing.expect(t,made) {return}
    for _ in 0..<120 {
        physics_test_step(f)
        if !sim.body_is_awake(&f.state.world,body) {break}
    }
    if !testing.expect(t,!sim.body_is_awake(&f.state.world,body),"the body fell asleep") {return}
    testing.expectf(t,proxy_test_at_center(f,e,body,center),"the entity at %v is not at the center of the body asleep at %v",physics_test_pose(f,e).position,sim.body_position(&f.state.world,body))
    moved:=[3]f32{-1,0.5,0}
    testing.expect(t,proxy_set(&f.state,e,body,moved))
    physics_test_step(f)
    testing.expectf(t,proxy_test_at_center(f,e,body,moved),"the entity at %v did not follow the new center of the body asleep at %v",physics_test_pose(f,e).position,sim.body_position(&f.state.world,body))
}

// raycast_at takes the pose of the entity: the body of a proxy is placed its center behind it, 3 m to -x here.
@(test)
a_ray_at_a_pose_of_a_proxy_meets_the_body_its_center_behind_the_entity :: proc(t:^testing.T) {
    f:=new(Physics_Test)
    defer free(f)
    if !physics_test_init(t,f) {return}
    defer physics_test_destroy(f)
    physics_test_step(f,0)
    desc:=sim.BODY_DESC_DEFAULT
    desc.type=.Kinematic
    e,_,made:=proxy_test_box(f,desc,{0.5,0.5,0.5},{},{3,0,0})
    if !testing.expect(t,made) {return}
    for c in ([2]struct{x:f32,hit:bool}{{-3,true},{0,false}}) {
        hit,ok:=raycast_at(core.ref(&f.state),e,{0,10,0},1,{c.x,15,0},{0,-1,0},10)
        testing.expectf(t,ok==c.hit && (!ok || abs(hit.point.y-10.5)<1e-3),"a ray down at x=%v hit %v at %v",c.x,ok,hit.point)
    }
}

// A manipulation pulls a dynamic proxy by its center, where its entity stands: here its center of mass, 2 m
// from the origin of its body. Under gravity it settles with the entity at the target, on its axes, and does
// not swing; a spring on the origin of the body could not hold the weight 2 m off it with its bounded torque.
@(test)
a_pulled_proxy_settles_with_its_entity_at_the_target_without_swinging :: proc(t:^testing.T) {
    f:=new(Physics_Test)
    defer free(f)
    if !physics_test_init(t,f) {return}
    defer physics_test_destroy(f)
    f.gravity={0,-9.81,0}
    physics_test_step(f,0)
    center:=[3]f32{2,0,0}
    desc:=sim.BODY_DESC_DEFAULT
    desc.position=[3]f32{0,3,0}-center
    e,body,made:=proxy_test_box(f,desc,{0.2,0.2,0.2},center,center)
    if !testing.expect(t,made) {return}
    target:=[3]f32{1,3,0.5}
    for _ in 0..<180 {
        manipulation_target(&f.requests,e,target)
        physics_test_step(f)
    }
    entity:=physics_test_pose(f,e)
    spin:=linalg.length(sim.body_angular_velocity(&f.state.world,body))
    testing.expectf(t,linalg.length(entity.position-target)<0.02,"the entity is at %v, not at %v",entity.position,target)
    testing.expectf(t,abs(entity.rotation.w)>0.999 && spin<0.05,"it turned to %v and spins at %v rad/s",entity.rotation,spin)
}

@(test)
a_kept_snapshot_follows_a_proxy_recentered_on_the_same_body :: proc(t:^testing.T) {
    f:=new(Physics_Test)
    defer free(f)
    if !physics_test_init(t,f) {return}
    defer physics_test_destroy(f)
    physics_test_step(f,0)
    e,body,ok:=proxy_test_box(f,sim.BODY_DESC_DEFAULT,{0.5,0.5,0.5},{},{})
    if !testing.expect(t,ok) {return}
    saved:Physics_State
    defer physics_state_free(&saved)
    for center in ([][3]f32{{},{1,2,3},{-1,0,0}}) {
        if !testing.expect(t,proxy_set(&f.state,e,body,center)) {return}
        if !testing.expect(t,physics_state_copy_kept(&saved,&f.state)) {return}
        if !testing.expect(t,proxy_set(&f.state,e,body,{9,9,9})) {return}
        if !testing.expect(t,physics_state_copy(&f.state,&saved)) {return}
        testing.expect_value(t,proxy_center(&f.state,e),center)
    }
}
