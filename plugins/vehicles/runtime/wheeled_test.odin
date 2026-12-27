package vehicles

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:testing"
import "mirai:core"
import inp "mirai:engine/input"
import mm "mirai:std/math"
import phys "plugins:physics/runtime"

@(private)
@(test_world)
Wheeled_World :: struct {
    using world:Test_World,
    using physics:phys.Test_Physics,
    wheeled:core.Table(Wheeled_Vehicle),
    wheeled_states:core.Table(Wheeled_State),
    wheels:core.Table(Wheel),
    wheel_states:core.Table(Wheel_State),
    anti_roll_bars:core.Table(Anti_Roll_Bar),
    inputs:core.Table(inp.Move_Input),
    remotes:core.Table(core.Remote),
    scratch:Wheeled_Scratch,
}

@(private)
Wheeled_Test :: struct {
    using w:Wheeled_World,
    using host:phys.Test_Physics_Host,
}

@(private)
wheeled_test_init :: proc(t:^testing.T,f:^Wheeled_Test,gravity:[3]f32={0,-9.81,0}) -> bool {
    if !test_world_init(t,&f.w) {return false}
    f.settings={bodies=32,shapes=64,contacts=256,joints=8,characters=1}
    f.gravity=gravity
    return true
}

@(private)
wheeled_test_destroy :: proc(f:^Wheeled_Test) {
    phys.test_host_destroy(&f.host)
    test_world_destroy(&f.w)
}

@(private)
wheeled_test_tick :: proc(f:^Wheeled_Test,dt:f32=1.0/60) {
    test_world_settle(&f.w)
    view:=Wheeled_View{
        core.read(&f.inputs),core.read(&f.transforms),core.read(&f.parents),&f.scratch,
    }
    wheeled_vehicles_simulate(
        {core.read(&f.wheeled),core.read(&f.remotes)},&f.wheeled_states,
        core.read(&f.wheels),&f.wheel_states,core.read(&f.anti_roll_bars),view,
        &f.state,&f.requests,{dt=dt,playing=true},&f.host.problems,
    )
    test_world_settle(&f.w)
    phys.test_step(&f.physics,&f.host,dt)
    test_world_settle(&f.w)
}

@(private)
wheeled_test_ground :: proc(f:^Wheeled_Test,pos,half_extents:[3]f32,rot:mm.Quat=1) -> core.Entity {
    e:=core.create(&f.entities)
    core.add(&f.transforms,e,core.Transform{pos,rot,{1,1,1}})
    core.add(&f.colliders,e,phys.collider_box(half_extents))
    return e
}

@(private)
wheeled_test_car :: proc(f:^Wheeled_Test,pos:[3]f32,rot:mm.Quat=1,vehicle:=WHEELED_VEHICLE_DEFAULT,arb_stiffness:f32=0) -> (chassis:core.Entity,wheels:[4]core.Entity) {
    chassis=core.create(&f.entities)
    core.add(&f.transforms,chassis,core.Transform{pos,rot,{1,1,1}})
    core.add(&f.colliders,chassis,phys.collider_box({0.85,0.28,2.0}))
    rigid:=phys.RIGID_BODY_DYNAMIC
    rigid.mass=1200
    core.add(&f.rigids,chassis,rigid)
    core.add(&f.wheeled,chassis,vehicle)
    core.add(&f.inputs,chassis,inp.Move_Input{frame=.Body})
    mounts:=[4][3]f32{{-0.8,-0.1,-1.3},{0.8,-0.1,-1.3},{-0.8,-0.1,1.3},{0.8,-0.1,1.3}}
    for m,i in mounts {
        we:=core.create(&f.entities)
        core.add(&f.transforms,we,core.Transform{m,1,{1,1,1}})
        core.add(&f.parents,we,core.Parent{entity=chassis})
        w:=WHEEL_DEFAULT
        w.steered=i<2
        w.driven=i>=2
        core.add(&f.wheels,we,w)
        wheels[i]=we
    }
    if arb_stiffness>0 {
        for pair in ([2][2]int{{0,1},{2,3}}) {
            bar:=core.create(&f.entities)
            core.add(&f.anti_roll_bars,bar,Anti_Roll_Bar{left_wheel=wheels[pair[0]],right_wheel=wheels[pair[1]],stiffness=arb_stiffness})
        }
    }
    return
}

