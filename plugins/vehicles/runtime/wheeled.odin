package vehicles

import "core:math"
import "core:math/linalg"
import "mirai:core"
import inp "mirai:engine/input"
import mm "mirai:std/math"
import phys "plugins:physics/runtime"

// Solver-native wheeled vehicles: a chassis Rigid_Body with Wheeled_Vehicle, child Wheel entities
// positioned at their suspension mounts in chassis space, and optional Anti_Roll_Bar entities linking
// wheel pairs. Each grounded wheel owns a solver-native Tire_Joint updated via cylinder shape-casts
// (with raycast overlap fallback) and impulse carry-over across ground body swaps.

@(private) WHEEL_MIN_COSINE :: f32(0.25)
@(private) WHEEL_QUERY_MARGIN :: f32(0.05) // m extra travel beyond max_length to prevent contact chatter
@(private) WHEEL_CYLINDER_TO_AXLE :: mm.Quat(quaternion(x=0,y=0,z=-0.70710678,w=0.70710678)) // rotates +Y cylinder axis to +X wheel axle

@(component,replicated,description="A wheeled vehicle chassis driven by child Wheel entities and solver-native tire constraints.")
Wheeled_Vehicle :: struct {
    max_steer:f32 `mirai:"min=0,angle"`,             // maximum center steering angle (rad)
    steer_rate:f32 `mirai:"min=0,unit=rad/s"`,       // steering rate limit (rad/s); 0: instant
    max_lateral_accel:f32 `mirai:"min=0,unit=m/s^2"`, // speed-sensitive steering lateral acceleration cap; 0: none
    wheelbase:f32 `mirai:"min=0,unit=m"`,             // front-to-rear axle span for Ackermann steering; 0: auto from wheels
    track_width:f32 `mirai:"min=0,unit=m"`,           // left-to-right track width; 0: auto from wheels
    drive_force:f32 `mirai:"min=0,unit=N"`,           // total forward drive force at zero speed across driven wheels
    reverse_force:f32 `mirai:"min=0,unit=N"`,         // total reverse drive force at zero speed across driven wheels
    top_speed:f32 `mirai:"min=0,unit=m/s"`,           // forward speed where drive force fades to zero; 0: no fade
    reverse_speed:f32 `mirai:"min=0,unit=m/s"`,       // reverse speed where drive force fades to zero; 0: no fade
    brake_force:f32 `mirai:"min=0,unit=N"`,           // total service brake force across braked wheels
    handbrake_force:f32 `mirai:"min=0,unit=N"`,       // total parking/handbrake force across handbraked wheels
    roll_hertz:f32 `mirai:"min=0,unit=Hz"`,           // ground-normal roll stabilizer natural frequency; 0: disabled
    roll_damping_ratio:f32 `mirai:"min=0"`,           // roll stabilizer damping ratio
    max_roll_torque:f32 `mirai:"min=0,unit=N*m"`,     // roll stabilizer torque clamp
    smoothing:f32 `mirai:"min=0,unit=s"`,             // half-life for throttle/brake smoothing; 0: instant
    max_ground_angle:f32 `mirai:"min=0,angle"`,      // steepest contact normal angle accepted as ground (rad)
}

WHEELED_VEHICLE_DEFAULT :: Wheeled_Vehicle{
    max_steer=0.55,
    steer_rate=3.5,
    max_lateral_accel=12,
    drive_force=12000,
    reverse_force=8000,
    top_speed=35,
    reverse_speed=12,
    brake_force=20000,
    handbrake_force=24000,
    roll_hertz=1.5,
    roll_damping_ratio=0.8,
    max_roll_torque=8000,
    smoothing=0.08,
    max_ground_angle=1.05,
}

