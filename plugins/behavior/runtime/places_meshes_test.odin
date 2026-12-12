package behavior

import "core:testing"
import "mirai:core"
import scene "mirai:engine/scene"
import "mirai:std/ai"
import "mirai:std/jobs"
import mm "mirai:std/math"
import locomotion "plugins:locomotion/runtime"
import nav "plugins:navigation/runtime"
import phys "plugins:physics/runtime"

// A world whose static collision the navigation builds its meshes from, with what the place
// queries read: the queries ask the builds of the test for their meshes as a game does.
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
    bakes:core.Table(nav.Navigation_Bake),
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
    claims:Claims,
}

@(private="file")
Mesh_Act :: enum u8 {Pick}

@(private="file")
Mesh_Test :: struct {
    using w:Mesh_World,
    using host:phys.Test_Physics_Host,
    builds:nav.Navigation_Builds,
    ground:core.Ground_Queries,
    places:Places,
    time:core.Time, // of the build
    tick:u64,
}

@(private="file")
mesh_test_init :: proc(t:^testing.T,f:^Mesh_Test) -> bool {
    if !test_world_init(t,&f.w) {return false}
    f.settings={bodies=64,shapes=64,contacts=256,joints=4,characters=8}
    f.nav_settings.tile_cells=48
    f.behavior_settings=Behavior_Settings{queries=4}
    jobs.system_init(&f.app.jobs,{threads=0})
    return true
}

@(private="file")
mesh_test_destroy :: proc(f:^Mesh_Test) {
    places_free(&f.places)
    nav.builds_free(&f.builds)
    phys.test_host_destroy(&f.host)
    test_world_destroy(&f.w)
    jobs.system_destroy(&f.app.jobs)
}

@(private="file")
mesh_place_world :: proc(f:^Mesh_Test) -> Place_World {
    return {
        places=&f.places,settings=core.ref(&f.behavior_settings),worlds=core.read(&f.worlds),
        perceivers=core.read(&f.perceivers),perceptions=core.read(&f.perceptions),
        perceivables=core.read(&f.perceivables),paths=core.read(&f.paths),agents=core.read(&f.agents),
        characters=core.read(&f.characters),walks=core.read(&f.walks),swims=core.read(&f.swims),
        navigation=core.ref(&f.navigation),builds=core.ref(&f.builds),physics=core.ref(&f.state),
        offers={objects=core.read(&f.objects),states=core.read(&f.states),worlds=core.read(&f.worlds)},
        time={tick=f.tick},
    }
}

