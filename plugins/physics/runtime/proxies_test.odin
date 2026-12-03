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
        f:Physics_Test
        if !physics_test_init(t,&f) {return}
        defer physics_test_destroy(&f)
        physics_test_step(&f,0)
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
        physics_test_step(&f,0)
        if !testing.expect(t,proxy_set(&f.state,e,body,center)) {return}
        switch ask {
        case .Step:
            physics_test_step(&f)
        case .Place:
            physics_test_place(&f,e,given.position,given.rotation)
            physics_test_step(&f,0)
        case .Pose_Target,.Pose_Target_Follow:
            follow:=ask==.Pose_Target_Follow
            if follow {given.rotation=desc.rotation}
            core.add(&f.replicas,e,core.Pose_Target{follow=follow,placed=follow?0:1,rest=true,position=given.position,rotation=given.rotation,scale={1,1,1}})
            physics_test_settle(&f)
            physics_pose_targets(&f.state,core.read(&f.replicas),&f.transforms,core.read(&f.parents),core.read(&f.rigids),core.read(&f.characters))
            physics_test_step(&f,follow?1.0/60:0)
        case .Kinematic_Still:
            move_kinematic(&f.requests,e,given.position,given.rotation)
            physics_test_step(&f,0)
        case .Kinematic_Playing:
            // One tick of a kinematic move integrates its turn to first order: it moves, it does not turn.
            given.rotation=desc.rotation
            move_kinematic(&f.requests,e,given.position,given.rotation)
            physics_test_step(&f)
        }
        pose:=sim.body_transform(&f.state.world,body)
        entity:=physics_test_pose(&f,e)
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