@(test)
wheeled_vehicle_suspension_settles_and_climbs_bump_via_shape_cast :: proc(t:^testing.T) {
    f:=new(Wheeled_Test)
    defer free(f)
    if !wheeled_test_init(t,f) {return}
    defer wheeled_test_destroy(f)
    wheeled_test_ground(f,{0,-0.5,0},{50,0.5,50})
    // A 10 cm tall raised step ahead of the car (-Z).
    wheeled_test_ground(f,{0,0.05,-10},{10,0.05,4})
    chassis,wheels:=wheeled_test_car(f,{0,0.75,0})
    for _ in 0..<90 {wheeled_test_tick(f)}
    vs,_:=core.get(&f.wheeled_states,chassis)
    testing.expect_value(t,vs.grounded_wheels,4)
    rest_tf,_:=core.get(&f.transforms,chassis)
    testing.expectf(t,rest_tf.position.y>0.45 && rest_tf.position.y<0.75,"settled chassis y=%v",rest_tf.position.y)
    // Drive forward over the bump.
    core.edit(&f.inputs,chassis).move={0,0,-0.7}
    climbed:=false
    for _ in 0..<180 {
        wheeled_test_tick(f)
        tf,_:=core.get(&f.transforms,chassis)
        if tf.position.z< -7.5 && tf.position.z> -12.5 && tf.position.y>rest_tf.position.y+0.06 {climbed=true}
    }
    final_tf,_:=core.get(&f.transforms,chassis)
    testing.expectf(t,climbed && final_tf.position.z< -10,"car should climb bump via shape cast (z=%v y=%v)",final_tf.position.z,final_tf.position.y)
    for we in wheels {
        ws,_:=core.get(&f.wheel_states,we)
        testing.expect(t,ws.grounded)
    }
    testing.expect_value(t,f.host.problems.count,0)
}

@(test)
wheeled_vehicle_slope_parking_holds_zero_creep :: proc(t:^testing.T) {
    f:=new(Wheeled_Test)
    defer free(f)
    if !wheeled_test_init(t,f) {return}
    defer wheeled_test_destroy(f)
    slope:=f32(15.0*math.PI/180.0)
    q:=mm.quat_axis_angle({1,0,0},slope)
    wheeled_test_ground(f,{0,0,0},{30,0.5,30},q)
    chassis,_:=wheeled_test_car(f,mm.quat_rotate(q,{0,1.2,0}),q)
    test_world_settle(&f.w)
    // Engage handbrake (move.y = +1).
    core.edit(&f.inputs,chassis).move={0,1,0}
    for _ in 0..<90 {wheeled_test_tick(f)}
    p0:=core.at(&f.transforms,core.row_of(&f.transforms,chassis)).position
    for _ in 0..<180 {wheeled_test_tick(f)}
    p1:=core.at(&f.transforms,core.row_of(&f.transforms,chassis)).position
    drift:=linalg.length(p1-p0)
    testing.expectf(t,drift<2e-3,"handbraked car crept %v m on 15 deg ramp",drift)
}

