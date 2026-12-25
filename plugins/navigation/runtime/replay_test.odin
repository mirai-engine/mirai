package navigation

import "core:testing"
import "mirai:core"
import volume "mirai:engine/volume"
import phys "plugins:physics/runtime"
import "mirai:std/jobs"
import "mirai:std/ai"

// Drive asks on tick 31. A job that finishes between live execution and replay
// must remain in flight, then publish on the same tick on both paths.
@(test)
navigation_replays_worker_launches_publications_and_crossings :: proc(t:^testing.T) {
    f:=nav_fixture(t,2)
    f.unasked=true
    f.nav_settings.max_tiles,f.nav_settings.max_links,f.nav_settings.builds=64,16,2
    f.nav_settings.path_iterations=1
    nav_test_box(f,{-4,-0.5,0},{2.5,0.5,3})
    nav_test_box(f,{4,0,0},{2.5,0.5,3})
    nav_test_box(f,{20,-0.5,0},{8,0.5,4})
    nav_test_step(f,3)
    testing.expect(t,f.nav.ready && f.nav.stats.built==0)
    f.sync_check.on=true
    f.tick=31
    builds_want(&f.builds)
    stage:=new(Nav_World)
    defer free(stage)
    if !test_world_init(t,stage) {return}
    defer test_world_destroy(stage)
    info:=test_world_info(&f.w)
    history:core.Prediction_History
    if !testing.expect(t,core.prediction_init(&history,info,1)) {return}
    defer core.prediction_destroy(&history)
    trace:=make([]u64,1+core.copy_marks_count(info),context.temp_allocator)
    launched,published,moving,crossing:=false,false,false,false
    walker,jumper:=core.NONE,core.NONE
    carved,zone:=false,false
    for tick in u64(31)..<90 {
        if tick==32 {
            jump:=core.create(&f.entities)
            core.add(&f.transforms,jump,core.Transform{{-2,0,0},1,{1,1,1}})
            core.add(&f.links,jump,Nav_Link{enabled=true,end={4,0.5,0},kind=LINK_JUMP,
                     two_way=true,area=AREA_WALKABLE,capacity=1})
        }
        if tick==36 {
            jumper=agents_test_walker(f,{-2.2,0,0})
            walker=bodyless_walker(f,{14,0,0})
            nav_test_settle(f)
            core.edit(&f.agents,jumper).drop=1
            nav_move_to(&f.nav_requests,jumper,{5,0.5,0})
            nav_move_to(&f.nav_requests,walker,{26,0,0})
            nav_wander(&f.nav_requests,bodyless_walker(f,{18,0,3}),6)
        }
        if tick==42 {
            gate:=core.create(&f.entities)
            core.add(&f.transforms,gate,core.Transform{{22,0,1},1,{1,1,1}})
            core.add(&f.volumes,gate,volume.box({0.5,2,0.5}))
            core.add(&f.obstacles,gate,Nav_Obstacle{})
            air:=core.create(&f.entities)
            core.add(&f.transforms,air,core.Transform{{4,5,4},1,{1,1,1}})
            core.add(&f.volumes,air,volume.box({3,3,3}))
            core.add(&f.bounds,air,Nav_Bounds{air=true})
        }
        if crossing && moving && tick>48 {
            f.sources.count=1
            f.sources.items[0].position={1000,0,0}
        }
        nav_test_settle(f)
        // The hand-stepped fixture writes its storages without generated call wrappers.
        for &revision in f.storage_revisions {revision+=1}
        if !testing.expect(t,core.prediction_save(&history,0,test_world_ref(&f.w))) {return}
        for &revision in f.storage_revisions {revision+=1}
        before:=f.nav.stats.built
        agents_test_step(f)
        nav_test_settle(f)
        expected,_:=core.world_state_hash_trace(&f.w,info,trace)
        live_path,has_path:=core.get(&f.paths,jumper)
        live_route:=agent_route(&f.run,jumper)
        route:Nav_Route
        if live_route!=nil {route=live_route^}
        if tick==31 {launched=builds_busy(&f.builds)}
        if tick==32 {testing.expect(t,builds_busy(&f.builds) && f.nav.stats.built==0)}
        if tick==35 {published=f.nav.stats.built>before}
        carved|=f.nav.stats.carved>0
        for &item in f.builds.replay.published {zone|=item.air && item.status==.Built}
        if p,ok:=core.get(&f.paths,walker);ok {moving|=p.state==.Moving}
        if p,ok:=core.get(&f.paths,jumper);ok {crossing|=p.state==.Crossing}
        nav_adopt(f)
        for build in f.builds.builds {
            if build.busy {jobs.wait(&f.app.jobs,jobs.OWNER,&build.ticket.counter)}
        }
        if !testing.expect(t,core.prediction_restore(&history,0,test_world_ref(&f.w),stage)) {return}
        f.tick=tick
        agents_test_step(f,replay=true)
        nav_test_settle(f)
        actual,first:=core.world_state_hash_trace(&f.w,info,trace)
        if !testing.expectf(t,expected==actual,"tick %d differs at %s (%x vs %x)",
                            tick,first,expected,actual) {return}
        if has_path {
            path,found:=core.get(&f.paths,jumper)
            replayed:=agent_route(&f.run,jumper)
            testing.expectf(t,found && live_path==path && replayed!=nil && replayed^==route,
                            "tick %d changed the jumping agent",tick)
        }
        if f.sources.count>0 {break}
    }
    testing.expect(t,launched && published)
    testing.expect(t,moving && crossing)
    testing.expect(t,carved && zone && f.nav.stats.dropped>0)
    testing.expect_value(t,f.problems.count,0)
}

