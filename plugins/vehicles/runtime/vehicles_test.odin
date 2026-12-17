package vehicles

import "core:math"
import "core:math/linalg"
import "core:testing"
import "mirai:core"
import inp "mirai:engine/input"
import "mirai:engine/save"
import "mirai:host"
import "mirai:std/serial"
import volume "mirai:engine/volume"
import mm "mirai:std/math"
import phys "plugins:physics/runtime"

// A world with physics and vehicles, stepped as the loop steps them.
@(private)
@(test_world)
Vehicle_World :: struct {
    using world:Test_World,
    using physics:phys.Test_Physics,
    vehicles:core.Table(Vehicle),
    controls:core.Table(Vehicle_Controls),
    thrusters:core.Table(Thruster),
    aims:core.Table(Aim),
    inputs:core.Table(inp.Move_Input),
    remotes:core.Table(core.Remote),
    seat_state:inp.Seats,
}

@(private)
Vehicle_Test :: struct {
    using w:Vehicle_World,
    using host:phys.Test_Physics_Host,
}

@(private)
vehicle_test_init :: proc(t:^testing.T,f:^Vehicle_Test,gravity:[3]f32={}) -> bool {
    if !test_world_init(t,&f.w) {return false}
    f.settings={bodies=16,shapes=32,contacts=128,joints=4,characters=2}
    f.gravity=gravity
    return true
}

@(private)
vehicle_test_destroy :: proc(f:^Vehicle_Test) {
    phys.test_host_destroy(&f.host)
    test_world_destroy(&f.w)
}

// A tick of the loop: the vehicles push, then physics steps.
@(private)
vehicle_test_tick :: proc(f:^Vehicle_Test,dt:f32=1.0/60) {
    test_world_settle(&f.w)
    remotes:=core.read(&f.remotes)
    view:=Vehicle_View{
        core.ref(&f.state),{core.read(&f.inputs),remotes},core.read(&f.transforms),
        core.read(&f.parents),core.read(&f.verticals),
    }
    vehicles_simulate({core.read(&f.vehicles),remotes},&f.controls,core.read(&f.thrusters),
                      &f.aims,view,&f.requests,{dt=dt,playing=true},&f.host.problems)
    test_world_settle(&f.w)
    phys.test_step(&f.physics,&f.host,dt)
    test_world_settle(&f.w)
}

// A hull of 4 by 1 by 1 m, as heavy as the water it displaces, with a thruster at its stern.
@(private)
vehicle_test_hull :: proc(f:^Vehicle_Test,position:[3]f32,thruster:Thruster,vehicle:=VEHICLE_DEFAULT,drag:f32=0.02) -> (hull,stern:core.Entity) {
    hull=core.create(&f.entities)
    core.add(&f.transforms,hull,core.Transform{position,1,{1,1,1}})
    collider:=phys.collider_box({0.5,0.5,2})
    collider.drag=drag
    core.add(&f.colliders,hull,collider)
    rigid:=phys.RIGID_BODY_DYNAMIC
    rigid.mass=4000
    core.add(&f.rigids,hull,rigid)
    core.add(&f.vehicles,hull,vehicle)
    core.add(&f.inputs,hull,inp.Move_Input{frame=.Body})
    stern=core.create(&f.entities)
    core.add(&f.transforms,stern,core.Transform{{0,0,2},1,{1,1,1}})
    core.add(&f.parents,stern,core.Parent{entity=hull})
    core.add(&f.thrusters,stern,thruster)
    return
}

@(private)
vehicle_test_sea :: proc(f:^Vehicle_Test) {
    sea:=core.create(&f.entities)
    core.add(&f.fluids,sea,phys.Fluid{density=1000})
    core.add(&f.volumes,sea,volume.plane())
    core.add(&f.transforms,sea,core.TRANSFORM_IDENTITY)
}

@(private)
vehicle_test_ask :: proc(f:^Vehicle_Test,hull:core.Entity,move:[3]f32) {
    test_world_settle(&f.w)
    core.edit(&f.inputs,hull).move=move
}

