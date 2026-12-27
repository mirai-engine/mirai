package behavior

import "core:testing"
import "mirai:core"
import scene "mirai:engine/scene"
import "mirai:host"
import "mirai:std/ai"
import "mirai:std/jobs"
import locomotion "plugins:locomotion/runtime"
import nav "plugins:navigation/runtime"
import phys "plugins:physics/runtime"

@(private)
@(test_world)
Mesh_World :: struct {
    using world:Test_World,
    using physics:phys.Test_Physics,
    bounds:core.Table(nav.Nav_Bounds),
    areas:core.Table(nav.Nav_Area),
    links:core.Table(nav.Nav_Link),
    obstacles:core.Table(nav.Nav_Obstacle),
    references:core.Table(scene.Scene_Reference),
    ids:core.Table(core.Id),
    root:scene.Scene_Root,
    nav_sources:core.Table(nav.Nav_Source),
    agents:core.Table(nav.Nav_Agent),
    paths:core.Table(nav.Nav_Path),
    walks:core.Table(locomotion.Walk),
    flights:core.Table(locomotion.Fly),
    swims:core.Table(locomotion.Swim),
    perceivers:core.Table(Perceiver),
    perceptions:core.Table(Perception),
    perceivables:core.Table(Perceivable),
    results:core.Table(Place_Result),
    objects:core.Table(Smart_Object),
    states:core.Table(Smart_State),
    navigation:nav.Navigation,
    nav_settings:nav.Navigation_Settings,
    build_requests:nav.Nav_Build_Requests,
    sources:scene.Simulation_Sources,
    behavior_settings:Behavior_Settings,
    place_requests:Place_Requests,
    pending:Place_Pending,
    claims:Claims,
}

@(private="file")
Mesh_Test :: struct {
    using w:Mesh_World,
    using physics_host:phys.Test_Physics_Host,
    content:host.Content,
    builds:nav.Navigation_Builds,
    ground:core.Ground_Queries,
    places:Places,
    time:core.Time,
    tick:u64,
}

@(private="file")
mesh_test_init :: proc(t:^testing.T,f:^Mesh_Test) -> bool {
    if !test_world_init(t,&f.w) {return false}
    f.settings={bodies=64,shapes=64,contacts=256,joints=4,characters=8}
    f.nav_settings.tile_cells=48
    f.behavior_settings=Behavior_Settings{queries=4}
    jobs.system_init(&f.app.jobs,{threads=0})
    f.app.content=&f.content
    return true
}

@(private="file")
mesh_test_destroy :: proc(f:^Mesh_Test) {
    places_free(&f.places)
    nav.navigation_builds_free(&f.builds)
    phys.test_host_destroy(&f.physics_host)
    test_world_destroy(&f.w)
    jobs.system_destroy(&f.app.jobs)
}

@(private="file")
mesh_place_world :: proc(f:^Mesh_Test) -> Place_World {
    return {
        places=&f.places,pending=&f.pending,settings=core.ref(&f.behavior_settings),worlds=core.read(&f.worlds),
        perceivers=core.read(&f.perceivers),perceptions=core.read(&f.perceptions),
        perceivables=core.read(&f.perceivables),paths=core.read(&f.paths),agents=core.read(&f.agents),
        characters=core.read(&f.characters),walks=core.read(&f.walks),swims=core.read(&f.swims),
        navigation=core.ref(&f.navigation),builds=core.ref(&f.builds),physics=core.ref(&f.state),
    }
}

