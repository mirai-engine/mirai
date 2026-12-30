package multiplayer

import "core:math"
import "core:math/linalg"
import "core:testing"
import "mirai:std/serial"
import "mirai:core"
import cam "mirai:engine/camera"
import inp "mirai:engine/input"
import "mirai:engine/render"
import "mirai:engine/volume"
import "mirai:host"
import wire "mirai:net"
import mm "mirai:std/math"
import "mirai:transport"
import loco "plugins:locomotion/runtime"
import phys "plugins:physics/runtime"

@(private)
@(test_world)
Sub_World :: struct {
    using world:Test_World,
    using net:Net_Test_Tables,
    walks:core.Table(loco.Walk),
    swims:core.Table(loco.Swim),
    flights:core.Table(loco.Fly),
    states:core.Table(loco.Locomotion_State),
    paces:core.Table(core.Own_Pace),
    wishes:loco.Locomotion_Requests,
    changes:loco.Locomotion_Events,
    run:inp.Run_Players,
    slots:inp.Slot_Views,
    propagation:core.Propagation,
    jumps:core.Jumps,
    cameras:core.Table(render.Camera),
    follows:core.Table(cam.Camera_Follow),
    lenses:core.Table(cam.Camera_Follow_State),
    shown:cam.Cameras,
    actions:inp.Frame_Actions,
    look:cam.Camera_Input,
    modes:cam.Camera_Changes,
    shakes:cam.Camera_Shakes,
    modifiers:cam.Camera_Modifiers,
    queries:core.World_Queries,
}

@(private="file")
Sub_End :: struct {
    w:Sub_World,
    info:^core.World_Info,
    app:host.App,
    session:Net_Session,
    physics:phys.Test_Physics_Host,
    problems:core.Problems,
    hull,diver,eye:core.Entity,
}

// Two seconds up to 11 m/s, three at cruise, then slow to 1 m/s for the airlock.
// Heading and pitch vary with distance on the same route during replay.
@(private="file")
sub_course :: proc(tick:u64) -> (position:[3]f32,rotation:mm.Quat) {
    t:=max(f32(tick)-120,0)/60
    up,down:=min(t,2),clamp(t-5,0,2)
    d:=2.75*up*up+11*max(t-2,0)-2.5*down*down-10*max(t-7,0)
    yaw,pitch:=d/80,-0.1*math.sin(d/18)
    return {80*(math.cos(yaw)-1),-0.25+1.8*(math.cos(d/18)-1),-80*math.sin(yaw)},
        mm.quat_axis_angle({0,1,0},yaw)*mm.quat_axis_angle({1,0,0},pitch)
}

// Change coordinates without moving the capsule or resetting its velocity.
@(private="file")
deck_frame :: proc(
    parents:^core.Table(core.Parent),locals:^core.Table(core.Transform),
    diver,next:core.Entity,
) -> bool {
    old,_:=core.get(parents,diver)
    if old.entity==next {return true}
    world:=core.world_of(locals,parents,diver) or_return
    local:=core.local_under(locals,parents,next,world) or_return
    if next==core.NONE {
        core.remove(parents,diver)
    } else if !core.add(parents,diver,core.Parent{entity=next}) {return false}
    core.edit(locals,diver)^=core.from_math(local)
    return true
}

@(private="file")
sub_parent :: proc(w:^Sub_World,end:^Sub_End) {
    state,ready:=core.get(&w.states,end.diver)
    if !ready {return}
    next:=state.mode==loco.MODE_SWIMMING?core.NONE:end.hull
    if core.parent_of(core.ref(&w.hierarchy),end.diver)==next {return}
    if !deck_frame(&w.parents,&w.transforms,end.diver,next) {
        core.report(&end.problems,end.diver,"test.airlock","could not change the diver's frame")
    }
    core.settle(end.info,w,nil)
    core.hierarchy_settle(&w.hierarchy,core.read(&w.parents),&w.entities)
}