// A submarine as heavy as the water it displaces, 5 m down, at full throttle:
// its propeller brings it to its top speed, within 2%, and it stays at its depth.
@(test)
a_submarine_reaches_the_top_speed_of_its_thruster_and_holds_its_depth :: proc(t:^testing.T) {
    f:=new(Vehicle_Test)
    defer free(f)
    if !vehicle_test_init(t,f,{0,-9.81,0}) {return}
    defer vehicle_test_destroy(f)
    vehicle_test_sea(f)
    hull,_:=vehicle_test_hull(f,{0,-5,0},Thruster{force=100000,top_speed=11,medium=.Fluid})
    vehicle_test_tick(f)
    vehicle_test_ask(f,hull,{0,0,-1})
    for _ in 0..<6*60 {vehicle_test_tick(f)}
    motion,_:=core.get(&f.bodies,hull)
    speed:=-motion.linear.z
    testing.expectf(t,abs(speed-11)<=0.02*11,"it goes at %v m/s",speed)
    pose,_:=core.get(&f.transforms,hull)
    testing.expectf(t,abs(pose.position.y+5)<0.1 && abs(pose.position.x)<0.1,"it stays 5 m down on its course: %v",pose.position)
    testing.expectf(t,f.host.problems.count==0,"%d problems",f.host.problems.count)
}

// Out of the water a propeller pushes nothing; a jet does.
@(test)
a_propeller_out_of_the_water_gives_no_force :: proc(t:^testing.T) {
    f:=new(Vehicle_Test)
    defer free(f)
    if !vehicle_test_init(t,f) {return}
    defer vehicle_test_destroy(f)
    vehicle_test_sea(f)
    propeller,_:=vehicle_test_hull(f,{0,5,0},Thruster{force=10000,top_speed=10,medium=.Fluid})
    jet,_:=vehicle_test_hull(f,{10,5,0},Thruster{force=10000,top_speed=10,medium=.Any})
    vehicle_test_tick(f)
    vehicle_test_ask(f,propeller,{0,0,-1})
    vehicle_test_ask(f,jet,{0,0,-1})
    for _ in 0..<60 {vehicle_test_tick(f)}
    dry,_:=core.get(&f.bodies,propeller)
    flying,_:=core.get(&f.bodies,jet)
    testing.expectf(t,linalg.length(dry.linear)<1e-4,"the propeller moved it at %v",dry.linear)
    testing.expectf(t,flying.linear.z< -1,"the jet moves it at %v",flying.linear)
}

// A turret: a yaw ring that turns within a quarter of a turn either side, a
// barrel that tilts up to 0.5 rad under it, both at their speeds, toward a
// look behind and high: they stop at their limits, and get there no faster
// than they turn.
@(test)
an_aim_turns_toward_the_look_within_its_speed_and_limits :: proc(t:^testing.T) {
    f:=new(Vehicle_Test)
    defer free(f)
    if !vehicle_test_init(t,f) {return}
    defer vehicle_test_destroy(f)
    base,ring,barrel:=core.create(&f.entities),core.create(&f.entities),core.create(&f.entities)
    core.add(&f.transforms,base,core.Transform{{0,0,0},mm.quat_axis_angle({0,1,0},0.3),{1,1,1}})
    core.add(&f.inputs,base,inp.Move_Input{look_yaw=math.PI,look_pitch=1,frame=.Body})
    core.add(&f.transforms,ring,core.TRANSFORM_IDENTITY)
    core.add(&f.parents,ring,core.Parent{entity=base})
    core.add(&f.aims,ring,Aim{axis=.Yaw,speed=1,min=-math.PI/2,max=math.PI/2})
    core.add(&f.transforms,barrel,core.TRANSFORM_IDENTITY)
    core.add(&f.parents,barrel,core.Parent{entity=ring})
    core.add(&f.aims,barrel,Aim{axis=.Pitch,speed=0.5,min=-0.1,max=0.5})
    core.add(&f.remotes,base,{})
    vehicle_test_tick(f)
    remote,_:=core.get(&f.aims,ring)
    testing.expect_value(t,remote.angle,f32(0))
    core.remove(&f.remotes,base)
    vehicle_test_tick(f)
    first,_:=core.get(&f.aims,ring)
    testing.expectf(t,abs(first.angle-1.0/60)<1e-5,"a tick turns it as far as its speed: %v",first.angle)
    for _ in 0..<4*60 {vehicle_test_tick(f)}
    yaw,_:=core.get(&f.aims,ring)
    pitch,_:=core.get(&f.aims,barrel)
    testing.expectf(t,abs(yaw.angle-math.PI/2)<1e-5,"the ring stops at its limit: %v",yaw.angle)
    testing.expectf(t,abs(pitch.angle-0.5)<1e-5,"the barrel stops at its limit: %v",pitch.angle)
    // Within its limits it points where the body looks.
    core.edit(&f.inputs,base).look_yaw=0.8
    core.edit(&f.inputs,base).look_pitch=0.2
    for _ in 0..<4*60 {vehicle_test_tick(f)}
    yaw,_=core.get(&f.aims,ring)
    pitch,_=core.get(&f.aims,barrel)
    testing.expectf(t,abs(yaw.angle-0.5)<1e-3 && abs(pitch.angle-0.2)<1e-3,"it points at the look: yaw %v pitch %v",yaw.angle,pitch.angle)
    vehicles_show(core.read(&f.aims),&f.transforms)
    test_world_settle(&f.w)
    shown,_:=core.get(&f.transforms,barrel)
    testing.expectf(t,linalg.length(mm.quat_forward(shown.rotation)-mm.quat_forward(mm.quat_axis_angle({1,0,0},0.2)))<1e-3,"its Transform shows it: %v",shown.rotation)
}