@(private="file")
mesh_test_step :: proc(f:^Mesh_Test,ticks:=1) {
    for _ in 0..<ticks {
        test_world_settle(&f.w)
        host.app_content_adopt(&f.app)
        phys.test_step(&f.physics,&f.physics_host,0)
        test_world_settle(&f.w)
        nav.navigation_build(&f.navigation,&f.builds,core.ref(&f.nav_settings),core.ref(&f.root),core.ref(&f.state),&f.build_requests,core.read(&f.bounds),core.read(&f.areas),core.read(&f.links),core.read(&f.obstacles),core.read(&f.colliders),core.read(&f.volumes),core.read(&f.splines),f.time,core.read(&f.transforms),core.read(&f.parents),core.ref(&f.ground),core.ref(&f.sources),core.read(&f.nav_sources),core.read(&f.paths),{data=f},core.read(&f.references),core.read(&f.worlds),core.read(&f.ids),&f.app,&f.problems,core.read(&f.agents),core.read(&f.characters),core.read(&f.walks),core.read(&f.flights),core.read(&f.swims),core.ref(&f.sync_check))
        f.tick+=1
        places_run(&f.place_requests,&f.results,mesh_place_world(f),{time={tick=f.tick}},core.ref(&f.claims),&f.build_requests,&f.problems)
        test_world_settle(&f.w)
    }
}

@(private="file")
mesh_test_box :: proc(f:^Mesh_Test,position,half:[3]f32) -> core.Entity {
    e:=core.create(&f.entities)
    core.add(&f.transforms,e,core.Transform{position,1,{1,1,1}})
    core.add(&f.colliders,e,phys.collider_box(half))
    return e
}

@(private="file")
mesh_test_near :: proc(querier:core.Entity,point:[3]f32) -> Place_Query {
    q:=Place_Query{querier=querier,center=.Point,point=point,layout=.Grid,outer=1,spacing=0.5,keep=1}
    q.tests[0]={measure=.Distance,from=.Point,point=point,min=0,max=8,response={kind=.Linear,slope=-1,shift_y=1}}
    q.test_count=1
    return q
}

@(private="file")
mesh_test_answer :: proc(f:^Mesh_Test,querier:core.Entity,request:u32,ticks:=240) -> (result:Place_Result,waited:int) {
    for tick in 0..<ticks {
        if answer,done:=place_result(&f.results,querier,request);done {return answer,tick}
        mesh_test_step(f)
    }
    return {},-1
}