@(private="file")
sub_fixed :: proc(world,shared,editor,application:rawptr) {
    w,end:=cast(^Sub_World)world,cast(^Sub_End)shared
    app:=cast(^host.App)application
    s,info,e:=&end.session,end.info,end.diver
    ref:=core.world_ref(w,info)
    core.revisions_moved(w.storage_revisions[:])
    net_tick_head(ref,app,s,&w.remote,nil,nil,&end.problems)
    core.settle(info,w,nil)
    // Apply the frame of the received mode before consuming its pose, including on replay.
    sub_parent(w,end)
    phys.physics_pose_targets(&w.state,core.read(&w.replicas),&w.transforms,core.read(&w.parents),
        core.read(&w.rigids),core.read(&w.characters))
    net_seats({entities=&w.entities},&w.seats,&w.nets,&w.players,&w.seat_runtime,&w.absents,&w.disabled,
        &w.objects,&w.transforms,nil,core.read(&w.links),core.read(&w.remotes),
        core.ref(&w.bindings),core.ref(&w.seat_state),core.ref(&w.remote),core.ref(&w.network),{},{},w.time)
    core.settle(info,w,nil)
    inp.input_seat_index(core.ref(&w.entities),core.read(&w.seats),&w.seat_state,nil)
    net_input_take(s,core.read(&w.seats),&w.seat_runtime,w.time)
    inp.input_seats({entities=&w.entities},app,&w.seats,&w.seat_state,&w.run,&w.seat_runtime,
        w.input,core.ref(&w.slots),core.ref(&w.bindings),core.ref(&w.network),nil,w.time)
    net_input_delay(s,core.read(&w.seats),&w.seat_runtime,&w.cursors,&w.move_inputs,core.ref(&w.bindings),
        w.time,&end.problems)
    core.settle(info,w,nil)
    core.hierarchy_settle(&w.hierarchy,core.read(&w.parents),&w.entities)
    if target,has:=core.get(&w.replicas,end.hull);!has || !target.follow {
        position,rotation:=sub_course(w.time.tick)
        phys.move_kinematic(&w.requests,end.hull,position,rotation)
    }
    seat:=inp.driver_of(core.ref(&w.seat_state),e)
    if seat!=core.NONE && core.owned(core.read(&w.remotes),e) {
        push:=inp.seat_action(core.ref(&w.seat_runtime),seat,NET_TEST_PUSH).value
        hull,_:=core.get(&w.transforms,end.hull)
        core.edit(&w.move_inputs,e).move=mm.quat_rotate(hull.rotation,{push,0,0})
    }
    // Exercise a correction at cruise even when both ends predict the same support motion.
    if w.network.role==.Server && w.time.tick==270 {loco.set_jump_scale(&w.wishes,e,0.75)}
    loco.locomotion_prepare(core.read(&w.characters),core.read(&w.colliders),&w.states,&w.moves,
        core.read(&w.remotes),core.read(&w.walks),core.read(&w.flights),core.read(&w.swims),
        &w.wishes,w.time,&end.problems)
    core.settle(info,w,nil)
    loco.locomotion_step(core.read(&w.characters),core.read(&w.colliders),&w.states,&w.moves,&w.move_inputs,
        core.read(&w.walks),core.read(&w.flights),core.read(&w.swims),
        core.read(&w.character_states),core.read(&w.bodies),core.read(&w.transforms),
        core.read(&w.parents),core.read(&w.remotes),
        core.ref(&w.state),core.ref(&w.body_places),core.read(&w.paces),{},w.time,
        core.CLOCK_DEFAULT,&end.problems)
    core.settle(info,w,nil)
    phys.test_step(&w.physics,&end.physics,w.time.dt,w.time.resimulating)
    core.settle(info,w,nil)
    clear(&w.changes.queue.items)
    loco.locomotion_settle(&w.states,core.read(&w.characters),core.read(&w.walks),
        core.read(&w.swims),core.read(&w.character_states),core.read(&w.remotes),
        &w.changes,w.time,app,&end.problems)
    core.settle(info,w,nil)
    // Publish this tick's pose in the frame of its settled mode.
    sub_parent(w,end)
    core.transforms_propagate(core.read(&w.transforms),core.ref(&w.hierarchy),&w.worlds,
        &w.propagation,&w.jumps,w.frame)
    core.settle(info,w,nil)
    net_tick_tail(ref,s,&w.outbox,&w.made,&end.problems)
}