@(component,replicated,description="A wheel mounted under a Wheeled_Vehicle at its local Transform position (+Y up, +X axle, -Z forward), drawn on its suspension, steered and rolling with what hangs from it.")
Wheel :: struct {
    radius:f32 `mirai:"min=0.01,unit=m"`,
    half_width:f32 `mirai:"min=0,unit=m"`,
    max_length:f32 `mirai:"min=0.01,unit=m"`,      // maximum suspension travel from mount (m)
    rest_length:f32 `mirai:"min=0.01,unit=m"`,     // unloaded spring rest length (m)
    hertz:f32 `mirai:"min=0,unit=Hz"`,             // suspension natural frequency
    rebound_damping:f32 `mirai:"min=0"`,           // damping ratio during extension (rebound)
    bump_damping:f32 `mirai:"min=0"`,              // damping ratio during compression (bump)
    max_force:f32 `mirai:"min=0,unit=N"`,          // maximum upward suspension force
    stop_hertz:f32 `mirai:"min=0,unit=Hz"`,        // soft bottom-out bump stop frequency; 0: hard stop
    stop_damping:f32 `mirai:"min=0"`,              // soft bottom-out bump stop damping ratio
    lateral_friction:f32 `mirai:"min=0"`,
    rolling_friction:f32 `mirai:"min=0"`,
    rolling_resistance:f32 `mirai:"min=0"`,        // drag force / normal force
    force_height:f32 `mirai:"unit=m"`,             // height above contact along normal where friction applies to chassis
    steered:bool,
    driven:bool,
    braked:bool,
    handbraked:bool,
}

WHEEL_DEFAULT :: Wheel{
    radius=0.35,
    half_width=0.11,
    max_length=0.30,
    rest_length=0.30,
    hertz=1.8,
    rebound_damping=0.8,
    bump_damping=0.25,
    max_force=25000,
    stop_hertz=8,
    stop_damping=1.0,
    lateral_friction=1.1,
    rolling_friction=1.0,
    rolling_resistance=0.015,
    force_height=0.15,
    braked=true,
    handbraked=true,
}

@(component,replicated,description="Links the left and right Wheel of an axle to transfer suspension force against body roll: on a Wheeled_Vehicle, those of every axle; on a Wheel, its own and the one across; or the two it names.")
Anti_Roll_Bar :: struct {
    left_wheel:core.Entity,  // NONE: the one across right_wheel or, without either, those of the entity of the bar
    right_wheel:core.Entity, // NONE: likewise
    stiffness:f32 `mirai:"min=0,unit=N/m"`, // roll resistance force per meter of suspension length difference
}

ANTI_ROLL_BAR_DEFAULT :: Anti_Roll_Bar{stiffness=12000}

@(component,life="runtime",description="Runtime controls and telemetry of a Wheeled_Vehicle.")
Wheeled_State :: struct {
    wheelbase:f32 `mirai:"transient,readonly,unit=m"`,
    throttle:f32 `mirai:"transient,readonly"`,        // signed -1..1 (positive forward, negative reverse)
    brake:f32 `mirai:"transient,readonly"`,           // 0..1 service brake
    steer:f32 `mirai:"transient,readonly"`,           // signed -1..1 (positive right)
    handbrake:f32 `mirai:"transient,readonly"`,       // 0..1 parking/handbrake
    steer_angle:f32 `mirai:"transient,readonly,angle"`, // current center steering angle (rad)
    steer_limit:f32 `mirai:"transient,readonly,angle"`, // speed-sensitive maximum steer angle (rad)
    forward_speed:f32 `mirai:"transient,readonly,unit=m/s"`,
    grounded_wheels:i32 `mirai:"transient,readonly"`,
    roll_up:[3]f32 `mirai:"transient,readonly"`,      // averaged ground normal for roll stabilization
}

@(component,life="runtime",description="Runtime contact, suspension and force telemetry of a Wheel.")
Wheel_State :: struct {
    tuning_stamp:u64 `mirai:"transient"`,
    tire_joint:phys.Tire_Joint_Handle `mirai:"transient"`,
    ground_body:phys.Body_Handle `mirai:"transient"`,
    grounded:bool `mirai:"transient,readonly"`,
    saturated:bool `mirai:"transient,readonly"`,
    suspension_length:f32 `mirai:"transient,readonly,unit=m"`,
    steer_angle:f32 `mirai:"transient,readonly,angle"`,
    normal_force:f32 `mirai:"transient,readonly,unit=N"`,
    lateral_force:f32 `mirai:"transient,readonly,unit=N"`,
    rolling_force:f32 `mirai:"transient,readonly,unit=N"`,
    contact_point:[3]f32 `mirai:"transient,readonly"`,
    contact_normal:[3]f32 `mirai:"transient,readonly"`,
}

Chassis_Step :: struct {
    using state:Wheeled_State,
    chassis_body:phys.Body_Handle,
    driven,braked,handbraked:i32,
    min_z,max_z:f32,
    first_wheel:i32, // row of one of its Wheels, and Wheeled_Scratch.next_wheel the rest; -1: none
}