// Collision-only world: queries ask for meshes, wait without blocking unrelated
// queries, answer Empty when truly unreachable, and rebuild after lapse + change.
@(test)
a_place_query_asks_for_the_meshes_it_reads_and_waits_for_them :: proc(t:^testing.T) {
    f:=new(Mesh_Test)
    defer free(f)
    if !mesh_test_init(t,f) {return}
    defer mesh_test_destroy(f)
    mesh_test_box(f,{0,-0.5,0},{12,0.5,6})
    ledge:=mesh_test_box(f,{16,-0.5,0},{4,0.5,4})
    mesh_test_box(f,{40,-0.5,0},{3,0.5,3})
    querier :: proc(f:^Mesh_Test,at:[3]f32) -> core.Entity {
        e:=core.create(&f.entities)
        core.add(&f.worlds,e,core.World_Transform{transform={position=at,rotation=1,scale=1}})
        return e
    }
    on :: proc(r:Place_Result,pt:[3]f32) -> bool {
        at:=r.points[0]
        return r.status==.Found && abs(at.x-pt.x)<1e-3 && abs(at.z-pt.z)<1e-3 && abs(at.y-pt.y)<0.25
    }
    on_floor,to_island,off_world:=querier(f,{-4,0,0}),querier(f,{-6,0,2}),querier(f,{500,0,500})
    mesh_test_step(f,15)
    testing.expect(t,!f.navigation.ready && f.navigation.stats.built==0 && f.builds.demand=={})

    // place_pick waits and flags pending.want for places_run.
    Pick_Act :: enum u8 {Pick}
    problems:core.Problems
    f.tick+=1
    mind:=Mind_World{time={tick=f.tick},claims=&f.claims,problems=&problems}
    m:ai.Mind
    ctx:=ai.Mind_Context{user=&mind,holder=u64(on_floor)}
    act:=ai.Act(Pick_Act){ctx=&ctx,mind=&m,frame=&m.main,phase=.Update}
    picked:=place_pick(&act,mesh_place_world(f),mesh_test_near(on_floor,{4,0,0}))
    testing.expect(t,picked.status==.Waiting && f.pending.want=={.Surface} && len(f.build_requests.queue.items)==0)

    // With 1 query/tick, waiting queries yield behind off_world.
    f.behavior_settings.queries=1
    near:=place_query(&f.place_requests,mesh_test_near(on_floor,{4,0,0}))
    island:=mesh_test_near(to_island,{40,0,0})
    island.tests[0]={measure=.Path,from=.Querier,min=0,max=200,response={kind=.Linear,slope=-1,shift_y=1}}
    unreachable:=place_query(&f.place_requests,island)
    nowhere:=place_query(&f.place_requests,mesh_test_near(off_world,{500,0,500}))
    mesh_test_step(f)
    testing.expect(t,f.pending.want=={} && len(f.build_requests.queue.items)==1)
    mesh_test_step(f,2)
    testing.expect_value(t,f.builds.demand,#partial [nav.Nav_Space]nav.Nav_Demands{.Surface={.Asked}})
    r1,_:=core.get(&f.results,on_floor); r2,_:=core.get(&f.results,to_island)
    testing.expect(t,r1.status==.Waiting && r2.status==.Waiting)
    off,answered:=place_result(&f.results,off_world,nowhere)
    testing.expect(t,answered && off.status==.Empty)
    f.behavior_settings.queries=4

    found,waited:=mesh_test_answer(f,on_floor,near)
    testing.expect(t,waited>0 && on(found,{4,0,0}))
    none,_:=mesh_test_answer(f,to_island,unreachable)
    testing.expect_value(t,none.status,Place_Status.Empty)

    // Built meshes answer in one tick; after lapse and removal, query waits for rebuild.
    again:=place_query(&f.place_requests,mesh_test_near(on_floor,{16,0,0}))
    mesh_test_step(f)
    found,answered=place_result(&f.results,on_floor,again)
    testing.expect(t,answered && on(found,{16,0,0}))

    mesh_test_step(f,nav.NAV_WANT_TICKS+8)
    testing.expect_value(t,f.builds.demand,[nav.Nav_Space]nav.Nav_Demands{})
    whole:=f.navigation.stats.built
    core.destroy(&f.entities,ledge)
    mesh_test_step(f,20)
    testing.expect_value(t,f.navigation.stats.built,whole)
    late:=place_query(&f.place_requests,mesh_test_near(on_floor,{16,0,0}))
    mesh_test_step(f)
    r1,_=core.get(&f.results,on_floor)
    testing.expect_value(t,r1.status,Place_Status.Waiting)
    gone,rebuilt:=mesh_test_answer(f,on_floor,late)
    testing.expect(t,rebuilt>0 && gone.status==.Empty && f.navigation.stats.built-whole<whole)
    testing.expect_value(t,f.problems.count,0)
}

// A served agent asks for no extra spaces, waits for its first tiles, and reads
// built tiles while they rebuild.
@(test)
the_queries_of_an_agent_ask_for_no_meshes_but_wait_for_its_own :: proc(t:^testing.T) {
    f:=new(Mesh_Test)
    defer free(f)
    if !mesh_test_init(t,f) {return}
    defer mesh_test_destroy(f)
    mesh_test_box(f,{0,-0.5,0},{12,0.5,6})
    mesh_test_step(f,15)
    walker:=core.create(&f.entities)
    core.add(&f.worlds,walker,core.World_Transform{transform={position={-4,0,0},rotation=1,scale=1}})
    core.add(&f.transforms,walker,core.Transform{{-4,0,0},1,{1,1,1}})
    core.add(&f.walks,walker,locomotion.WALK_DEFAULT)
    core.add(&f.agents,walker,nav.NAV_AGENT_DEFAULT)
    first:=place_query(&f.place_requests,mesh_test_near(walker,{4,0,0}))
    mesh_test_step(f,2)
    r,_:=core.get(&f.results,walker)
    testing.expect_value(t,r.status,Place_Status.Waiting)
    found,waited:=mesh_test_answer(f,walker,first)
    testing.expect(t,waited>0 && found.status==.Found && abs(found.points[0].x-4)<1e-3)
    testing.expect(t,f.pending.want=={} && len(f.build_requests.queue.items)==0)
    testing.expect_value(t,f.builds.demand,#partial [nav.Nav_Space]nav.Nav_Demands{.Surface={.Agents}})

    // Built tile is read immediately while rebuilding after a collider change.
    mesh_test_step(f,30)
    whole:=f.navigation.stats.built
    mesh_test_box(f,{4,0.5,0},{1.6,0.5,1.6})
    during:=place_query(&f.place_requests,mesh_test_near(walker,{4,0,0}))
    mesh_test_step(f)
    ok:bool
    found,ok=place_result(&f.results,walker,during)
    testing.expect(t,ok && found.status==.Found && abs(found.points[0].y)<0.25)
    mesh_test_step(f,30)
    testing.expect(t,f.navigation.stats.built>whole)
    after:=place_query(&f.place_requests,mesh_test_near(walker,{4,0,0}))
    mesh_test_step(f)
    found,ok=place_result(&f.results,walker,after)
    testing.expect(t,ok && found.status==.Found && abs(found.points[0].y-1)<0.25)
}

// With a resident reach, queries inside the reach wait (both with and without
// durable demand) while queries past the reach return Empty without stalling.
@(test)
a_query_past_the_reach_of_the_sources_does_not_wait_for_what_builds_for_none :: proc(t:^testing.T) {
    for durable in ([2]bool{false,true}) {
        f:=new(Mesh_Test)
        defer free(f)
        if !mesh_test_init(t,f) {return}
        defer mesh_test_destroy(f)
        mesh_test_box(f,{0,-0.5,0},{40,0.5,4})
        f.time.playing=true
        f.nav_settings.resident=8
        f.sources.items[0]={position={-32,0,0},ahead={-32,0,0}}
        f.sources.count=1
        near:=core.create(&f.entities)
        far:=core.create(&f.entities)
        core.add(&f.worlds,near,core.World_Transform{transform={position={-30,0,0},rotation=1,scale=1}})
        core.add(&f.worlds,far,core.World_Transform{transform={position={30,0,0},rotation=1,scale=1}})
        mesh_test_step(f,15)
        testing.expect_value(t,f.navigation.stats.built,0)
        if durable {
            core.add(&f.transforms,near,core.Transform{{-30,0,0},1,{1,1,1}})
            core.add(&f.walks,near,locomotion.WALK_DEFAULT)
            core.add(&f.agents,near,nav.NAV_AGENT_DEFAULT)
        }
        here:=place_query(&f.place_requests,mesh_test_near(near,{-30,0,0}))
        there:=place_query(&f.place_requests,mesh_test_near(far,{30,0,0}))
        // Nothing asked until now: both wait for the tick that makes the meshes.
        mesh_test_step(f,durable?1:2)
        r_near,_:=core.get(&f.results,near)
        r_far,_:=core.get(&f.results,far)
        testing.expectf(t,r_near.status==.Waiting,"durable=%v: inside reach must wait, got %v",durable,r_near.status)
        testing.expectf(t,r_far.status==.Empty,"durable=%v: outside reach must not wait, got %v",durable,r_far.status)
        found,waited:=mesh_test_answer(f,near,here)
        testing.expectf(t,waited>0 && found.status==.Found,"durable=%v: found after %d ticks",durable,waited)
        none,_:=mesh_test_answer(f,far,there,10)
        testing.expect_value(t,none.status,Place_Status.Empty)
        testing.expect(t,f.navigation.classes[0].ready>0)
    }
}