@(private="file")
sub_scene :: proc(end:^Sub_End,server:bool) {
    w:=&end.w
    w.frame.phase=.Fixed
    end.physics.gravity={0,-9.81,0}
    end.hull,end.diver=core.create(&w.entities),core.create(&w.entities)
    sea,room:=core.create(&w.entities),core.create(&w.entities)
    core.add(&w.fluids,sea,phys.Fluid{density=1000})
    core.add(&w.volumes,sea,volume.plane())
    core.add(&w.transforms,sea,core.Transform{{0,10,0},1,1})
    core.add(&w.fluids,room,phys.Fluid{priority=1})
    core.add(&w.volumes,room,volume.box({3,2,10}))
    core.add(&w.transforms,room,core.Transform{{0,1.5,0},1,1})
    core.add(&w.parents,room,core.Parent{entity=end.hull})
    hull,e:=end.hull,end.diver
    core.add(&w.identities,hull,core.Id{11})
    core.add(&w.transforms,hull,core.Transform{{0,-0.25,0},1,1})
    core.add(&w.rigids,hull,phys.RIGID_BODY_KINEMATIC)
    core.add(&w.colliders,hull,phys.collider_box({5,0.25,12}))
    core.add(&w.identities,e,core.Id{12})
    core.add(&w.parents,e,core.Parent{entity=hull})
    core.add(&w.transforms,e,core.Transform{{0,0.25,0},1,1})
    core.add(&w.characters,e,phys.character_default())
    core.add(&w.colliders,e,phys.collider_character())
    core.add(&w.walks,e,loco.WALK_DEFAULT)
    core.add(&w.swims,e,loco.SWIM_DEFAULT)
    core.add(&w.move_inputs,e,inp.Move_Input{})
    if server {
        core.add(&w.objects,hull,net_test_replicate(.Always,radius=13))
        core.add(&w.objects,e,net_test_replicate(.Always))
    }
    core.settle(end.info,w,nil)
    core.hierarchy_settle(&w.hierarchy,core.read(&w.parents),&w.entities)
}