@(storage,life="transient")
Wheeled_Scratch :: struct {
    cars:core.Entity_Map(Chassis_Step),
    next_wheel:[dynamic]i32, // of the same chassis, by Wheel row; -1: the last
    anti_roll:[dynamic]f32, // N by Wheel row
}

// Speed-sensitive maximum center steering angle (rad) that keeps steady-state lateral acceleration
// bounded by max_lateral_accel.
wheel_speed_steer_limit :: proc "contextless" (max_steer,max_lateral_accel,wheelbase,forward_speed:f32) -> f32 {
    if !(max_steer>0) {return 0}
    if !(max_lateral_accel>0) || !(wheelbase>1e-4) {return max_steer}
    v2:=forward_speed*forward_speed
    if v2<=1e-4 {return max_steer}
    return min(max_steer,math.atan(wheelbase*max_lateral_accel/v2))
}

// Ackermann per-wheel steering angle (rad) for a wheel mounted at local lateral offset mount_x (m).
// Positive center_steer turns right (+X); inner wheel turns sharper than outer wheel.
wheel_ackermann_steer :: proc "contextless" (center_steer,wheelbase,mount_x:f32) -> f32 {
    abs_steer:=abs(center_steer)
    if abs_steer<1e-5 || !(wheelbase>1e-4) || abs(mount_x)<1e-5 {return center_steer}
    sine,cosine:=mm.sincos_det(min(abs_steer,0.49*math.PI))
    tan_steer:=sine/cosine
    if tan_steer<1e-5 {return center_steer}
    sign:f32=center_steer>=0?1:-1
    turn_radius:=wheelbase/tan_steer
    wheel_radius:=max(turn_radius-sign*mount_x,0.1*wheelbase)
    return sign*math.atan(wheelbase/wheel_radius)
}

@(private)
wheel_contact_radius :: proc "contextless" (radius,half_width:f32,normal,axle:[3]f32) -> f32 {
    ca:=clamp(abs(linalg.dot(normal,axle)),0,1)
    sa:=math.sqrt(max(1-ca*ca,0))
    return radius*sa+half_width*ca
}

// The span of the wheels of a car along its Z (m), when its Wheeled_Vehicle does not give it.
@(private)
wheelbase_of :: proc "contextless" (vehicle:Wheeled_Vehicle,min_z,max_z:f32) -> f32 {
    if vehicle.wheelbase>0 {return vehicle.wheelbase}
    span:=max_z-min_z
    return span if span>=1e-3 else 2.5
}

// The length of a suspension from its mount in the world to a wheel that rests at point.
@(private)
wheel_length :: proc "contextless" (mount,up,axle,point,normal:[3]f32,wheel:Wheel) -> f32 {
    cosine:=max(linalg.dot(up,normal),WHEEL_MIN_COSINE)
    return clamp((linalg.dot(mount-point,normal)-wheel_contact_radius(wheel.radius,wheel.half_width,normal,axle))/cosine,0,wheel.max_length)
}

// The input context of the actions of a car, which bind the controls of VEHICLE_CONTEXT otherwise: the
// Mount at its wheel puts the seat of its rider in it.
@(name="car") CAR_CONTEXT : inp.Input_Context : 9

// What a seat drives a Wheeled_Vehicle with, in CAR_CONTEXT.
@(actions)
Wheeled_Action :: enum u8 {Drive,Turn,Handbrake}

// Drive accelerates forward, and backward it brakes and then reverses.
wheeled_action_defaults :: proc "contextless" () -> [Wheeled_Action]inp.Action_Bindings {
    defaults:=[Wheeled_Action]inp.Action_Bindings{
        .Drive=inp.axis(.S,.W,.Right_Trigger),
        .Turn=inp.axis(.A,.D,.Left_X),
        .Handbrake=inp.button(.Space,.South),
    }
    defaults[.Drive].bindings[2]=inp.binding_gamepad_axis(.Left_Trigger,-1)
    for &action in defaults {action.input_context=CAR_CONTEXT}
    return defaults
}

// Writes Move_Input for each seated Wheeled_Vehicle from CAR_CONTEXT actions.
@(step="fixed",stage="input",after="camera_drive")
wheeled_vehicles_input :: proc(
    wheeled:core.Owned(Wheeled_Vehicle,.Read),moves:^core.Table(inp.Move_Input),
    actions:inp.Input_Of(Wheeled_Action),
) {
    cars:=core.rows(wheeled)
    for e,_ in core.each(&cars) {
        seat:=inp.driver_of(actions.state,e)
        if seat==core.NONE {continue}
        move:=core.edit(moves,e)
        if move==nil || move.frame!=.Body {continue}
        move.move={inp.seat_value(actions,seat,.Turn),1 if inp.seat_down(actions,seat,.Handbrake) else 0,-inp.seat_value(actions,seat,.Drive)}
    }
}

