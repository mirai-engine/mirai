package multiplayer

import "core:testing"
import "mirai:host"
import wire "mirai:net"
import "mirai:transport"
import phys "plugins:physics/runtime"
import "mirai:core"
import mm "mirai:std/math"

@(private="file")
rewind_put :: proc(history:^Rewind_History,tick:u64,poses:..Rewind_Pose) {
    frame:=&history.frames[tick%u64(len(history.frames))]
    frame.tick,frame.count=tick,len(poses)
    copy(frame.poses[:],poses)
}

@(test)
rewind_pose_interpolates_between_ticks_and_not_across_a_teleport :: proc(t:^testing.T) {
    slots:=u64(31)
    history:=new(Rewind_History)
    testing.expect(t,rewind_make(history,int(slots),4,context.allocator))
    defer {rewind_history_free(history);free(history)}
    runner,other:=core.Entity(5),core.Entity(9)
    turned:=mm.quat_axis_angle({0,1,0},1)
    rewind_put(history,100,{runner,{0,0,0},1,false},{other,{9,0,0},1,false})
    rewind_put(history,101,{runner,{1,0,0},turned,false},{other,{9.1,0,0},1,true})
    rewind_put(history,102,{runner,{50,0,0},turned,false})

    // A quarter into tick 100: a quarter of the way to 101.
    position,rotation,ok:=rewind_pose(history,runner,100.25)
    testing.expect(t,ok)
    testing.expectf(t,abs(position.x-0.25)<1e-5,"position %v",position)
    testing.expect(t,rotation!=1 && rotation!=turned)
    // A marked teleport cuts even a ten-centimetre move.
    position,_,ok=rewind_pose(history,other,100.5)
    testing.expect(t,ok && position=={9,0,0})
    // A whole tick is that tick.
    position,_,ok=rewind_pose(history,runner,101)
    testing.expect(t,ok && position=={1,0,0})
    // 49 m in a tick is a teleport: the pose before it, not one in between.
    position,_,ok=rewind_pose(history,runner,101.5)
    testing.expect(t,ok && position=={1,0,0})
    // The last tick has no next one: itself.
    position,_,ok=rewind_pose(history,runner,102.5)
    testing.expect(t,ok && position=={50,0,0})
    // Not remembered: before the history, or an entity that was not in that tick.
    _,_,ok=rewind_pose(history,runner,99.5)
    testing.expect(t,!ok)
    _,_,ok=rewind_pose(history,other,102)
    testing.expect(t,!ok)
    // A tick the ring wrote over is gone.
    rewind_put(history,100+slots,{runner,{7,0,0},1,false})
    _,_,ok=rewind_pose(history,runner,100)
    testing.expect(t,!ok)
    position,_,ok=rewind_pose(history,runner,f64(100+slots))
    testing.expect(t,ok && position=={7,0,0})
}

// Without a setting there is room for every entity with Rewind, and making more keeps what the ticks
// before remember; with one there is that room, and one more is a problem.
@(test)
the_history_has_room_for_every_entity_with_rewind :: proc(t:^testing.T) {
    for c in ([?]struct {asked,first,then,room:int,refused:bool}{{0,3,100,128,false},{0,100,3,128,false},{0,64,64,64,false},{70,3,100,70,true}}) {
        marked:core.Table(Rewind)
        core.table_init(&marked,"Rewind")
        defer core.table_destroy(&marked)
        session:=Net_Session{mode=.Server,host_ready=true}
        session.host.history,session.desc.rewind_entities=3,c.asked
        history:Rewind_History
        defer rewind_history_free(&history)
        problems:core.Problems
        tick :: proc(session:^Net_Session,marked:^core.Table(Rewind),history:^Rewind_History,problems:^core.Problems,tick:u64) {
            jumps:core.Jumps
            rewind_mark(core.ref(session),{tick=tick,dt=1.0/60},core.ref(&jumps),core.read(marked),{},history,context.allocator,problems)
            // The place each has in the tick is its own.
            frame:=&history.frames[tick%u64(len(history.frames))]
            for &pose in frame.poses[:frame.count] {pose.position,pose.rotation={f32(pose.entity),f32(tick),0},1}
        }
        for i in 0..<c.first {core.table_append(&marked,core.Entity(i+1),Rewind{})}
        tick(&session,&marked,&history,&problems,1)
        for i in c.first..<c.then {core.table_append(&marked,core.Entity(i+1),Rewind{})}
        tick(&session,&marked,&history,&problems,2)
        position,_,ok:=rewind_pose(&history,core.Entity(2),1)
        testing.expectf(t,ok && position=={2,1,0},"%v: the tick before is %v",c,position)
        _,_,last:=rewind_pose(&history,core.Entity(max(c.first,c.then)),2)
        testing.expectf(t,last!=c.refused && (problems.count>0)==c.refused,"%v: the last one is there %v",c,last)
        testing.expect_value(t,len(history.frames[0].poses),c.room)
    }
}

