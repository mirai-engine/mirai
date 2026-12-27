package multiplayer

import "core:testing"
import "mirai:core"
import "mirai:engine/render"
import "mirai:engine/scene"
import "mirai:host"
import wire "mirai:net"
import "mirai:transport"
import phys "plugins:physics/runtime"

@(private)
@(test_world)
Platform_World :: struct {
    using world:Test_World,
    using net:Net_Test_Tables,
    movers:core.Table(scene.Mover),
    anchors:core.Table(scene.Mover_State),
    targets:core.Table(scene.Mover_Target),
    outputs:core.Table(scene.Signals),
    signals:scene.Signal_Requests,
    delivered:scene.Signal_Events,
    uses:scene.Interaction_Events,
    jumps:core.Jumps,
    switches:core.Table(render.Signal_Switches),
    points:core.Table(render.Point_Light),
    spots:core.Table(render.Spot_Light),
    rects:core.Table(render.Rect_Light),
    seen:render.Signal_Replicas,
}

@(private)
platform_fixed :: proc(world,shared,editor,application:rawptr) {
    w:=cast(^Platform_World)world
    sh:=cast(^Net_Test_Shared)shared
    app:=cast(^host.App)application
    ref:=core.world_ref(w,sh.info)
    problems:=sh.session.problems
    net_tick_head(ref,app,sh.session,&w.remote,nil,nil,problems)
    core.settle(sh.info,w,nil)
    net_test_targets(w,sh)
    remotes:=core.read(&w.remotes)
    tables:=scene.Mover_Tables{core.read(&w.movers),&w.anchors,core.read(&w.outputs),
                               &w.signals,problems}
    cursor:=core.log_end(w.delivered.log)
    scene.signals_dispatch(&w.signals,&w.delivered,tables.bindings,core.ref(&w.uses),
                           core.ref(&w.entities),remotes,problems)
    events:=w.delivered
    core.events_read(&events.queue,&cursor)
    render.render_signals(core.ref(&events),&w.switches,&w.points,&w.spots,&w.rects,
                          &w.statics,problems)
    core.settle(sh.info,w,nil)
    render.render_signal_replicas(&w.seen,core.read(&w.switches),remotes,
                                  &w.points,&w.spots,&w.rects,&w.statics)
    scene.mover_commands(tables,core.ref(&events),core.read(&w.transforms),w.time)
    core.settle(sh.info,w,nil)
    placer:=core.Placer{&w.transforms,core.read(&w.parents),&w.body_places,&w.jumps}
    scene.mover_step(tables,&w.targets,placer,remotes,core.read(&w.replicas),w.time)
    core.settle(sh.info,w,nil)
    queries:core.World_Queries
    phys.physics_prepare(&w.state,core.ref(&w.settings),&queries,&app.jobs,problems,{},w.time,
                         core.read(&w.rigids),core.read(&w.colliders),core.read(&w.characters),
                         core.read(&w.joints),core.read(&w.fluids))
    phys.physics_movers(&w.state,core.read(&w.targets),core.read(&w.anchors),
                        core.read(&w.colliders),core.read(&w.rigids),&w.transforms,
                        core.read(&w.parents),problems)
    core.settle(sh.info,w,nil)
    net_test_simulate(w,sh,app)
    net_tick_tail(ref,sh.session,&w.outbox,&w.made,problems)
}