@(params)
Wheeled_View :: struct {
    moves:^core.Table(inp.Move_Input,.Read),
    locals:^core.Table(core.Transform,.Read),
    parents:^core.Table(core.Parent,.Read),
    scratch:^Wheeled_Scratch,
}

// Queries ground contact for each Wheel, updates solver-native Tire_Joints, applies Anti_Roll_Bar
// biases and queues ground-normal roll stabilization torques before physics_step.
@(step="fixed",stage="simulate",after="physics_prepare",before="physics_step")
wheeled_vehicles_simulate :: proc(
    wheeled:core.Owned(Wheeled_Vehicle,.Read),
    wheeled_states:^core.Table(Wheeled_State),
    wheels:^core.Table(Wheel,.Read),
    wheel_states:^core.Table(Wheel_State),
    anti_roll_bars:^core.Table(Anti_Roll_Bar,.Read),
    view:Wheeled_View,
    physics:^phys.Physics_State,
    requests:^phys.Body_Requests,
    time:core.Time,
    problems:^core.Problems,
) {
    cars:=&view.scratch.cars
    core.entity_map_clear(cars)
    // Remove stale derived rows and destroy orphaned tire joints.
    for row:=core.count(wheeled_states)-1;row>=0;row-=1 {
        e:=core.entity_at(wheeled_states,row)
        if _,ok:=core.get(wheeled,e);!ok {core.remove(wheeled_states,e)}
    }
    for row:=core.count(wheel_states)-1;row>=0;row-=1 {
        e:=core.entity_at(wheel_states,row)
        if !core.has(wheels,e) {
            ws:=core.at(wheel_states,row)
            if ws.tire_joint!={} {phys.tire_joint_destroy(physics,ws.tire_joint)}
            core.remove(wheel_states,e)
        }
    }
    dt:=time.dt
    if !(dt>0) || !time.playing || physics==nil || !physics.ready {return}
    phys_ref:=core.ref(physics)
    gravity:=phys.gravity(phys_ref)
    world_up:=[3]f32{0,1,0}
    if g_len:=linalg.length(gravity);g_len>1e-4 {world_up=-gravity/g_len}

    // Pass 1: only owned, dynamic chassis take part in contact and control.
    if resize(&view.scratch.anti_roll,core.count(wheels))!=nil || resize(&view.scratch.next_wheel,core.count(wheels))!=nil {
        core.report(problems,core.NONE,"vehicles.memory",
            "out of memory for wheel forces; free memory")
        return
    }
    owned:=core.rows(wheeled)
    for e,_ in core.each(&owned) {
        body_h:=phys.body_of(phys_ref,e)
        body,ok:=phys.body_info(phys_ref,body_h)
        if !ok || body.type!=.Dynamic {
            if core.has(wheeled_states,e) {core.remove(wheeled_states,e)}
            continue
        }
        state,_:=core.get(wheeled_states,e)
        if _,made:=core.entity_map_put(cars,e,Chassis_Step{
            state=state,chassis_body=body_h,min_z=max(f32),max_z=-max(f32),first_wheel=-1,
        });!made {
            core.report(problems,e,"vehicles.memory","out of memory for chassis; free memory")
            return
        }
    }
    for row in 0..<core.count(wheels) {
        we:=core.entity_at(wheels,row)
        _,vs:=wheel_chassis(view,we)
        if vs==nil {
            if ws,ok:=core.get(wheel_states,we);ok {
                phys.tire_joint_destroy(physics,ws.tire_joint)
                core.remove(wheel_states,we)
            }
            continue
        }
        wheel:=core.at(wheels,row)
        if wheel.driven {vs.driven+=1}
        if wheel.braked {vs.braked+=1}
        if wheel.handbraked {vs.handbraked+=1}
        local,_:=core.get(view.locals,we)
        vs.min_z=min(vs.min_z,local.position.z)
        vs.max_z=max(vs.max_z,local.position.z)
        view.scratch.next_wheel[row],vs.first_wheel=vs.first_wheel,i32(row)
    }
    for &st,i in cars.values {
        e:=cars.entities[i]
        vehicle,_:=core.get(wheeled,e)
        body,_:=phys.body_info(phys_ref,st.chassis_body)
        fwd:=mm.quat_forward(body.pose.rotation)
        forward_speed:=linalg.dot(body.linear,fwd)
        st.wheelbase=wheelbase_of(vehicle,st.min_z,st.max_z)
        move,_:=core.get(view.moves,e)
        asked:=move_controls(move,body.pose.rotation)
        req_throttle:f32
        req_brake:f32
        if asked.throttle>0 {
            if forward_speed< -0.5 {req_brake=asked.throttle} else {req_throttle=asked.throttle}
        } else if asked.throttle<0 {
            if forward_speed>0.5 {req_brake=-asked.throttle} else {req_throttle=asked.throttle}
        }
        req_handbrake:=clamp(asked.rise,0,1)
        closed:f32=1
        if vehicle.smoothing>0 {closed=1-mm.exp_det(-math.LN2*dt/vehicle.smoothing)}
        next:=st.state
        next.throttle+=(req_throttle-next.throttle)*closed
        next.brake+=(req_brake-next.brake)*closed
        next.steer+=(asked.steer-next.steer)*closed
        next.handbrake+=(req_handbrake-next.handbrake)*closed
        next.forward_speed=forward_speed
        next.steer_limit=wheel_speed_steer_limit(vehicle.max_steer,vehicle.max_lateral_accel,st.wheelbase,forward_speed)
        target_steer:=clamp(asked.steer,-1,1)*next.steer_limit
        if vehicle.steer_rate>0 {
            max_delta:=vehicle.steer_rate*dt
            next.steer_angle+=clamp(target_steer-next.steer_angle,-max_delta,max_delta)
        } else {
            next.steer_angle=target_steer
        }
        next.steer_angle=clamp(next.steer_angle,-next.steer_limit,next.steer_limit)
        next.grounded_wheels=0
        next.roll_up={}
        if !body.awake && (abs(req_throttle)>1e-3 || abs(asked.steer)>1e-3 || abs(req_handbrake-st.handbrake)>1e-3) {
            phys.body_wake(physics,st.chassis_body)
        }
        st.state=next
    }

    // Pass 2: wheel shape-cast queries and Tire_Joint creation / contact updates.
    for row in 0..<core.count(wheels) {
        we:=core.entity_at(wheels,row)
        wheel:=core.at(wheels,row)
        chassis,vs:=wheel_chassis(view,we)
        if vs==nil {continue}
        vehicle,_:=core.get(wheeled,chassis)
        chassis_body:=vs.chassis_body
        body,_:=phys.body_info(phys_ref,chassis_body)
        local,_:=core.get(view.locals,we)
        mount_pos:=local.position
        mount_rot:=local.rotation==0?mm.QUAT_IDENTITY:local.rotation
        ws:=core.staged(wheel_states,we)
        if ws==nil {
            if !core.add(wheel_states,we,Wheel_State{suspension_length=wheel.max_length}) {
                core.report(problems,we,"vehicles.memory","out of memory for wheel state; free memory")
                continue
            }
            ws=core.staged(wheel_states,we)
        }
        view.scratch.anti_roll[row]=0
        steer_angle:=wheel.steered?wheel_ackermann_steer(vs.steer_angle,vs.wheelbase,mount_pos.x):0
        local_wheel_q:=mount_rot*mm.quat_axis_angle({0,1,0},-steer_angle)
        world_wheel_q:=body.pose.rotation*local_wheel_q
        up:=mm.quat_rotate(world_wheel_q,{0,1,0})
        axle:=mm.quat_rotate(world_wheel_q,{1,0,0})
        mount_world:=body.pose.position+mm.quat_rotate(body.pose.rotation,mount_pos)

        ts,joint_valid:=phys.tire_joint_state(phys_ref,ws.tire_joint)
        if joint_valid && ts.body_b==chassis_body {
            ws.normal_force=ts.normal_force
            ws.lateral_force=ts.lateral_force
            ws.rolling_force=ts.rolling_force
            ws.saturated=ts.saturated
        } else if ws.tire_joint!={} {
            phys.tire_joint_destroy(physics,ws.tire_joint)
            ws^={suspension_length=wheel.max_length}
            joint_valid=false
        }
        tuning_stamp:=core.stamp(wheels,row)

        // Sleep optimization: an asleep chassis with an active tire joint skips redundant casts.
        if !body.awake && joint_valid && ws.grounded && ws.tuning_stamp==tuning_stamp &&
           abs(steer_angle-ws.steer_angle)<1e-4 {
            ws.steer_angle=steer_angle
            vs.grounded_wheels+=1
            vs.roll_up+=ws.contact_normal
            continue
        }

        hit,hit_ok:=wheel_query_ground(phys_ref,chassis,chassis_body,mount_world,world_wheel_q,up,wheel,vehicle.max_ground_angle)
        ws.steer_angle=steer_angle
        if hit_ok {
            if !joint_valid {
                desc:=wheel_tire_desc(wheel,hit.body,chassis_body,phys.body_world_to_local(phys_ref,hit.body,hit.point),hit.normal,mount_pos,local_wheel_q)
                ws.tire_joint=phys.tire_joint_create(physics,desc)
                ws.tuning_stamp=tuning_stamp
            } else {
                _=phys.tire_joint_set_contact(physics,ws.tire_joint,hit.body,hit.point,hit.normal)
                _=phys.tire_joint_set_frame_b(physics,ws.tire_joint,mount_pos,local_wheel_q)
                if ws.tuning_stamp!=tuning_stamp {
                    desc:=wheel_tire_desc(wheel,hit.body,chassis_body,{},hit.normal,mount_pos,local_wheel_q)
                    if phys.tire_joint_set_tuning(physics,ws.tire_joint,desc) {
                        ws.tuning_stamp=tuning_stamp
                    }
                }
            }
            ws.grounded=ws.tire_joint!={}
            ws.ground_body=hit.body
            ws.suspension_length=wheel_length(mount_world,up,axle,hit.point,hit.normal,wheel)
            ws.contact_point=hit.point
            ws.contact_normal=hit.normal
            if ws.grounded {
                vs.grounded_wheels+=1
                vs.roll_up+=hit.normal
            }
        } else {
            phys.tire_joint_destroy(physics,ws.tire_joint)
            ws^={suspension_length=wheel.max_length,steer_angle=steer_angle}
        }
    }

    // Pass 3: anti-roll bars transfer suspension force between paired grounded wheels.
    for row in 0..<core.count(anti_roll_bars) {
        bar:=core.at(anti_roll_bars,row)
        if !(bar.stiffness>0) {continue}
        if bar.left_wheel!=core.NONE && bar.right_wheel!=core.NONE {
            anti_roll_link(view,wheels,wheel_states,core.row_of(wheels,bar.left_wheel),core.row_of(wheels,bar.right_wheel),bar.stiffness)
            continue
        }
        e:=core.entity_at(anti_roll_bars,row)
        named:=bar.left_wheel if bar.left_wheel!=core.NONE else bar.right_wheel
        if named==core.NONE && core.has(wheels,e) {named=e}
        if named!=core.NONE {
            if one:=core.row_of(wheels,named);one>=0 {
                anti_roll_link(view,wheels,wheel_states,one,wheel_across(view,wheels,one),bar.stiffness)
            }
        } else if car:=core.entity_map_get(cars,e);car!=nil {
            for one:=car.first_wheel;one>=0;one=view.scratch.next_wheel[one] {
                local,_:=core.get(view.locals,core.entity_at(wheels,int(one)))
                if local.position.x<0 {anti_roll_link(view,wheels,wheel_states,int(one),wheel_across(view,wheels,int(one)),bar.stiffness)}
            }
        } else if !core.has(wheeled.table,e) {
            core.report(problems,e,"vehicles.anti_roll_bar","its Anti_Roll_Bar links no wheels: put it on a Wheeled_Vehicle for all of its axles or on a Wheel for that of the wheel, or name left_wheel and right_wheel")
        }
    }

    // Pass 4: split drive/brake forces and write controls into each grounded Tire_Joint.
    for row in 0..<core.count(wheels) {
        we:=core.entity_at(wheels,row)
        ws,_:=core.peek(wheel_states,we)
        if !ws.grounded || ws.tire_joint=={} {continue}
        chassis,vs:=wheel_chassis(view,we)
        if vs==nil {continue}
        vehicle,_:=core.get(wheeled,chassis)
        wheel:=core.at(wheels,row)
        driven_n,braked_n,handbraked_n:=vs.driven,vs.braked,vs.handbraked
        drive_f:f32
        if wheel.driven && driven_n>0 {
            drive_cut:=1-clamp(vs.handbrake,0,1)
            if vs.throttle>0 {
                fade:f32=1
                if vehicle.top_speed>0 {fade=clamp(1-max(vs.forward_speed,0)/vehicle.top_speed,0,1)}
                drive_f=(vehicle.drive_force/f32(driven_n))*vs.throttle*fade*drive_cut
            } else if vs.throttle<0 {
                fade:f32=1
                if vehicle.reverse_speed>0 {fade=clamp(1-max(-vs.forward_speed,0)/vehicle.reverse_speed,0,1)}
                drive_f=(vehicle.reverse_force/f32(driven_n))*vs.throttle*fade*drive_cut
            }
        }
        brake_f:f32
        if wheel.braked && braked_n>0 && vs.brake>0 {
            brake_f+=(vehicle.brake_force/f32(braked_n))*vs.brake
        }
        if wheel.handbraked && handbraked_n>0 && vs.handbrake>0 {
            brake_f+=(vehicle.handbrake_force/f32(handbraked_n))*vs.handbrake
        }
        _=phys.tire_joint_set_controls(physics,ws.tire_joint,drive_f,max(brake_f,0),
                                       view.scratch.anti_roll[row])
    }

    // Pass 5: ground-normal roll stabilizer torque (roll about forward axis only; pitch remains free).
    for &vs,i in cars.values {
        e:=cars.entities[i]
        vehicle,_:=core.get(wheeled,e)
        if vs.grounded_wheels>0 && linalg.length2(vs.roll_up)>1e-6 {
            vs.roll_up=linalg.normalize(vs.roll_up)
        } else {
            vs.roll_up=world_up
        }
        if before,ok:=core.get(wheeled_states,e);!ok {
            if !core.add(wheeled_states,e,vs.state) {
                core.report(problems,e,"vehicles.memory",
                    "out of memory for wheeled vehicle state; free memory")
            }
        } else if before!=vs.state {
            core.edit(wheeled_states,e)^=vs.state
        }
        if !(vehicle.roll_hertz>0) || !(vehicle.max_roll_torque>0) || vs.grounded_wheels==0 {continue}
        body,ok:=phys.body_info(phys_ref,vs.chassis_body)
        if !ok || body.type!=.Dynamic || !body.awake {continue}
        fwd:=mm.quat_forward(body.pose.rotation)
        up:=mm.quat_rotate(body.pose.rotation,{0,1,0})
        target_up:=vs.roll_up-fwd*linalg.dot(vs.roll_up,fwd)
        if linalg.length2(target_up)<=1e-6 {continue}
        target_up=linalg.normalize(target_up)
        roll_err:=math.atan2(linalg.dot(linalg.cross(up,target_up),fwd),linalg.dot(up,target_up))
        roll_rate:=linalg.dot(body.angular,fwd)
        omega:=2*math.PI*vehicle.roll_hertz
        alpha:=omega*omega*roll_err-2*vehicle.roll_damping_ratio*omega*roll_rate
        torque:=vehicle_torque(body,fwd*alpha)
        magnitude:=linalg.length(torque)
        if magnitude>vehicle.max_roll_torque {torque*=vehicle.max_roll_torque/magnitude}
        if magnitude>1e-4 {phys.apply_torque(requests,e,torque)}
    }
}