@(test)
wheeled_vehicle_drive_brake_and_seamless_ground_swap :: proc(t:^testing.T) {
    f:=new(Wheeled_Test)
    defer free(f)
    if !wheeled_test_init(t,f) {return}
    defer wheeled_test_destroy(f)
    // Two distinct ground bodies meeting at z = -6.
    tile_a:=wheeled_test_ground(f,{0,-0.5,4},{20,0.5,10})
    core.add(&f.rigids,tile_a,phys.Rigid_Body{type=.Kinematic})
    tile_b:=wheeled_test_ground(f,{0,-0.5,-56},{20,0.5,50})
    core.add(&f.rigids,tile_b,phys.Rigid_Body{type=.Kinematic})
    chassis,wheels:=wheeled_test_car(f,{0,0.70,0})
    for _ in 0..<60 {wheeled_test_tick(f)}
    body_a:=phys.body_of(core.ref(&f.state),tile_a)
    body_b:=phys.body_of(core.ref(&f.state),tile_b)
    // Accelerate across the seam between tile_a and tile_b.
    core.edit(&f.inputs,chassis).move={0,0,-1}
    swapped:=false
    min_y:=f32(10)
    for _ in 0..<150 {
        wheeled_test_tick(f)
        tf,_:=core.get(&f.transforms,chassis)
        min_y=min(min_y,tf.position.y)
        ws,_:=core.get(&f.wheel_states,wheels[0])
        if ws.ground_body==body_b {swapped=true}
    }
    testing.expect(t,swapped && body_a!=body_b)
    testing.expectf(t,min_y>0.42,"chassis dipped to y=%v across ground tile seam",min_y)
    vs,_:=core.get(&f.wheeled_states,chassis)
    testing.expectf(t,vs.forward_speed>6,"car should accelerate past 6 m/s, got %v",vs.forward_speed)
    // Brake to a clean stop with handbrake so it does not shift into reverse.
    core.edit(&f.inputs,chassis).move={0,1,0}
    for _ in 0..<180 {wheeled_test_tick(f)}
    vs,_=core.get(&f.wheeled_states,chassis)
    testing.expectf(t,abs(vs.forward_speed)<0.1,"car should brake cleanly to a stop, speed=%v",vs.forward_speed)
}

@(test)
wheeled_vehicle_speed_sensitive_ackermann_steering :: proc(t:^testing.T) {
    // Pure math checks: Ackermann inner angle > outer angle for both left and right turns.
    inner_r:=wheel_ackermann_steer(0.4,2.6,0.8)
    outer_r:=wheel_ackermann_steer(0.4,2.6,-0.8)
    testing.expectf(t,inner_r>outer_r && outer_r>0,"right turn Ackermann: inner=%v outer=%v",inner_r,outer_r)
    inner_l:=wheel_ackermann_steer(-0.4,2.6,-0.8)
    outer_l:=wheel_ackermann_steer(-0.4,2.6,0.8)
    testing.expectf(t,abs(inner_l)>abs(outer_l) && inner_l<0 && outer_l<0,"left turn Ackermann: inner=%v outer=%v",inner_l,outer_l)
    // Speed-sensitive steering limit shrinks at higher speed.
    low_lim:=wheel_speed_steer_limit(0.55,12,2.6,3)
    high_lim:=wheel_speed_steer_limit(0.55,12,2.6,25)
    testing.expectf(t,high_lim<low_lim*0.3,"speed steer limit should shrink: low=%v high=%v",low_lim,high_lim)

    // Simulated driving turn arcs right (+X) when steering right (+1).
    f:=new(Wheeled_Test)
    defer free(f)
    if !wheeled_test_init(t,f) {return}
    defer wheeled_test_destroy(f)
    wheeled_test_ground(f,{0,-0.5,0},{80,0.5,80})
    chassis,wheels:=wheeled_test_car(f,{0,0.7,0})
    for _ in 0..<45 {wheeled_test_tick(f)}
    core.edit(&f.inputs,chassis).move={1,0,-0.8}
    for _ in 0..<120 {wheeled_test_tick(f)}
    tf,_:=core.get(&f.transforms,chassis)
    fl,_:=core.get(&f.wheel_states,wheels[0])
    fr,_:=core.get(&f.wheel_states,wheels[1])
    testing.expectf(t,fr.steer_angle>fl.steer_angle,"right front (inner) steer %v should exceed left front (outer) %v",fr.steer_angle,fl.steer_angle)
    testing.expectf(t,tf.position.x>2.0 && tf.position.z< -2.0,"right steering should carve a right arc: %v",tf.position)
}