// What the settings leave at zero: no more replicas predicted than there can be.
@(test)
a_client_predicts_no_more_than_it_can_hold :: proc(t:^testing.T) {
    for c in ([?]struct {objects,predicted,expected:int}{{0,0,256},{100,0,100},{4096,0,256},{100,8,8},{100,400,400}}) {
        d:=settings_resolve({max_objects=c.objects,predicted_capacity=c.predicted},1.0/60)
        testing.expectf(t,d.predicted_capacity==c.expected,"%v: %d",c,d.predicted_capacity)
    }
}

@(test)
rewind_tick_is_what_the_client_showed_within_the_limit :: proc(t:^testing.T) {
    connection:=Connection(u64(3)<<32|2)
    inputs:Remote_Inputs
    defer delete(inputs.entries)
    resize(&inputs.entries,3)
    inputs.entries[2]={connection=connection,status=.Fresh,view=290.5}
    time:=core.Time{tick=300,dt=1.0/60}

    tick,ok:=rewind_tick(core.ref(&inputs),connection,time)
    testing.expect(t,ok)
    testing.expect_value(t,tick,290.5)
    // No further back than the limit: 0.1 s at 60 Hz is 6 ticks.
    tick,ok=rewind_tick(core.ref(&inputs),connection,time,0.1)
    testing.expect(t,ok)
    testing.expect_value(t,tick,f64(294))
    // Never after the tick being simulated.
    inputs.entries[2].view=310
    tick,_=rewind_tick(core.ref(&inputs),connection,time)
    testing.expect_value(t,tick,f64(300))
    // Without an input that says it, nothing to rewind to.
    inputs.entries[2].status=.None
    _,ok=rewind_tick(core.ref(&inputs),connection,time)
    testing.expect(t,!ok)
    _,ok=rewind_tick(core.ref(&inputs),Connection(u64(1)<<32|1),time)
    testing.expect(t,!ok)
}

// A body the server simulates and this client does not drive is shown in the
// past, unless its Replicate asks to predict it; the one it drives is predicted.
@(test)
what_a_client_does_not_drive_is_shown_in_the_past_unless_it_is_asked_to_predict_it :: proc(t:^testing.T) {
    for case_ in ([3]struct{predict:bool,role:Role,mode:Mode}{{false,.Shown,.Interpolated},{true,.Shown,.Predicted},{false,.Predicted,.Predicted}}) {
        f:=new(Correction_Fixture)
        defer free(f)
        described:bool
        f.info,described=net_test_info(t)
        if !described {return}
        net_test_init(&f.world,&f.info)
        f.e=net_test_body(&f.world,&f.info,1)
        f.shared={info=&f.info}
        f.app={info=&f.info,allocator=context.allocator,tick_dt=1.0/60,shared=&f.shared}
        net_test_physics(&f.world,&f.shared,&f.app)
        if testing.expect(t,transport.sim_init(&f.network,2,31)) &&
           testing.expect(t,net_test_session(&f.session,&f.world,&f.info,&f.app,&f.network,1,.Client,settings={max_objects=8,predicted_capacity=8,replication={history_seconds=0.5}})) {
            f.shared.session=&f.session
            r:=net_test_replica(&f.session,core.world_ref(&f.world,&f.info),f.e,case_.role,.Server)
            r.pose.predict=case_.predict
            replica_classify(&f.session,core.world_ref(&f.world,&f.info),r)
            testing.expectf(t,r.mode==case_.mode,"Replicate.predict %v, role %v: %v, not %v",case_.predict,case_.role,r.mode,case_.mode)
        }
        correction_fixture_destroy(f)
    }
}