// An AI writes the Move_Input of a boat no seat drives toward a point: it gets there.
@(test)
an_ai_input_takes_a_boat_to_a_point :: proc(t:^testing.T) {
    f:=new(Vehicle_Test)
    defer free(f)
    if !vehicle_test_init(t,f) {return}
    defer vehicle_test_destroy(f)
    vehicle:=VEHICLE_DEFAULT
    vehicle.turn_speed=1.2
    hull,_:=vehicle_test_hull(f,{0,0,0},Thruster{force=8000,top_speed=6},vehicle)
    test_world_settle(&f.w)
    core.edit(&f.rigids,hull).linear_damping=0.3
    point:=[3]f32{30,0,-20}
    reached:=-1
    for tick in 0..<40*60 {
        test_world_settle(&f.w)
        pose,_:=core.get(&f.transforms,hull)
        if linalg.length(pose.position.xz-point.xz)<3 {
            reached=tick
            break
        }
        inp.move_set(&f.inputs,core.ref(&f.seat_state),hull,move_toward({pose.position,pose.rotation,{1,1,1}},point))
        vehicle_test_tick(f)
    }
    testing.expectf(t,reached>=0,"the boat reaches the point")
}

// A world without vehicles, thrusters or aims: the steps do nothing and leave no row.
@(test)
a_world_without_vehicles_pays_nothing :: proc(t:^testing.T) {
    f:=new(Vehicle_Test)
    defer free(f)
    if !vehicle_test_init(t,f) {return}
    defer vehicle_test_destroy(f)
    body:=core.create(&f.entities)
    core.add(&f.transforms,body,core.TRANSFORM_IDENTITY)
    core.add(&f.inputs,body,inp.Move_Input{move={0,0,-1},frame=.Body})
    for _ in 0..<3 {vehicle_test_tick(f)}
    vehicles_input({core.read(&f.vehicles),core.read(&f.remotes)},&f.inputs,
                   {state=core.ref(&f.seat_state)})
    testing.expect_value(t,core.count(&f.controls),0)
    testing.expect_value(t,len(f.requests.queue.items),0)
    move,_:=core.get(&f.inputs,body)
    testing.expect_value(t,move.move,[3]f32{0,0,-1})
}