@(test)
wheeled_vehicle_anti_roll_bar_and_roll_stabilizer :: proc(t:^testing.T) {
    // A yawed chassis with coupled X/Z inertia needs torque on both axes for pure roll.
    body:phys.Body_Info
    body.pose.rotation=mm.quat_axis_angle({0,1,0},math.PI/2)
    body.inertia={3,0,1, 0,4,0, 1,0,5}
    torque:=vehicle_torque(body,2*mm.quat_forward(body.pose.rotation))
    testing.expect(t,linalg.length(torque-[3]f32{-10,0,2})<1e-5)

    // Anti-roll bar measurably reduces roll angle under asymmetric lateral load.
    measure_roll :: proc(t:^testing.T,arb_stiffness:f32) -> f32 {
        f:=new(Wheeled_Test)
        defer free(f)
        if !wheeled_test_init(t,f) {return 0}
        defer wheeled_test_destroy(f)
        wheeled_test_ground(f,{0,-0.5,0},{50,0.5,50})
        v:=WHEELED_VEHICLE_DEFAULT
        v.roll_hertz=0 // isolate Anti_Roll_Bar effect
        chassis,_:=wheeled_test_car(f,{0,0.7,0},1,v,arb_stiffness)
        for _ in 0..<45 {wheeled_test_tick(f)}
        // Apply sustained roll torque on chassis to test anti-roll resistance.
        max_roll:f32
        for _ in 0..<60 {
            phys.apply_torque(&f.requests,chassis,{0,0,4000})
            wheeled_test_tick(f)
            tf,_:=core.get(&f.transforms,chassis)
            up:=mm.quat_rotate(tf.rotation,{0,1,0})
            max_roll=max(max_roll,abs(up.x))
        }
        return max_roll
    }
    roll_without_arb:=measure_roll(t,0)
    roll_with_arb:=measure_roll(t,30000)
    testing.expectf(t,roll_with_arb<roll_without_arb*0.8,"anti-roll bar roll %v should be smaller than without %v",roll_with_arb,roll_without_arb)

    // Ground-normal roll stabilizer aligns roll to ground normal without fighting pitch.
    measure_banked :: proc(t:^testing.T,roll_hertz:f32) -> f32 {
        f:=new(Wheeled_Test)
        defer free(f)
        if !wheeled_test_init(t,f) {return 0}
        defer wheeled_test_destroy(f)
        wheeled_test_ground(f,{0,-0.5,0},{50,0.5,50})
        v:=WHEELED_VEHICLE_DEFAULT
        v.roll_hertz=roll_hertz
        chassis,_:=wheeled_test_car(f,{0,0.7,0},1,v,0)
        for _ in 0..<45 {wheeled_test_tick(f)}
        max_roll:f32
        for _ in 0..<45 {
            phys.apply_torque(&f.requests,chassis,{0,0,3000})
            wheeled_test_tick(f)
            tf,_:=core.get(&f.transforms,chassis)
            up:=mm.quat_rotate(tf.rotation,{0,1,0})
            max_roll=max(max_roll,abs(up.x))
        }
        return max_roll
    }
    roll_off:=measure_banked(t,0)
    roll_on:=measure_banked(t,2.5)
    testing.expectf(t,roll_on<roll_off*0.8,"ground-normal roll stabilizer (%v) should damp roll vs disabled (%v)",roll_on,roll_off)
}

