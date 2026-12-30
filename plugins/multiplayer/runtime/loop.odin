package multiplayer

import "core:os"
import "mirai:core"
import "mirai:host"
import mm "mirai:std/math"
import wire "mirai:net"

// The network inside the frame of the game:
//
//   input (begin)    opens the network the first time; the datagrams received become changes
//                    to the world; a client compares the states of the server with what it
//                    predicted, goes back and replays when they differ, and keeps the clock of
//                    the world on the clock of the connection
//   input (begin)    after the libraries read what arrived, client: goes back to the earliest
//                    tick a library asked for (rewind)
//   fixed (begin)    who arrived and who left, and the messages that arrived, since the last
//                    tick (Net_Connections, core.Net_Messages).
//                    server: the input each connection sent for the tick.
//                    client: the prediction snapshot at tick entry and the interpolated
//                    replicas where they are shown at that tick
//   fixed (end)      the spawns of the tick get their Ids (Net_Spawns); client: what it made
//                    takes the place of its replica. Both: publishes what the tick left, and the
//                    host sends what changed
//   frame (begin)    client: the error a correction left on a predicted replica fades
//   late (end)       the host sends and receives; the player is told how it stands
//
// Each step first catches up with a scene that replaced the world (world.odin).
// A paused game runs no phase: pump keeps its connections instead.
//
// A correction, or whoever plays a frame again, sets core.Time.resimulating:
// the outbox follows it (outbox_follow), so send drops what is asked again,
// and the tail neither publishes nor sends. An end that is alone or the server
// sends itself what it sends in the World (Net_Pending), which goes back with it:
// there a tick that runs again sends and reads it again.

@(step="input",loops="game",stage="begin",before="clock_requests",after="scene_launch")
net_begin :: proc(launch:^Match_Launch,world:core.World_Ref,app:^host.App,session:^Net_Session,
                  settings:^Net_Settings,inputs:^Remote_Inputs,problems:^core.Problems) {
    previous:=session.problems
    session.problems=problems
    defer session.problems=previous
    defer authority_follow(session,world)
    outbox_follow(session,world)
    if !session.opened {
        match_configure(launch,app,session)
        session_start(session,world,app,settings)
    }
    if !session.host_ready {
        report_update(session,app)
        return
    }
    world_follow(session,world)
    if session.mode==.Client {
        frame_view_take(session,world)
        client_sync_test(session,world,app)
    }
    if net_receive(session,world,app,inputs,step=true) && session.mode==.Client {
        frame:=core.world_storage_of(world,core.Frame_Time)
        client_reconcile(session,world,app,frame!=nil?frame.dt:0)
        client_clock(session,world,app)
    }
    report_update(session,app)
}

// After the libraries read what arrived: what they learned changed ticks
// already simulated goes back to the earliest of them and runs again.
@(step="input",loops="game",stage="begin")
net_rewind :: proc(world:core.World_Ref,app:^host.App,session:^Net_Session,rewinds:^Net_Rewinds,problems:^core.Problems) {
    asked:=core.take(&rewinds.queue)
    if !session.host_ready || session.mode!=.Client || len(asked)==0 {return}
    previous:=session.problems
    session.problems=problems
    defer session.problems=previous
    client_rewinds(session,world,app,asked)
}

// What the frame sent this end itself is of the World before its ticks run.
@(step="input",loops="game",stage="end")
net_local :: proc(world:core.World_Ref,session:^Net_Session,outbox:^Net_Outbox,pending:^Net_Pending,time:core.Time,problems:^core.Problems) {
    if !sends_itself(session) {return}
    previous:=session.problems
    session.problems=problems
    defer session.problems=previous
    local_messages(session,world,outbox,pending,time.resimulating)
}