// A tick: the physics, the build of the meshes and then the place queries, as the loop runs them.
@(private="file")
mesh_test_step :: proc(f:^Mesh_Test,ticks:=1) {
    for _ in 0..<ticks {
        test_world_settle(&f.w)
        phys.test_step(&f.physics,&f.host,0)
        test_world_settle(&f.w)
        nav.navigation_build(&f.navigation,&f.builds,core.ref(&f.nav_settings),core.read(&f.bakes),core.ref(&f.state),&f.build_requests,core.read(&f.bounds),core.read(&f.areas),core.read(&f.links),core.read(&f.obstacles),core.read(&f.colliders),core.read(&f.volumes),core.read(&f.splines),f.time,core.read(&f.transforms),core.read(&f.parents),core.ref(&f.ground),core.ref(&f.sources),core.read(&f.nav_sources),core.read(&f.paths),{data=f},core.read(&f.references),core.read(&f.worlds),core.read(&f.ids),&f.app,&f.problems,core.read(&f.agents),core.read(&f.characters),core.read(&f.walks),core.read(&f.flights),core.read(&f.swims))
        f.tick+=1
        places_run(&f.place_requests,&f.results,mesh_place_world(f),core.ref(&f.claims),&f.build_requests,&f.problems)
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

// Something with a place in the world and no Nav_Agent: what asks for places without walking.
@(private="file")
mesh_test_querier :: proc(f:^Mesh_Test,at:[3]f32) -> core.Entity {
    e:=core.create(&f.entities)
    core.add(&f.worlds,e,core.World_Transform{transform={position=at,rotation=1,scale=1}})
    return e
}

// The places of a grid within a metre of a point, the nearest to it first.
@(private="file")
mesh_test_near :: proc(querier:core.Entity,point:[3]f32) -> Place_Query {
    q:=Place_Query{querier=querier,center=.Point,point=point,layout=.Grid,outer=1,spacing=0.5,keep=1}
    q.tests[0]={measure=.Distance,from=.Point,point=point,min=0,max=8,response={kind=.Linear,slope=-1,shift_y=1}}
    q.test_count=1
    return q
}

// Steps until a request is answered; the ticks it waited, -1 when it never was.
@(private="file")
mesh_test_answer :: proc(f:^Mesh_Test,querier:core.Entity,request:u32,ticks:=240) -> (result:Place_Result,waited:int) {
    for tick in 0..<ticks {
        if answer,done:=place_result(&f.results,querier,request);done {return answer,tick}
        mesh_test_step(f)
    }
    return {},-1
}

// Whether the best place found stands on the ground at a point.
@(private="file")
mesh_test_on :: proc(result:Place_Result,point:[3]f32) -> bool {
    at:=result.points[0]
    return result.status==.Found && abs(at.x-point.x)<1e-3 && abs(at.z-point.z)<1e-3 && abs(at.y-point.y)<0.25
}

@(private="file")
mesh_test_status :: proc(f:^Mesh_Test,querier:core.Entity) -> Place_Status {
    result,_:=core.get(&f.results,querier)
    return result.status
}

// With only collision in the world nothing asks for its meshes, and none is built. A place
// query there asks for them and waits for those it reads: it is never answered Empty for a
// mesh that is still to come, nor from one that waited marked while nothing asked. Those
// that wait hold back no query that reads nothing to come, and what is truly off the mesh,
// or has no way, is Empty once the mesh is there. What the queries asked lapses like what the
// game asks: the next one after it and a change waits for what changed to be built again.
@(test)
a_place_query_asks_for_the_meshes_it_reads_and_waits_for_them :: proc(t:^testing.T) {
    f:Mesh_Test
    if !mesh_test_init(t,&f) {return}
    defer mesh_test_destroy(&f)
    // A floor with a ledge at one end, and an island no way leads to.
    mesh_test_box(&f,{0,-0.5,0},{12,0.5,6})
    ledge:=mesh_test_box(&f,{16,-0.5,0},{4,0.5,4})
    mesh_test_box(&f,{40,-0.5,0},{3,0.5,3})
    on_floor,to_island,off_world:=mesh_test_querier(&f,{-4,0,0}),mesh_test_querier(&f,{-6,0,2}),mesh_test_querier(&f,{500,0,500})
    mesh_test_step(&f,30)
    testing.expect(t,f.navigation.ready)
    testing.expect_value(t,f.navigation.stats.built,0)
    testing.expect_value(t,f.builds.demand,[nav.Nav_Space]nav.Nav_Demands{})
    testing.expect(t,f.navigation.classes[0].ready>0,"the tiles of the floor wait marked")

    // An action that picks its places now waits too, and its query asks through places_run.
    problems:core.Problems
    mind:=Mind_World{claims=&f.claims,problems=&problems}
    m:ai.Mind
    ctx:=ai.Mind_Context{user=&mind,holder=u64(on_floor)}
    act:=ai.Act(Mesh_Act){ctx=&ctx,mind=&m,frame=&m.main,phase=.Update}
    f.tick+=1
    picked:=place_pick(&act,mesh_place_world(&f),mesh_test_near(on_floor,{4,0,0}))
    testing.expect_value(t,picked.status,Place_Status.Waiting)
    testing.expect(t,f.places.want && len(f.build_requests.queue.items)==0)

    // One query a tick: the two that wait for the floor do not hold the third, which reads no mesh to come.
    f.behavior_settings.queries=1
    near:=place_query(&f.place_requests,mesh_test_near(on_floor,{4,0,0}))
    island:=mesh_test_near(to_island,{40,0,0})
    island.tests[0]={measure=.Path,from=.Querier,min=0,max=200,response={kind=.Linear,slope=-1,shift_y=1}}
    unreachable:=place_query(&f.place_requests,island)
    nowhere:=place_query(&f.place_requests,mesh_test_near(off_world,{500,0,500}))
    mesh_test_step(&f)
    testing.expect(t,!f.places.want && len(f.build_requests.queue.items)==1,"the queries of the tick ask once")
    mesh_test_step(&f,2)
    testing.expect_value(t,f.builds.demand[.Surface],nav.Nav_Demands{.Asked})
    testing.expect_value(t,mesh_test_status(&f,on_floor),Place_Status.Waiting)
    testing.expect_value(t,mesh_test_status(&f,to_island),Place_Status.Waiting)
    off,answered:=place_result(&f.results,off_world,nowhere)
    testing.expectf(t,answered && off.status==.Empty,"off the world, behind two that wait: %v",off)
    f.behavior_settings.queries=4

    found,waited:=mesh_test_answer(&f,on_floor,near)
    testing.expectf(t,waited>0 && mesh_test_on(found,{4,0,0}),"on the floor after %d ticks: %v",waited,found)
    none,_:=mesh_test_answer(&f,to_island,unreachable)
    testing.expectf(t,none.status==.Empty,"no way to the island: %v",none)

    // Its meshes there, a query is answered in its tick; while they are asked for a change builds.
    again:=place_query(&f.place_requests,mesh_test_near(on_floor,{16,0,0}))
    mesh_test_step(&f)
    found,answered=place_result(&f.results,on_floor,again)
    testing.expectf(t,answered && mesh_test_on(found,{16,0,0}),"on the ledge, in its tick: %v",found)

    // What the queries asked lapses; the ledge goes while nothing asks.
    mesh_test_step(&f,nav.NAV_WANT_TICKS+8)
    testing.expect_value(t,f.builds.demand,[nav.Nav_Space]nav.Nav_Demands{})
    whole:=f.navigation.stats.built
    testing.expect(t,whole>0)
    core.destroy(&f.entities,ledge)
    mesh_test_step(&f,60)
    testing.expect_value(t,f.navigation.stats.built,whole)
    _,_,stale:=ai.nav_find_nearest_any(&f.navigation.classes[0].mesh,{16,0,0},{0.5,2,0.5})
    testing.expect(t,stale,"the mesh built before still holds the ledge")
    late:=place_query(&f.place_requests,mesh_test_near(on_floor,{16,0,0}))
    mesh_test_step(&f)
    testing.expect_value(t,mesh_test_status(&f,on_floor),Place_Status.Waiting)
    gone,rebuilt:=mesh_test_answer(&f,on_floor,late)
    testing.expectf(t,rebuilt>0 && gone.status==.Empty,"the ledge gone, after %d ticks: %v",rebuilt,gone)
    _,_,stale=ai.nav_find_nearest_any(&f.navigation.classes[0].mesh,{16,0,0},{0.5,2,0.5})
    testing.expect(t,!stale,"the mesh holds the ledge no more")
    testing.expectf(t,f.navigation.stats.built-whole<whole,"%d tiles built again of %d",f.navigation.stats.built-whole,whole)
    testing.expect_value(t,f.problems.count,0)
}

// An agent asks for the meshes of the space it moves in by itself: its queries ask for no
// other, and one made before its first tiles are built waits for them as well.
@(test)
the_queries_of_an_agent_ask_for_no_meshes_but_wait_for_its_own :: proc(t:^testing.T) {
    f:Mesh_Test
    if !mesh_test_init(t,&f) {return}
    defer mesh_test_destroy(&f)
    mesh_test_box(&f,{0,-0.5,0},{12,0.5,6})
    mesh_test_step(&f,30)
    testing.expect_value(t,f.navigation.stats.built,0)
    walker:=mesh_test_querier(&f,{-4,0,0})
    core.add(&f.transforms,walker,core.Transform{{-4,0,0},1,{1,1,1}})
    core.add(&f.walks,walker,locomotion.WALK_DEFAULT)
    core.add(&f.agents,walker,nav.NAV_AGENT_DEFAULT)
    first:=place_query(&f.place_requests,mesh_test_near(walker,{4,0,0}))
    mesh_test_step(&f,2)
    testing.expect_value(t,mesh_test_status(&f,walker),Place_Status.Waiting)
    found,waited:=mesh_test_answer(&f,walker,first)
    testing.expectf(t,waited>0 && mesh_test_on(found,{4,0,0}),"after %d ticks: %v",waited,found)
    testing.expect(t,!f.places.want && len(f.build_requests.queue.items)==0)
    testing.expect_value(t,f.builds.demand,#partial [nav.Nav_Space]nav.Nav_Demands{.Surface={.Agents}})

    // Kept by the agent, the meshes are read as they are: a ledge that appears is off the mesh
    // until its tile is built, and holds no query that stands on what is built.
    mesh_test_step(&f,60)
    mesh_test_box(&f,{16,-0.5,0},{4,0.5,4})
    grid:=mesh_test_near(walker,{13,0,0})
    grid.outer=4
    reaching:=place_query(&f.place_requests,grid)
    mesh_test_step(&f)
    testing.expect(t,f.navigation.classes[0].pending>0,"the tiles of the ledge are still to come")
    late,ticks:=mesh_test_answer(&f,walker,reaching)
    testing.expectf(t,ticks==0 && late.status==.Found && late.points[0].x<13,"beside the ledge to come: %v",late)

    // A tile built before is read while it builds again, as the agent walks it meanwhile: a
    // block a metre high is set on the place, which is on top of it once the tile is built.
    mesh_test_step(&f,60)
    whole:=f.navigation.stats.built
    mesh_test_box(&f,{4,0.5,0},{1.6,0.5,1.6})
    during:=place_query(&f.place_requests,mesh_test_near(walker,{4,0,0}))
    mesh_test_step(&f)
    answered:bool
    found,answered=place_result(&f.results,walker,during)
    testing.expectf(t,answered && mesh_test_on(found,{4,0,0}),"while its tile builds again: %v",found)
    mesh_test_step(&f,30)
    testing.expect(t,f.navigation.stats.built>whole)
    after:=place_query(&f.place_requests,mesh_test_near(walker,{4,0,0}))
    mesh_test_step(&f)
    found,answered=place_result(&f.results,walker,after)
    testing.expectf(t,answered && mesh_test_on(found,{4,1,0}),"once it is built again: %v",found)
}

// In a run where the meshes build only within the reach of the sources, a query past it is not
// kept waiting for tiles that wait for a source: it is answered once what it asked for is built.
@(test)
a_query_past_the_reach_of_the_sources_does_not_wait_for_what_builds_for_none :: proc(t:^testing.T) {
    f:Mesh_Test
    if !mesh_test_init(t,&f) {return}
    defer mesh_test_destroy(&f)
    mesh_test_box(&f,{0,-0.5,0},{40,0.5,4})
    f.time.playing=true
    f.nav_settings.resident=8
    f.sources.items[0]={position={-32,0,0},ahead={-32,0,0}}
    f.sources.count=1
    near,far:=mesh_test_querier(&f,{-30,0,0}),mesh_test_querier(&f,{30,0,0})
    mesh_test_step(&f,30)
    testing.expect_value(t,f.navigation.stats.built,0)
    here:=place_query(&f.place_requests,mesh_test_near(near,{-30,0,0}))
    there:=place_query(&f.place_requests,mesh_test_near(far,{30,0,0}))
    mesh_test_step(&f)
    testing.expect_value(t,mesh_test_status(&f,near),Place_Status.Waiting)
    testing.expect_value(t,mesh_test_status(&f,far),Place_Status.Waiting)
    found,waited:=mesh_test_answer(&f,near,here)
    testing.expectf(t,waited>0 && found.status==.Found,"within the reach after %d ticks: %v",waited,found)
    none,_:=mesh_test_answer(&f,far,there,60)
    testing.expectf(t,none.status==.Empty,"past the reach: %v",none)
    testing.expect(t,f.navigation.classes[0].ready>0,"the tiles past the reach still wait")
}