// A bar that names no wheels links those of every axle from the car, and its axle from a wheel; one
// that names one links the one across. Whichever way it is told, the pair moves its load as named; a
// wheel with none across, or a bar on neither, links nothing, and the latter says so.
@(test)
an_anti_roll_bar_finds_the_wheels_of_its_axle :: proc(t:^testing.T) {
    Place :: enum {Car,Wheel,Elsewhere}
    loads :: proc(t:^testing.T,place:Place,left,right:int,third:=false) -> (loads:[4]f32,reported:bool) {
        f:=new(Wheeled_Test)
        defer free(f)
        if !wheeled_test_init(t,f) {return}
        defer wheeled_test_destroy(f)
        wheeled_test_ground(f,{0,-0.5,0},{50,0.5,50})
        chassis,wheels:=wheeled_test_car(f,{0,0.7,0})
        test_world_settle(&f.w)
        // The front left wheel alone, its axle half a metre ahead of that of the right one.
        if third {core.edit(&f.transforms,wheels[0]).position.z-=0.5}
        bar:=ANTI_ROLL_BAR_DEFAULT
        if left>=0 {bar.left_wheel=wheels[left]}
        if right>=0 {bar.right_wheel=wheels[right]}
        on:=chassis if place==.Car else wheels[1] if place==.Wheel else core.create(&f.entities)
        core.add(&f.anti_roll_bars,on,bar)
        for _ in 0..<45 {wheeled_test_tick(f)}
        phys.apply_torque(&f.requests,chassis,{0,0,20000})
        for _ in 0..<4 {wheeled_test_tick(f)}
        for wheel,i in wheels {loads[i]=f.scratch.anti_roll[core.row_of(core.read(&f.wheels),wheel)]}
        return loads,core.problem_find(&f.host.problems,on,"vehicles.anti_roll_bar")!=nil
    }
    cases:=[?]struct {name:string,place:Place,left,right:int,third:bool,front,rear,reported:bool}{
        {name="named",place=.Elsewhere,left=0,right=1,front=true},
        {name="on the car",place=.Car,left=-1,right=-1,front=true,rear=true},
        {name="on a wheel",place=.Wheel,left=-1,right=-1,front=true},
        {name="naming the left",place=.Elsewhere,left=2,right=-1,rear=true},
        {name="naming the right",place=.Elsewhere,left=-1,right=3,rear=true},
        {name="on a car, naming the front",place=.Car,left=0,right=1,front=true},
        {name="without a wheel across",place=.Wheel,left=-1,right=-1,third=true},
        {name="on neither",place=.Elsewhere,left=-1,right=-1,reported=true},
    }
    for c in cases {
        moved,reported:=loads(t,c.place,c.left,c.right,c.third)
        testing.expectf(t,(abs(moved[0])>1)==c.front && (abs(moved[2])>1)==c.rear,"%s: %v",c.name,moved)
        testing.expectf(t,moved[0]==-moved[1] && moved[2]==-moved[3],"%s: what a wheel gives, the other takes: %v",c.name,moved)
        testing.expectf(t,reported==c.reported,"%s: reported %v",c.name,reported)
    }
}

@(test)
wheeled_vehicle_steady_ticks_do_not_allocate :: proc(t:^testing.T) {
    f:=new(Wheeled_Test)
    defer free(f)
    if !wheeled_test_init(t,f) {return}
    defer wheeled_test_destroy(f)
    wheeled_test_ground(f,{0,-0.5,0},{50,0.5,50})
    chassis,_:=wheeled_test_car(f,{0,0.7,0},1,WHEELED_VEHICLE_DEFAULT,12000)
    core.add(&f.anti_roll_bars,chassis,ANTI_ROLL_BAR_DEFAULT)
    test_world_settle(&f.w)
    core.edit(&f.inputs,chassis).move={0.3,0,-0.8}
    // Warm up rows & tire joints.
    for _ in 0..<5 {wheeled_test_tick(f)}
    track:mem.Tracking_Allocator
    mem.tracking_allocator_init(&track,context.allocator)
    defer mem.tracking_allocator_destroy(&track)
    saved:=context.allocator
    context.allocator=mem.tracking_allocator(&track)
    defer context.allocator=saved
    for _ in 0..<30 {wheeled_test_tick(f)}
    testing.expect_value(t,track.total_allocation_count,0)
}