// A Look hull with no thrust, in still air, asked a look for 6 s: without a
// max_pitch it faces the yaw of the look and stays level whatever its pitch;
// with one it climbs or dives to the pitch of the look within it, and from a
// roll its upright levels the roll alone, keeping the pitch.
@(test)
a_look_vehicle_pitches_within_its_max_pitch_and_levels_only_its_roll :: proc(t:^testing.T) {
    Case :: struct {what:string,max_pitch,yaw,pitch,roll,start_pitch:f32,want_pitch:f32}
    for c in ([?]Case{
        {"no max_pitch: level, the yaw of the look",0,0.6,0.5,0,0,0},
        {"no max_pitch: a pitch levels back",0,0.6,0,0,0.4,0},
        {"dives to its look",0.6,-0.4,-0.4,0,0,-0.4},
        {"climbs no higher than its max_pitch",0.6,0.3,1.2,0,0,0.6},
        {"levels its roll, keeps its pitch",0.6,0,0.3,0.5,0.3,0.3},
    }) {
        f:=new(Vehicle_Test)
        defer free(f)
        if !vehicle_test_init(t,f) {return}
        defer vehicle_test_destroy(f)
        vehicle:=VEHICLE_DEFAULT
        vehicle.facing,vehicle.max_pitch,vehicle.turn_speed=.Look,c.max_pitch,1
        hull,_:=vehicle_test_hull(f,{},Thruster{force=1000,top_speed=5},vehicle)
        start:=mm.quat_axis_angle({1,0,0},c.start_pitch)*mm.quat_axis_angle({0,0,1},c.roll)
        test_world_settle(&f.w)
        core.edit(&f.transforms,hull).rotation=start
        core.edit(&f.inputs,hull)^=inp.Move_Input{look_yaw=c.yaw,look_pitch=c.pitch,frame=.Body}
        for _ in 0..<6*60 {vehicle_test_tick(f)}
        pose,_:=core.get(&f.transforms,hull)
        forward:=mm.quat_forward(pose.rotation)
        right:=mm.quat_rotate(pose.rotation,[3]f32{1,0,0})
        pitch:=math.asin(clamp(forward.y,-1,1))
        yaw:=mm.yaw_of_direction(forward)
        testing.expectf(t,abs(pitch-c.want_pitch)<0.02,"%s: pitch %v, want %v",c.what,pitch,c.want_pitch)
        testing.expectf(t,abs(mm.angle_delta(yaw,c.yaw))<0.02,"%s: yaw %v, want %v",c.what,yaw,c.yaw)
        testing.expectf(t,abs(right.y)<0.02,"%s: its roll is level: right %v",c.what,right)
    }
}

// move_toward asks no rise and no pitch of a point level with the vehicle,
// and rises and pitches toward one above or below; a submarine with a
// max_pitch that follows it dives to a point below and ahead.
@(test)
move_toward_climbs_and_dives_to_a_point_above_or_below :: proc(t:^testing.T) {
    level:=mm.TRANSFORM_IDENTITY
    Case :: struct {what:string,point:[3]f32,rise,pitch:f32}
    for c in ([?]Case{
        {"level ahead",{0,0,-20},0,0},
        {"below ahead",{0,-20,-20},-1,-math.PI/4},
        {"a little above",{0,2,-20},0.5,math.atan2(f32(2),20)},
        {"right under",{0,-8,0},-1,-math.PI/2},
    }) {
        move:=move_toward(level,c.point)
        testing.expectf(t,move.move.y==c.rise && abs(move.look_pitch-c.pitch)<1e-5,"%s: %v",c.what,move)
        if c.point.z<0 {testing.expectf(t,move.move.z<0 && move.move.x==0,"%s: it goes ahead: %v",c.what,move.move)}
    }
    f:=new(Vehicle_Test)
    defer free(f)
    if !vehicle_test_init(t,f) {return}
    defer vehicle_test_destroy(f)
    vehicle:=VEHICLE_DEFAULT
    vehicle.facing,vehicle.max_pitch,vehicle.turn_speed=.Look,0.7,1
    hull,_:=vehicle_test_hull(f,{},Thruster{force=8000,top_speed=6},vehicle)
    test_world_settle(&f.w)
    core.edit(&f.rigids,hull).linear_damping=0.3
    point:=[3]f32{10,-20,-30}
    reached:=-1
    for tick in 0..<40*60 {
        test_world_settle(&f.w)
        pose,_:=core.get(&f.transforms,hull)
        if linalg.length(pose.position-point)<3 {
            reached=tick
            break
        }
        inp.move_set(&f.inputs,core.ref(&f.seat_state),hull,move_toward({pose.position,pose.rotation,{1,1,1}},point))
        vehicle_test_tick(f)
    }
    pose,_:=core.get(&f.transforms,hull)
    testing.expectf(t,reached>=0,"the submarine reaches the point below: it is at %v",pose.position)
}