// Moves the load of an axle from the wheel whose suspension is longer to the other. Rows of Wheel; -1: none.
@(private)
anti_roll_link :: proc(view:Wheeled_View,wheels:^core.Table(Wheel,.Read),wheel_states:^core.Table(Wheel_State),a,b:int,stiffness:f32) {
    if a<0 || b<0 {return}
    one,other:=core.entity_at(wheels,a),core.entity_at(wheels,b)
    from,_:=core.peek(wheel_states,one)
    to,_:=core.peek(wheel_states,other)
    if !from.grounded || !to.grounded {return}
    one_parent,_:=core.get(view.parents,one)
    other_parent,_:=core.get(view.parents,other)
    if one_parent.entity!=other_parent.entity {return}
    force:=(from.suspension_length-to.suspension_length)*stiffness
    view.scratch.anti_roll[a]-=force
    view.scratch.anti_roll[b]+=force
}

// The row of the wheel across the car from another, on its axle: of those on the other side, the nearest
// to where the car mirrors it, less than half its radius away. -1: none.
@(private)
wheel_across :: proc(view:Wheeled_View,wheels:^core.Table(Wheel,.Read),row:int) -> int {
    _,car:=wheel_chassis(view,core.entity_at(wheels,row))
    if car==nil {return -1}
    local,_:=core.get(view.locals,core.entity_at(wheels,row))
    mirrored:=[3]f32{-local.position.x,local.position.y,local.position.z}
    across,nearest:=-1,0.5*core.at(wheels,row).radius
    for other:=car.first_wheel;other>=0;other=view.scratch.next_wheel[other] {
        mount,_:=core.get(view.locals,core.entity_at(wheels,int(other)))
        if !(mount.position.x*mirrored.x>0) {continue}
        if away:=linalg.distance(mount.position,mirrored);away<nearest {across,nearest=int(other),away}
    }
    return across
}