@(step="fixed",loops="game",stage="begin",before="pose_targets_place")
net_tick_head :: proc(world:core.World_Ref,app:^host.App,session:^Net_Session,inputs:^Remote_Inputs,connections:^Net_Connections,messages:^core.Net_Messages,problems:^core.Problems) {
    previous:=session.problems
    session.problems=problems
    defer session.problems=previous
    // A tick run alone (play.step, a correction) sees the role the session has now.
    authority_follow(session,world)
    time:=core.world_storage_of(world,core.Time)
    if time==nil {return}
    outbox_follow(session,world)
    // A tick run again has those it had.
    if connections!=nil && !time.resimulating {
        for event in session.arrived {core.push(&connections.queue,event)}
        clear(&session.arrived)
    }
    pending:=core.world_storage_of(world,Net_Pending)
    defer if messages!=nil && pending!=nil && (!time.resimulating || sends_itself(session)) {
        messages_fill(session,pending,messages,time.resimulating)
    }
    if !session.host_ready {return}
    world_follow(session,world)
    tick:=u32(time.tick)
    if session.mode==.Server {
        server_inputs(session,tick,inputs)
    } else {
        client_head(session,world,app,tick,time.resimulating)
        // What the tick shows is placed: the messages about it are due.
        if !time.resimulating {messages_release(session)}
    }
}

// The transform pass consumes Jumps. Remember a teleport even when this tick is
// between two publications, and cut render interpolation on the receiving end.
@(step="fixed",loops="game",stage="end",before="transforms_propagate net_tick_tail")
net_jumps :: proc(world:core.World_Ref,session:^Net_Session,jumps:^core.Jumps,time:core.Time) {
    if !session.host_ready || time.resimulating {return}
    for jump in jumps.queue.items {
        object:=wire.object_of_user(&session.host,u64(jump.entity))
        if object==0 {continue}
        if session.mode==.Server {
            slot:=&session.server.objects[object_index(object)]
            if slot.entity!=jump.entity || slot.holder!=0 {continue}
            slot.jump+=1
            slot.stamps[0],slot.layouts[0]=0,0
        } else if r:=replica_of(session,object);r!=nil && r.role==.Held {
            r.held_jump=true
        }
    }
    c:=&session.client
    if !c.jumps_pending {return}
    c.jumps_pending=false
    worlds:=core.world_table_of(world,core.World_Transform)
    for &r in c.replicas[:c.replica_high] {
        if !r.jumped {continue}
        r.jumped=false
        wire.smoothing_init(&r.smoothing)
        pose,found:=core.get(worlds,r.entity)
        if !found {continue}
        turn:=pose.rotation*conj(pose.previous.rotation)
        by:=pose.position-mm.quat_rotate(turn,pose.previous.position)
        core.jump(jumps,r.entity,{by,turn,{1,1,1}})
    }
}

@(step="fixed",loops="game",stage="end")
net_tick_tail :: proc(world:core.World_Ref,session:^Net_Session,outbox:^Net_Outbox,spawns:^Net_Spawns,problems:^core.Problems) {
    previous:=session.problems
    session.problems=problems
    defer session.problems=previous
    world_follow(session,world)
    made:=core.take(&spawns.queue)
    time:=core.world_storage_of(world,core.Time)
    if time==nil {return}
    if sends_itself(session) {
        local_messages(session,world,outbox,core.world_storage_of(world,Net_Pending),time.resimulating)
    }
    if !session.host_ready {return}
    spawns_take(session,world,made,time.tick)
    if session.mode==.Client {spawns_settle(session,world,time)}
    if time.resimulating {return}
    tick:=u32(time.tick)
    if session.mode==.Server {
        server_publish(session,world,outbox,tick)
    } else {
        client_tail(session,world,tick,outbox)
    }
}

@(step="frame",loops="game",stage="begin")
net_frame :: proc(world:core.World_Ref,session:^Net_Session,problems:^core.Problems) {
    outbox_follow(session,world)
    if !session.host_ready || session.mode!=.Client {return}
    previous:=session.problems
    session.problems=problems
    defer session.problems=previous
    world_follow(session,world)
    frame:=core.world_storage_of(world,core.Frame_Time)
    client_frame(session,world,frame!=nil?frame.dt:0)
}

// The outbox of a world knows whether what runs now runs again (core.Time.resimulating), at
// the start of each phase and of each tick: send needs no Time.
@(private)
outbox_follow :: proc(s:^Net_Session,w:core.World_Ref) {
    time,outbox:=core.world_storage_of(w,core.Time),core.world_storage_of(w,Net_Outbox)
    if time==nil || outbox==nil {return}
    outbox.replaying,outbox.local=time.resimulating,sends_itself(s)
    if !outbox.catalogued && !time.resimulating {
        clear(&outbox.owner_types)
        for m in w.info.messages {
            if m.from==.Owner {
                if _,err:=append(&outbox.owner_types,m.type);err!=nil {return}
            }
        }
        outbox.catalogued=true
    }
}