@(private)
@(test_world)
Vehicle_Save_World :: struct {
    using world:Test_World,
    ids:core.Table(core.Id),
    names:core.Table(core.Name),
    transforms:core.Table(core.Transform),
    parents:core.Table(core.Parent),
    hierarchy:core.Hierarchy,
    transients:core.Table(core.Transient),
    seats:core.Table(inp.Seat),
    mounts:core.Table(inp.Mount),
    saved:core.Table(inp.Saved_Input_Context),
    contexts:inp.Input_Contexts,
    requests:inp.Context_Requests,
    runtime:inp.Seat_States,
}

@(test)
a_save_restores_vehicle_and_modal_contexts_on_the_reloaded_seats :: proc(t:^testing.T) {
    info,ok:=test_info(t,Vehicle_Save_World)
    if !ok {return}
    defer test_info_destroy(&info)
    app:=host.App{info=&info,allocator=context.allocator}
    defer delete(app.worlds)
    w:=cast(^Vehicle_Save_World)host.app_world_create(&app)
    if !testing.expect(t,w!=nil) {return}
    defer host.app_world_free(&app,w)
    ref:=host.app_world_ref(&app,w)
    // Leave a hole so the loaded seat and owners need different handles.
    _=core.create(&w.entities)
    menu,seat,hatch,rider:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    other,temporary:=core.create(&w.entities),core.create(&w.entities)
    core.add(&w.ids,menu,core.Id{42})
    core.add(&w.mounts,hatch,inp.Mount{rider=rider,input_context=VEHICLE_CONTEXT})
    core.add(&w.transforms,rider,core.TRANSFORM_IDENTITY)
    core.add(&w.seats,seat,inp.Seat{body=hatch})
    core.add(&w.seats,other,inp.Seat{slot=1})
    core.add(&w.seats,temporary,inp.Seat{slot=2})
    core.add(&w.transients,temporary,core.Transient{})
    core.world_settle(ref)
    MENU :: inp.Input_Context(2)
    MAP :: inp.Input_Context(4)
    inp.input_context_enter(&w.requests,hatch,seat,VEHICLE_CONTEXT)
    inp.input_context_enter(&w.requests,core.NONE,other,MAP)
    inp.input_context_enter(&w.requests,menu,core.NONE,MENU,modal=true)
    inp.input_context_enter(&w.requests,rider,temporary,inp.Input_Context(3))
    inp.input_contexts(core.ref(&w.entities),core.read(&w.seats),&w.runtime,&w.contexts,&w.requests,nil)
    bytes:serial.Writer
    serial.writer_init(&bytes,0,context.allocator)
    defer serial.writer_destroy(&bytes)
    if !testing.expect_value(t,save.capture(ref,nil,context.allocator,&bytes),save.Error.None) {return}
    testing.expect(t,core.count(&w.saved)==0 && inp.in_context(&w.contexts,hatch))
    if !testing.expect_value(t,save.restore(ref,&app,serial.writer_bytes(&bytes)),save.Error.None) {return}
    inp.input_contexts_restore(core.commands_of(ref),&w.saved,core.read(&w.seats),&w.contexts,nil)
    core.world_settle(ref)
    inp.input_contexts(core.ref(&w.entities),core.read(&w.seats),&w.runtime,&w.contexts,&w.requests,nil)
    driver:=inp.local_seat(&w.seats,0)
    loaded:=inp.body_of(&w.seats,driver)
    testing.expect(t,driver!=seat && loaded!=hatch && inp.in_context(&w.contexts,loaded))
    testing.expect(t,inp.in_context(&w.contexts,core.NONE))
    runtime:=core.ref(&w.runtime)
    testing.expect_value(t,inp.seat_runtime(runtime,driver).contexts,
        inp.Context_Stack{layers={0=VEHICLE_CONTEXT,1=MENU},count=2,modal=2})
    testing.expect_value(t,inp.seat_runtime(runtime,inp.local_seat(&w.seats,1)).contexts,
        inp.Context_Stack{layers={0=MAP,1=MENU},count=2,modal=2})
    testing.expect_value(t,core.count(&w.saved),0)
}