// Ticks played again one after the other take only what was written between
// them from their copies: the physics alone after a load, whose copy begins
// its log of changes again. The collision is the one the meshes know, and no
// tile is looked at again.
@(test)
a_replay_keeps_the_tiles_when_the_physics_alone_is_a_copy :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    nav_test_box(f,{4,-0.5,0},{8,0.5,4})
    nav_test_settled(t,f)
    f.sync_check.on=true
    f.tick=40
    stage:=new(Nav_World)
    defer free(stage)
    if !test_world_init(t,stage) {return}
    defer test_world_destroy(stage)
    info:=test_world_info(&f.w)
    history:core.Prediction_History
    if !testing.expect(t,core.prediction_init(&history,info,1)) {return}
    defer core.prediction_destroy(&history)
    nav_test_settle(f)
    if !testing.expect(t,core.prediction_save(&history,0,test_world_ref(&f.w))) {return}
    for &revision in f.storage_revisions {revision+=1}
    agents_test_step(f)
    nav_test_settle(f)
    between:phys.Physics_State
    defer phys.physics_state_free(&between)
    if !testing.expect(t,phys.physics_state_copy(&between,&f.state)) {return}
    agents_test_step(f)
    nav_test_settle(f)
    looked,pending:=f.nav.stats,f.nav.classes[0].pending
    nav_adopt(f)
    if !testing.expect(t,core.prediction_restore(&history,0,test_world_ref(&f.w),stage)) {return}
    f.tick=40
    agents_test_step(f,replay=true)
    nav_test_settle(f)
    if !testing.expect(t,phys.physics_state_copy(&f.state,&between)) {return}
    agents_test_step(f,replay=true)
    testing.expect_value(t,f.nav.stats,looked)
    testing.expect_value(t,f.nav.classes[0].pending,pending)
    testing.expect_value(t,f.problems.count,0)
}