@(test)
a_fast_car_keeps_all_contacts_as_the_next_road_arrives_and_the_last_one_leaves :: proc(t:^testing.T) {
    f:=new(Wheeled_Test)
    defer free(f)
    if !wheeled_test_init(t,f) {return}
    defer wheeled_test_destroy(f)
    // The seam is 24 m ahead. At 42 m/s the next tile arrives 0.24 s before the crossing.
    first:=wheeled_test_ground(f,{0,-0.5,0},{8,0.5,24})
    chassis,wheels:=wheeled_test_car(f,{0,0.70,0})
    for _ in 0..<90 {wheeled_test_tick(f)}
    phys.set_velocity(&f.requests,chassis,{0,0,-42})
    crossed,removed:=false,false
    for tick in 0..<90 {
        if tick==20 {wheeled_test_ground(f,{0,-0.5,-64},{8,0.5,40})}
        wheeled_test_tick(f)
        car,_:=core.get(&f.wheeled_states,chassis)
        if !testing.expectf(t,car.grounded_wheels==4,"tick %d: %d wheels grounded",tick,car.grounded_wheels) {return}
        front,_:=core.get(&f.wheel_states,wheels[0])
        rear,_:=core.get(&f.wheel_states,wheels[2])
        if front.contact_point.z< -24 && rear.contact_point.z> -24 {
            crossed=true
            testing.expectf(t,car.forward_speed>35,"speed at seam %v m/s",car.forward_speed)
        }
        if !removed && rear.contact_point.z< -26 {
            core.destroy(&f.entities,first)
            removed=true
        }
    }
    testing.expect(t,crossed && removed)
    testing.expect_value(t,f.host.problems.count,0)
}

@(test)
grounded_wheels_follow_their_parent_and_its_rebuilt_body :: proc(t:^testing.T) {
    f:=new(Wheeled_Test)
    defer free(f)
    if !wheeled_test_init(t,f) {return}
    defer wheeled_test_destroy(f)
    wheeled_test_ground(f,{0,-0.5,0},{50,0.5,50})
    first,wheels:=wheeled_test_car(f,{0,0.70,0})
    second,_:=wheeled_test_car(f,{8,0.70,0})
    for _ in 0..<90 {wheeled_test_tick(f)}
    ref:=core.ref(&f.state)
    we:=wheels[2]
    before,_:=core.get(&f.wheel_states,we)
    if !testing.expect(t,before.grounded) {return}
    core.edit(&f.parents,we).entity=second
    core.edit(&f.transforms,we).position.z=2
    wheeled_test_tick(f)
    moved,_:=core.get(&f.wheel_states,we)
    original_body:=phys.body_of(ref,second)
    joint,live:=phys.tire_joint_state(ref,moved.tire_joint)
    testing.expect(t,!phys.tire_joint_valid(ref,before.tire_joint))
    testing.expect(t,moved.grounded && live && joint.body_b==original_body)
    a,_:=core.get(&f.wheeled_states,first)
    b,_:=core.get(&f.wheeled_states,second)
    testing.expect(t,a.grounded_wheels==3 && b.grounded_wheels==5)
    testing.expect(t,core.entity_map_get(&f.scratch.cars,first).driven==1 &&
        core.entity_map_get(&f.scratch.cars,second).driven==3)
    testing.expect(t,abs(a.wheelbase-2.6)<1e-5 && abs(b.wheelbase-3.3)<1e-5)

    // Recreate the same entity's body between two vehicle updates.
    rigid,_:=core.get(&f.rigids,second)
    core.remove(&f.rigids,second)
    test_world_settle(&f.w)
    phys.test_step(&f.physics,&f.host,1.0/60)
    test_world_settle(&f.w)
    core.add(&f.rigids,second,rigid)
    test_world_settle(&f.w)
    phys.test_step(&f.physics,&f.host,1.0/60)
    wheeled_test_tick(f)
    rebuilt:=phys.body_of(ref,second)
    after,_:=core.get(&f.wheel_states,we)
    joint,live=phys.tire_joint_state(ref,after.tire_joint)
    testing.expect(t,rebuilt!={} && rebuilt!=original_body)
    testing.expect(t,!phys.tire_joint_valid(ref,moved.tire_joint))
    testing.expect(t,after.grounded && live && joint.body_b==rebuilt)
    core.remove(&f.parents,we)
    wheeled_test_tick(f)
    testing.expect(t,!phys.tire_joint_valid(ref,after.tire_joint))
    testing.expect(t,!core.has(&f.wheel_states,we))
    testing.expect_value(t,f.host.problems.count,0)
}