@(private)
wheel_query_ground :: proc(
    phys_ref:core.Ref(phys.Physics_State),
    chassis:core.Entity,
    chassis_body:phys.Body_Handle,
    mount_world:[3]f32,
    world_wheel_q:mm.Quat,
    up:[3]f32,
    wheel:Wheel,
    max_ground_angle:f32,
) -> (hit:phys.Hit,ok:bool) {
    min_cos:=max(mm.cos_det(clamp(max_ground_angle,0,0.49*math.PI)),WHEEL_MIN_COSINE)
    lift:=max(wheel.radius*0.5,0.05)
    reach:=lift+wheel.max_length+WHEEL_QUERY_MARGIN
    origin:=mount_world+up*lift
    cyl_q:=world_wheel_q*WHEEL_CYLINDER_TO_AXLE
    shape:phys.Sweep_Shape=wheel.half_width>1e-3?phys.Cylinder{radius=wheel.radius,half_height=wheel.half_width}:phys.Sphere{radius=wheel.radius}
    hit,ok=phys.sweep(phys_ref,shape,origin,cyl_q,-up,reach,chassis)
    // Fall back to a center raycast if the swept shape started embedded or hit a steep vertical wall.
    need_ray:=!ok || hit.distance<=1e-5 || hit.body==chassis_body || linalg.dot(hit.normal,up)<min_cos
    if need_ray {
        ray_origin:=mount_world+up*(lift+wheel.radius)
        ray_reach:=reach+2*wheel.radius
        ray_hit,ray_ok:=phys.raycast(phys_ref,ray_origin,-up,ray_reach,chassis)
        if ray_ok && ray_hit.body!={} && ray_hit.body!=chassis_body && linalg.dot(ray_hit.normal,up)>=min_cos {
            // Confirm the ray contact lies within the wheel's maximum reach.
            travel:=linalg.dot(mount_world-ray_hit.point,up)-wheel.radius
            if travel<=wheel.max_length+WHEEL_QUERY_MARGIN {return ray_hit,true}
        }
        if !ok || hit.distance<=1e-5 || hit.body==chassis_body || linalg.dot(hit.normal,up)<min_cos {return {},false}
    }
    if hit.body=={} || hit.body==chassis_body {return {},false}
    return hit,true
}