@(test)
crossing_first_replays_the_jump_launch_and_place_queue_once :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    f.sync_check.on=true
    jumper,placed:=agents_test_walker(f,{}),agents_test_walker(f,{4,0,0})
    for e in ([]core.Entity{jumper,placed}) {
        core.add(&f.worlds,e,{transform={rotation=1,scale=1}})
        core.add(&f.paths,e,{state=.Crossing,kind=LINK_JUMP})
        core.entity_map_put(&f.run.routes,e,{to={3,0,0},partner=-1})
    }
    nav_test_settle(f)
    f.nav_crossings.count=2
    core.push(&f.places.queue,core.Place_Request{entity=placed,position={6,0,0}})
    snapshot:=new(Nav_World)
    defer free(snapshot)
    if !test_world_init(t,snapshot) {return}
    defer test_world_destroy(snapshot)
    if !testing.expect(t,test_world_copy(snapshot,&f.w)) {return}
    live:u64
    for replay in ([2]bool{false,true}) {
        if replay && !testing.expect(t,test_world_copy(&f.w,snapshot)) {return}
        time:=core.Time{tick=8,dt=1.0/60,playing=true,resimulating=replay}
        nav_test_cross(f,time)
        launched:=false
        for req in f.loco.queue.items {
            if req.kind==.Claim_Mode && req.entity==jumper && req.claim.value.launch.y>0 {launched=true}
        }
        testing.expect(t,launched && agent_route(&f.run,placed).placed)
        nav_test_agents(f,time)
        nav_test_settle(f)
        hash:=core.world_state_hash(&f.w,test_world_info(&f.w))
        if replay {testing.expect_value(t,hash,live)} else {live=hash}
        // The host now holds the next tick's state.
        agent_route(&f.run,jumper).time=1
        agent_route(&f.run,placed).placed=false
    }
    testing.expect_value(t,f.problems.count,0)
}

@(test)
normal_play_and_unrecorded_resimulation_build_and_move_without_a_journal :: proc(t:^testing.T) {
    for replay in ([2]bool{false,true}) {
        f:=nav_fixture(t)
        f.nav_settings.max_tiles,f.nav_settings.max_links=32,8
        nav_test_box(f,{4,-0.5,0},{8,0.5,4})
        e:=bodyless_walker(f,{0,0,0})
        nav_move_to(&f.nav_requests,e,{6,0,0})
        for _ in 0..<45 {agents_test_step(f,replay=replay)}
        pose,ok:=core.get(&f.transforms,e)
        testing.expect(t,ok && pose.position.x>0 && f.nav.stats.built>0)
        testing.expect(t,f.builds.replay==nil && f.run.replay==nil)
        testing.expect_value(t,f.problems.count,0)
    }
}

@(test)
replay_query_reallocates_for_changes_of_search_capacity :: proc(t:^testing.T) {
    src,dst:ai.Nav_Query
    defer {ai.nav_query_destroy(&src);ai.nav_query_destroy(&dst)}
    for size in ([]int{8,128,16,0}) {
        ai.nav_query_destroy(&src)
        if size>0 && !testing.expect(t,ai.nav_query_init(&src,size)) {return}
        testing.expect(t,query_copy(&dst,&src) && len(dst.points)==size)
    }
}

@(test)
a_partial_rewind_retires_workers_from_the_future :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    f.nav_settings.max_tiles,f.nav_settings.max_links,f.nav_settings.builds=64,16,1
    nav_test_box(f,{4,-0.5,0},{8,0.5,4})
    nav_test_step(f,2)
    uid:=f.nav.uid
    if !testing.expect(t,builds_busy(&f.builds) && uid!=0) {return}
    for build in f.builds.builds {
        if build.busy {jobs.wait(&f.app.jobs,jobs.OWNER,&build.ticket.counter)}
    }
    f.nav.build_tick=0
    f.time={playing=true,resimulating=true,tick=1}
    nav_test_step(f)
    testing.expect(t,f.nav.uid!=uid && f.nav.stats.discarded>0)
    nav_test_settled(t,f)
    testing.expect(t,f.nav.stats.built>0 && !builds_busy(&f.builds))
    testing.expect_value(t,f.problems.count,0)
}