@(test)
a_diver_walks_a_turning_submarine_and_swims_out_and_back_under_latency :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    info,ok:=test_info(t,Sub_World)
    if !ok {return}
    defer test_info_destroy(&info)
    info.loops[.Game][.Fixed]=sub_fixed
    network:transport.Sim_Network
    ready:=transport.sim_init(&network,3,91)
    if !testing.expect(t,ready) {return}
    defer transport.sim_destroy(&network)
    ends:=new([3]Sub_End)
    defer free(ends)
    for &end,i in ends {
        w:=&end.w
        if !testing.expect(t,net_test_init(w,&info)) {return}
        end.info=&info
        end.app={info=&info,allocator=context.allocator,tick_dt=1.0/60,shared=&end}
        sub_scene(&end,i==0)
        if i==1 {
            end.eye=core.create(&w.entities)
            core.add(&w.parents,end.eye,core.Parent{entity=end.diver})
            core.add(&w.transforms,end.eye,core.TRANSFORM_IDENTITY)
            core.add(&w.cameras,end.eye,render.CAMERA_DEFAULT)
            core.add(&w.follows,end.eye,cam.camera_preset(.First_Person).follow)
            core.settle(&info,w,nil)
        }
        // Keep the support predicted for the two-second airlock crossing.
        settings:=Net_Settings{max_objects=8,predicted_capacity=8,resimulate_budget=600,
            replication={history_seconds=0.25},critical_ticks=120}
        if !testing.expect(t,net_test_session(&end.session,w,&info,&end.app,&network,i,
            i==0?.Server:.Client,settings=settings)) {return}
        end.session.problems=&end.problems
        network.endpoints[i].line.conditions={latency=0.03}
    }
    defer for &end in ends {
        session_destroy(&end.session)
        host.app_world_scratch_free(&end.app)
        delete(end.app.worlds)
        phys.test_host_destroy(&end.physics)
        core.world_destroy(&info,.World,&end.w)
    }
    // The driver submits input five ticks ahead. Sample the spectator on integral server
    // ticks, three ticks behind (clock_interpolation_tick samples the end of the tick).
    offsets:=[3]int{0,5,-4}
    Sample :: struct {world,local,hull:[3]f32,mode:loco.Locomotion_Mode}
    samples:=[3][800]Sample{}
    wet,boarded:[3]int
    start:Net_Stats
    peak_speed,dive,turn,pitch,walked,eye_error:f32
    for tick in 1..<780 {
        if tick==1 || tick==30 {
            client:=&ends[tick==1?1:2]
            error:=wire.host_connect(&client.session.host,transport.address_memory(0))
            if !testing.expect_value(t,error,wire.Error.None) {return}
        }
        now:=f64(tick)/60
        network.now=now
        for &end in ends {wire.host_update(&end.session.host,now)}
        for &end,i in ends {
            w,s:=&end.w,&end.session
            ref:=core.world_ref(w,&info)
            s.now=now
            if tick+offsets[i]<1 {continue}
            w.time.tick=u64(tick+offsets[i])
            if i==0 {
                server_commands(s,ref,nil,wire.host_poll(&s.host),&w.remote)
                for event in net_test_arrived(s) {
                    if event.kind!=.Connected || core.count(&w.seats)>0 {continue}
                    seat:=core.create(&w.entities)
                    core.add(&w.seats,seat,inp.Seat{remote=true,body=end.diver})
                    core.add(&w.nets,seat,Net_Seat{connection=event.connection})
                    core.add(&w.transforms,seat,core.TRANSFORM_IDENTITY)
                    core.add(&w.objects,seat,net_test_replicate(.Always))
                    core.settle(&info,w,nil)
                }
            } else {
                client_commands(s,ref,nil,context.allocator,wire.host_poll(&s.host))
                client_reconcile(s,ref,&end.app,1.0/60)
                if i==1 {client_clock(s,ref,&end.app)}
                client_frame(s,ref,1.0/60)
            }
            w.input.keys_down={}
            if i==1 {
                switch w.time.tick {
                case 280..<306,565..<613: w.input.keys_down={.Right}
                case 330..<356,613..<709: w.input.keys_down={.Left}
                }
            }
            sub_fixed(w,&end,nil,&end.app)
            if i==1 {
                cam.camera_follow(&w.follows,&w.lenses,&w.cameras,&w.transforms,
                    {world=core.world_read(ref),worlds=core.read(&w.worlds),
                     parents=core.read(&w.parents),
                     moves=core.read(&w.move_inputs),shown=core.ref(&w.shown),
                     look_actions={actions=core.ref(&w.actions),state=core.ref(&w.seat_state),
                        runtime=core.ref(&w.seat_runtime),seats=core.read(&w.seats)},
                     queries=core.ref(&w.queries),verticals=core.read(&w.verticals)},
                    &w.look,&w.modes,{dt=w.time.dt,alpha=1},w.time,&end.problems,
                    &w.shakes,&w.modifiers)
                core.settle(&info,w,nil)
                eye,_:=core.world_of(&w.transforms,&w.parents,end.eye)
                body,_:=core.world_of(&w.transforms,&w.parents,end.diver)
                if tick>90 {
                    eye_error=max(eye_error,linalg.length(eye.position-body.position-{0,1.6,0}))
                }
            }
            if i==0 {server_clock(s,ref,false)}
            if i==1 && tick==90 {start=s.stats}
            if tick<=90 {continue}
            at:=tick+offsets[i]+int(i==2)
            local,_:=core.get(&w.transforms,end.diver)
            hull,_:=core.get(&w.transforms,end.hull)
            pose,_:=core.get(&w.worlds,end.diver)
            mode,_:=core.get(&w.states,end.diver)
            ground,_:=core.get(&w.character_states,end.diver)
            samples[i][at]={pose.position,local.position,hull.position,mode.mode}
            if i>0 {
                driver,deck:=replica_with(s,12),replica_with(s,11)
                wanted:=i==1?Mode.Predicted:Mode.Interpolated
                if !testing.expectf(t,driver!=nil && deck!=nil && driver.mode==wanted &&
                    deck.mode==wanted,"client %d tick %d lost %v",i,at,wanted) {return}
            }
            if i==1 {
                offset,found:=core.get(&w.offsets,end.diver)
                if !testing.expectf(t,found && linalg.length(offset.offset)<0.01,
                    "owner tick %d smoothing %v",at,offset.offset) {return}
            }
            if tick>91 {
                delta:=linalg.distance(pose.position,samples[i][at-1].world)
                limit:=at<550?f32(0.22):f32(0.10)
                if !testing.expectf(t,delta<limit,"end %d tick %d moved %v m",i,at,delta) {return}
                if i==2 {
                    mid:=render.drawn_transform(pose,{alpha=0.5})
                    error:=linalg.distance(mid.position,(pose.position+samples[i][at-1].world)*0.5)
                    if !testing.expectf(t,error<0.001,"observer tick %d gap %v",at,error) {return}
                }
            }
            parent:=core.parent_of(core.ref(&w.hierarchy),end.diver)
            if mode.mode==loco.MODE_SWIMMING {
                wet[i]+=1
                if !testing.expectf(t,parent==core.NONE && .Underwater in ground.fluid,
                    "end %d tick %d swimming in %v under %v",i,at,ground.fluid,parent) {return}
            } else {
                if !testing.expect(t,parent==end.hull && !core.has(&w.carried,end.diver)) {return}
                if mode.mode==loco.MODE_WALKING && wet[i]>0 {boarded[i]+=1}
                if at<600 || at>712 {
                    if !testing.expectf(t,mode.mode==loco.MODE_WALKING && ground.standing &&
                        ground.fluid=={} && abs(local.position.y-0.25)<0.005,
                        "end %d tick %d feet %v in mode %v",i,at,local.position,mode.mode) {return}
                }
            }
            if at>=120 && at<280 && !testing.expectf(t,
                linalg.distance(local.position,{0,0.25,0})<0.005,
                "end %d slipped to %v at %d",i,local.position,at) {return}
            if i==0 && at>=240 && at<=420 {
                motion,_:=core.get(&w.bodies,end.hull)
                peak_speed=max(peak_speed,linalg.length(motion.linear))
                dive=max(dive,-motion.linear.y)
                turn=max(turn,abs(motion.angular.y))
                pitch=max(pitch,abs(motion.angular.x))
                walked=max(walked,local.position.x)
            }
        }
        for &end in ends {wire.host_update(&end.session.host,now)}
    }
    testing.expectf(t,peak_speed>=11 && peak_speed<11.1 && dive>1 && turn>0.1 && pitch>0.02,
        "cruise speed %v, dive %v, yaw %v, pitch %v",peak_speed,dive,turn,pitch)
    testing.expect(t,walked>2 && abs(samples[0][400].local.x)<0.03)
    testing.expectf(t,eye_error<0.001,"first-person eye lag %v m",eye_error)
    stats:=ends[1].session.stats
    corrected,_:=core.get(&ends[1].w.states,ends[1].diver)
    testing.expect_value(t,corrected.jump_scale,f32(0.75))
    testing.expectf(t,stats.resimulated>start.resimulated && stats.placed==start.placed,
        "replays %v, placed %v",stats.resimulated-start.resimulated,stats.placed-start.placed)
    for &end,i in ends {
        testing.expectf(t,wet[i]>60 && boarded[i]>60,
            "end %d swam %d ticks, back aboard for %d",i,wet[i],boarded[i])
        if i>0 {
            s:=&end.session
            clock:=wire.clock_state(&s.host)
            testing.expect(t,s.status==.Connected && clock.rtt>=0.06 && clock.rtt<=0.08)
            // Compare what the owner predicted before reconciliation with the later server
            // result for that tick. The observer displays that same tick after delivery.
            for at in 100..=775 {
                a,b:=samples[0][at],samples[i][at]
                error:=max(linalg.distance(a.world,b.world),linalg.distance(a.local,b.local),
                    linalg.distance(a.hull,b.hull))
                if !testing.expectf(t,a.mode==b.mode && error<0.005,
                    "client %d tick %d error %v m, server %v client %v",i,at,error,a,b) {return}
            }
        }
        for p in ([2]^core.Problems{&end.problems,&end.physics.problems}) {
            for &problem in core.problems_list(p) {
                testing.expect(t,false,core.problem_text(&problem))
            }
        }
    }
}