@(private)
wheel_tire_desc :: proc "contextless" (
    wheel:Wheel,
    body_a,body_b:phys.Body_Handle,
    local_point_a,normal,mount_pos:[3]f32,
    local_wheel_q:mm.Quat,
) -> phys.Tire_Joint_Desc {
    return {
        body_a=body_a,
        body_b=body_b,
        local_point_a=local_point_a,
        normal=normal,
        frame_b={mount_pos,local_wheel_q},
        radius=wheel.radius,
        half_width=wheel.half_width,
        max_length=wheel.max_length,
        rest_length=wheel.rest_length,
        hertz=wheel.hertz,
        damping_ratio=wheel.rebound_damping,
        bump_damping_ratio=wheel.bump_damping,
        max_suspension_force=wheel.max_force,
        stop_hertz=wheel.stop_hertz,
        stop_damping_ratio=wheel.stop_damping,
        lateral_friction=wheel.lateral_friction,
        rolling_friction=wheel.rolling_friction,
        rolling_resistance=wheel.rolling_resistance,
        force_height=wheel.force_height,
    }
}

@(private)
wheel_chassis :: proc(view:Wheeled_View,wheel:core.Entity) -> (core.Entity,^Chassis_Step) {
    parent,_:=core.get(view.parents,wheel)
    return parent.entity,core.entity_map_get(&view.scratch.cars,parent.entity)
}