@(test)
ownership_handoff_releases_ground_contacts_and_drive_controls :: proc(t:^testing.T) {
    f:=new(Wheeled_Test)
    defer free(f)
    if !wheeled_test_init(t,f) {return}
    defer wheeled_test_destroy(f)
    wheeled_test_ground(f,{0,-0.5,0},{50,0.5,50})
    chassis,wheels:=wheeled_test_car(f,{0,0.70,0})
    for _ in 0..<30 {wheeled_test_tick(f)}
    core.edit(&f.inputs,chassis).move={0,0,-1}
    wheeled_test_tick(f)
    vs,_:=core.get(&f.wheeled_states,chassis)
    testing.expect(t,vs.throttle>0 && vs.grounded_wheels==4)
    handles:[4]phys.Tire_Joint_Handle
    for we,i in wheels {
        ws,_:=core.get(&f.wheel_states,we)
        handles[i]=ws.tire_joint
    }
    core.add(&f.remotes,chassis,core.Remote{})
    for _ in 0..<2 {wheeled_test_tick(f)}
    testing.expect(t,!core.has(&f.wheeled_states,chassis))
    for we,i in wheels {
        testing.expect(t,!core.has(&f.wheel_states,we))
        testing.expect(t,!phys.tire_joint_valid(core.ref(&f.state),handles[i]))
    }
    testing.expect_value(t,f.state.world.tire_joint_count,0)
    core.edit(&f.inputs,chassis).move={}
    core.remove(&f.remotes,chassis)
    wheeled_test_tick(f)
    vs,_=core.get(&f.wheeled_states,chassis)
    testing.expect(t,vs.throttle==0 && vs.grounded_wheels==4)
}

@(test)
unchanged_wheels_at_rest_leave_the_tire_snapshot_chunk_clean :: proc(t:^testing.T) {
    Case :: struct {hertz,gravity:f32,ticks:int}
    for c in ([]Case{{0,0,3},{WHEEL_DEFAULT.hertz,0,3},{WHEEL_DEFAULT.hertz,-9.81,180}}) {
        f:=new(Wheeled_Test)
        defer free(f)
        if !wheeled_test_init(t,f,{0,c.gravity,0}) {return}
        defer wheeled_test_destroy(f)
        wheeled_test_ground(f,{0,-0.5,0},{50,0.5,50})
        vehicle:=WHEELED_VEHICLE_DEFAULT
        if c.gravity!=0 {vehicle.roll_hertz=0} // isolate loaded springs from stabilizer torque
        chassis,wheels:=wheeled_test_car(f,{0,0.70,0},vehicle=vehicle)
        test_world_settle(&f.w)
        for we in wheels {
            wheel:=core.edit(&f.wheels,we)
            wheel.hertz=c.hertz
            // In zero gravity the awake chassis has 0.25 m of clearance.
            if c.gravity==0 && c.hertz>0 {wheel.rest_length=0.24}
        }
        for _ in 0..<c.ticks {wheeled_test_tick(f)}
        vs,_:=core.get(&f.wheeled_states,chassis)
        body,ok:=phys.body_info(core.ref(&f.state),phys.body_of(core.ref(&f.state),chassis))
        if !testing.expect(t,ok && body.awake==(c.gravity==0) && vs.grounded_wheels==4) {return}
        if c.gravity!=0 {
            ws,_:=core.get(&f.wheel_states,wheels[0])
            testing.expect(t,ws.normal_force>0)
        }
        kept:phys.Physics_State
        defer phys.physics_state_free(&kept)
        if !testing.expect(t,phys.physics_state_copy_kept(&kept,&f.state)) {return}
        stamp:=f.state.world.stamps[.Tire_Joints][0]
        wheeled_test_tick(f)
        testing.expect_value(t,f.state.world.stamps[.Tire_Joints][0],stamp)
        // Changing which wheels receive drive does not change their tuning.
        core.edit(&f.wheels,wheels[0]).driven=true
        wheeled_test_tick(f)
        testing.expect_value(t,f.state.world.stamps[.Tire_Joints][0],stamp)
        core.edit(&f.wheels,wheels[0]).lateral_friction+=0.25
        wheeled_test_tick(f)
        testing.expect(t,f.state.world.stamps[.Tire_Joints][0]!=stamp)
    }
}