STATUS_TICKS :: 60

@(step="late",loops="game",stage="end")
net_end :: proc(world:core.World_Ref,app:^host.App,session:^Net_Session,problems:core.Ref(core.Problems)) {
    world_follow(session,world)
    if session.host_ready && session.mode==.Server {
        server_world_update(session)
        server_clock(session,world,false)
    }
    if session.host_ready {
        session_update(session,app)
    }
    report_update(session,app)
    if session.launched && (app.platform==nil || app.platform.headless) {
        problems_log(os.stderr,&session.told,problems.ptr)
    }
    if session.status_file!=nil {
        time:=core.world_storage_of(world,core.Time)
        if time!=nil && time.tick>=session.status_tick {
            status_write(session,world,app.stats.frames,time.tick,problems.ptr)
            // On multiples of the step: a client and a server write the same ticks, and their blocks compare one to one.
            every:=session.status_ticks>0?session.status_ticks:STATUS_TICKS
            session.status_tick=(time.tick/every+1)*every
        }
    }
}

// The network of a World whose game is paused, called each frame instead of
// its phases: without it the other ends time out. A session asked for opens
// here when no frame opened it yet (a run that has not run). What arrives is
// taken as at the start of a frame, without the correction nor the clock of a
// client, and its messages wait for the next tick that runs.
pump :: proc(session:^Net_Session,world:core.World_Ref,app:^host.App) {
    previous:=session.problems
    session.problems=host.app_world_storage(app,world.data,core.Problems)
    defer session.problems=previous
    if !session.opened {
        if session_request(session,world)!=nil {
            settings:Net_Settings
            if stored:=core.world_storage_of(world,Net_Settings);stored!=nil {settings=stored^}
            session_start(session,world,app,&settings)
        }
    }
    if !session.host_ready {return}
    inputs:=core.world_storage_of(world,Remote_Inputs)
    if inputs==nil {return}
    world_follow(session,world)
    if net_receive(session,world,app,inputs) {
        // Its ticks stand still while it is pumped: its clients' estimate of them too.
        if session.mode==.Server {server_clock(session,world,true)}
        session_update(session,app)
    }
    authority_follow(session,world)
    report_update(session,app)
}

// A stepped peer sends, receives and pumps at the same time until the next input frame.
@(private)
session_update :: proc(session:^Net_Session,app:^host.App,step:=false) {
    if session.wanted.stepped {
        if step {session.now+=f64(app.tick_dt)}
    } else {
        session.now=host.app_seconds(app)
    }
    wire.host_update(&session.host,session.now)
}

// What arrived, as commands of the host, for net_begin and pump. Drains the
// transport first (when running inline without a worker) so datagrams that
// arrived during the previous frame's render are reconciled in this frame
// rather than delayed a full render interval. false when the session of a
// client ended with it, and is destroyed.
@(private)
net_receive :: proc(session:^Net_Session,world:core.World_Ref,app:^host.App,inputs:^Remote_Inputs,step:=false) -> bool {
    session_update(session,app,step)
    commands:=wire.host_poll(&session.host)
    if session.mode==.Server {
        server_commands(session,world,app.assets,commands,inputs)
        return true
    }
    client_commands(session,world,app.assets,app.allocator,commands)
    if !session.ended {return true}
    // Its ticks go at the pace of the frames again, and its clock is its own.
    if frame:=core.world_storage_of(world,core.Frame_Time);frame!=nil {frame.dilation=0}
    clock_follow(world,core.CLOCK_DEFAULT.paused,core.CLOCK_DEFAULT.scale)
    // What arrived, the end of the session among it, waits for the next tick.
    arrived:=session.arrived
    session.arrived=nil
    session_destroy(session)
    session.arrived=arrived
    return false
}

// Client: the clock of the world as the server has it, or its own again when
// the session ends, asked of the one that writes it (core.clock_requests).
// Only what differs is asked: what a frame asks is taken before the next.
@(private)
clock_follow :: proc(w:core.World_Ref,paused:bool,scale:f32) {
    clock,requests:=core.world_storage_of(w,core.Clock),core.world_storage_of(w,core.Clock_Requests)
    if clock==nil || requests==nil {return}
    if clock.paused!=paused || clock.scale!=scale {core.clock_follow(requests,paused,scale)}
}