@(test)
a_predicted_platform_replays_the_server_reversal_and_switches_its_light :: proc(t:^testing.T) {
    info,ok:=test_info(t,Platform_World)
    if !ok {return}
    defer test_info_destroy(&info)
    info.loops[.Game][.Fixed]=platform_fixed
    worlds:=new([2]Platform_World)
    defer free(worlds)
    shares:[2]Net_Test_Shared
    apps:=make([]host.App,2)
    defer delete(apps)
    sessions:=make([]Net_Session,2)
    defer delete(sessions)
    problems:[2]core.Problems
    network:transport.Sim_Network
    ready:=transport.sim_init(&network,2,83)
    if !testing.expect(t,ready) {return}
    defer transport.sim_destroy(&network)
    decks:[2]core.Entity
    for &w,i in worlds {
        if !testing.expect(t,net_test_init(&w,&info)) {return}
        w.network.role=i==0?.Server:.Client
        deck:=core.create(&w.entities)
        decks[i]=deck
        core.add(&w.identities,deck,core.Id{87})
        core.add(&w.transforms,deck,core.TRANSFORM_IDENTITY)
        core.add(&w.rigids,deck,phys.RIGID_BODY_KINEMATIC)
        core.add(&w.colliders,deck,phys.collider_box({2,0.25,2}))
        core.add(&w.points,deck,render.POINT_LIGHT_DEFAULT)
        mover:=scene.MOVER_DEFAULT
        mover.duration=3
        mover.points[0].position.x=18
        core.add(&w.movers,deck,mover)
        if i==0 {
            config:=net_test_replicate(audience=.Always)
            config.predict=true
            core.add(&w.objects,deck,config)
            scene.signal(&w.signals,deck,.Activate)
        }
        core.settle(&info,&w,nil)
        shares[i]={info=&info,session=&sessions[i]}
        apps[i]={info=&info,allocator=context.allocator,tick_dt=1.0/60,shared=&shares[i]}
        if !testing.expect(t,net_test_session(&sessions[i],&w,&info,&apps[i],&network,i,
                                               i==0?.Server:.Client)) {return}
        sessions[i].problems=&problems[i]
    }
    defer for &w in worlds {core.world_destroy(&info,.World,&w)}
    defer for &app in apps {host.app_world_scratch_free(&app);delete(app.worlds)}
    defer for &share in shares {phys.collider_meshes_free(&share.colliders)}
    defer for &session in sessions {session_destroy(&session)}
    server,client:=&worlds[0],&worlds[1]
    s,c:=&sessions[0],&sessions[1]
    testing.expect_value(t,wire.host_connect(&c.host,transport.address_memory(0)),wire.Error.None)
    ref:=core.world_ref(client,&info)
    deck:=decks[1]
    corrected:u64
    for tick in 1..=60 {
        now:=f64(tick)/60
        network.now=now
        for &session in sessions {wire.host_update(&session.host,now)}
        server_commands(s,core.world_ref(server,&info),nil,wire.host_poll(&s.host),&server.remote)
        client_commands(c,ref,nil,apps[1].allocator,wire.host_poll(&c.host))
        client_reconcile(c,ref,&apps[1],1.0/60)
        if tick==45 {
            corrected=c.stats.corrected
            scene.signal(&server.signals,decks[0],.Deactivate)
        }
        for &w,i in worlds {
            core.settle(&info,&w,nil)
            w.time.tick=u64(tick+i*5)
            platform_fixed(&w,&shares[i],nil,&apps[i])
        }
        for &session in sessions {wire.host_update(&session.host,now)}
        if tick!=40 && tick!=52 {continue}
        // The client runs five ticks ahead of the last server pose. Only the anchor
        // can place it on the moving deck at its own simulation tick.
        anchor,has:=core.get(&client.anchors,deck)
        target,placed:=core.get(&client.replicas,deck)
        pose,_:=core.get(&client.transforms,deck)
        testing.expect(t,has && placed && !target.follow && core.has(&client.remotes,deck))
        if tick==40 {
            testing.expect(t,anchor.anchor_tick==1 && !anchor.reverse)
            testing.expectf(t,abs(pose.position.x-4.4)<0.001,"outbound pose %v",pose.position)
            testing.expect(t,core.has(&client.points,deck))
        } else {
            testing.expect(t,c.stats.corrected>corrected && c.stats.resimulated>0)
            testing.expect(t,anchor.anchor_tick==45 && anchor.reverse)
            testing.expectf(t,abs(pose.position.x-3.1)<0.001,"return pose %v",pose.position)
            testing.expect(t,!core.has(&client.points,deck))
            motion,_:=core.get(&client.bodies,deck)
            testing.expect(t,abs(motion.linear.x+6)<0.001)
            for _ in 0..<2 {
                if !testing.expect(t,client_rollback(c,ref,&apps[1],43)) {return}
                testing.expect_value(t,core.get(&client.transforms,deck) or_else {},pose)
                testing.expect_value(t,core.get(&client.anchors,deck) or_else {},anchor)
                testing.expect_value(t,core.get(&client.bodies,deck) or_else {},motion)
                testing.expect(t,!core.has(&client.points,deck))
            }
        }
    }
    for &found in problems {
        for &p in core.problems_list(&found) {testing.expectf(t,false,"%s",core.problem_text(&p))}
    }
}