// A rounded input direction must not make the motor disagree at every tick.
// A real turn or change of velocity must still reach the replica.
@(test)
look_rounding_does_not_correct_locomotion :: proc(t:^testing.T) {
    schema:serial.Schema
    serial.schema_init(&schema)
    defer serial.schema_destroy(&schema)
    p:wire.Protocol
    wire.protocol_init(&p)
    defer wire.protocol_destroy(&p)
    kind,added:=serial.schema_add(&schema,loco.Locomotion_State)
    if !testing.expect(t,added) {return}
    id,registered:=wire.type_register(&p,"Motor",{{schema=&schema,type=kind}})
    if !testing.expect(t,registered) {return}
    _,sealed:=wire.protocol_seal(&p)
    if !testing.expect(t,sealed) {return}
    h:wire.Host
    h.desc.protocol=&p
    before,after:[wire.MAX_STATE_WORDS]u32
    motor:=loco.Locomotion_State{yaw=1,facing={0,0,-1},desired={3,0,0},driven={3,0,0},walked={3,0,0}}
    testing.expect(t,wire.object_pack(&h,id,0,&motor,before[:]))
    for delta in ([2]f32{0.00004,0.01}) {
        changed:=motor
        changed.yaw+=delta
        changed.facing.x=delta
        changed.desired.z,changed.driven.z,changed.walked.z=3*delta,3*delta,3*delta
        testing.expect(t,wire.object_pack(&h,id,0,&changed,after[:]))
        testing.expect_value(t,before==after,delta<0.001)
    }
}
