package navigation

import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:asset"
import "mirai:core"
import input "mirai:engine/input"
import scene "mirai:engine/scene"
import volume "mirai:engine/volume"
import "mirai:host"
import "mirai:std/ai"
import "mirai:std/base"
import "mirai:std/jobs"
import mm "mirai:std/math"
import locomotion "plugins:locomotion/runtime"
import phys "plugins:physics/runtime"

// A world with physics and navigation, stepped by hand: the static
// collision the tests make, the meshes built from it, and the agents with
// the tables and queues of navigation_agents and of the locomotion.
@(private)
@(test_world)
Nav_World :: struct {
    using world:Test_World,
    using physics:phys.Test_Physics,
    bounds:core.Table(Nav_Bounds),
    areas:core.Table(Nav_Area),
    links:core.Table(Nav_Link),
    obstacles:core.Table(Nav_Obstacle),
    references:core.Table(scene.Scene_Reference),
    ids:core.Table(core.Id),
    root:scene.Scene_Root,
    agents:core.Table(Nav_Agent),
    paths:core.Table(Nav_Path),
    inputs:core.Table(input.Move_Input),
    seats:core.Table(input.Seat),
    seat_state:input.Seats,
    loco_states:core.Table(locomotion.Locomotion_State),
    walks:core.Table(locomotion.Walk),
    flights:core.Table(locomotion.Fly),
    swims:core.Table(locomotion.Swim),
    remotes:core.Table(core.Remote),
    fars:core.Table(Nav_Far),
    roamings:core.Table(scene.Roaming),
    places:core.Places,
    jumps:core.Jumps,
    nav:Navigation,
    build_requests:Nav_Build_Requests,
    nav_settings:Navigation_Settings,
    nav_requests:Nav_Requests,
    nav_events:Nav_Events,
    nav_crossings:Nav_Crossings,
    sources:scene.Simulation_Sources,
    nav_sources:core.Table(Nav_Source),
    loco:locomotion.Locomotion_Requests,
    loco_events:locomotion.Locomotion_Events,
}

@(private)
Nav_Test :: struct {
    using w:Nav_World,
    using physics_host:phys.Test_Physics_Host,
    builds:Navigation_Builds,
    content:host.Content,
    lockstep:bool,
    held:bool,      // files and jobs are adopted only by the test
    unloaded:[dynamic]mm.Aabb, // what the ground names unloaded
    ground:core.Ground_Queries,
    run:Navigation_Agents,
    time:core.Time, // of the build
    tick:u64,
    unasked:bool,   // no tool asks for the meshes: only what the world holds does
}

@(private,deferred_out=nav_test_destroy)
nav_fixture :: proc(t:^testing.T,threads:=0,loc:=#caller_location) -> ^Nav_Test {
    f,err:=new(Nav_Test)
    if err!=nil {testing.fail_now(t,"No memory for the navigation fixture",loc)}
    if !test_world_init(t,&f.w,loc=loc) {free(f);testing.fail_now(t,"No test world",loc)}
    f.settings={bodies=64,shapes=64,contacts=256,joints=4,characters=8}
    f.nav_settings.tile_cells=48
    f.app.content=&f.content
    jobs.system_init(&f.app.jobs,{threads=threads})
    test_world_info(&f.w).ground_query_open=proc(w:core.World_Read) -> (core.Ground_Query,bool) {
        f:=cast(^Nav_Test)w.data
        return {unloaded=f.unloaded[:]},true
    }
    return f
}

@(private)
nav_test_destroy :: proc(f:^Nav_Test) {
    navigation_builds_free(&f.builds)
    delete(f.content.files)
    delete(f.unloaded);delete(f.ground.unloaded.items)
    navigation_agents_free(&f.run)
    phys.test_host_destroy(&f.physics_host)
    test_world_destroy(&f.w)
    jobs.system_destroy(&f.app.jobs)
    free(f)
}

@(private)
nav_test_settle :: proc(f:^Nav_Test) {test_world_settle(&f.w)}

// One tick of physics and of the build, then as many more as the builds take.
@(private)
nav_test_step :: proc(f:^Nav_Test,ticks:=1) {
    for _ in 0..<ticks {
        nav_test_settle(f)
        phys.physics_step(
            &f.state,core.ref(&f.settings),&f.requests,&f.events,&f.meshes,&f.app,{dt=0,playing=false},
            core.read(&f.rigids),core.read(&f.colliders),core.read(&f.characters),&f.moves,
            &f.joints,core.read(&f.statics),core.read(&f.parents),core.read(&f.names),
            &f.transforms,&f.bodies,core.read(&f.replicas),&f.character_states,&f.joint_states,core.read(&f.fluids),&f.joint_requests,core.ref(&f.collision),core.ref(&f.sync_check),&f.simulation_hash,nil,&f.problems,{},core.read(&f.volumes),{},{},{},core.ref(&f.hierarchy),{},{},{},{},nil,nil,
        )
        nav_test_settle(f)
        if !f.unasked {builds_want(&f.builds)}
        nav_adopt(f)
        navigation_build(&f.nav,&f.builds,core.ref(&f.nav_settings),core.ref(&f.root),core.ref(&f.state),&f.build_requests,core.read(&f.bounds),core.read(&f.areas),core.read(&f.links),core.read(&f.obstacles),core.read(&f.colliders),core.read(&f.volumes),core.read(&f.splines),f.time,core.read(&f.transforms),core.read(&f.parents),core.ref(&f.ground),core.ref(&f.sources),core.read(&f.nav_sources),core.read(&f.paths),test_world_ref(&f.w),core.read(&f.references),core.read(&f.worlds),core.read(&f.ids),&f.app,&f.problems,core.read(&f.agents),core.read(&f.characters),core.read(&f.walks),core.read(&f.flights),core.read(&f.swims),core.ref(&f.sync_check))
        clear(&f.ground.unloaded.items)
    }
}

// Steps until no tile waits or builds, and the coarse graph is made; the tallies of the marks
// stay those of a count.
@(private)
nav_test_settled :: proc(t:^testing.T,f:^Nav_Test) {
    for _ in 0..<400 {
        nav_test_step(f)
        waiting:=f.builds.coarse_revision!=f.nav.revision || f.builds.coarse_sections!=f.builds.sections.hash
        for i in 0..<f.nav.count {
            c:=&f.nav.classes[i]
            counted:Class_Mesh
            it:=base.hash_map_iterator(&c.marks)
            for _,mark in base.hash_map_iterate(&it) {
                waiting|=mark.dirty && !mark.unloaded || mark.building || mark.links
                mark_tally(&counted,mark^,1)
            }
            testing.expectf(t,counted.pending==c.pending && counted.ready==c.ready && counted.loading==c.loading && counted.linking==c.linking,"class %d tallies %v %v %v %v, counted %v %v %v %v",i,c.pending,c.ready,c.loading,c.linking,counted.pending,counted.ready,counted.loading,counted.linking)
        }
        if !waiting {return}
        when ODIN_DEBUG {}
    }
    testing.fail_now(t,"the builds did not settle")
}

@(private)
nav_test_box :: proc(f:^Nav_Test,position,half:[3]f32) -> core.Entity {
    e:=core.create(&f.entities)
    core.add(&f.transforms,e,core.Transform{position,1,{1,1,1}})
    core.add(&f.colliders,e,phys.collider_box(half))
    return e
}

@(private)
Test_Corners :: struct {items:[64]ai.Nav_Corner,count:int}

@(private)
nav_test_path :: proc(f:^Nav_Test,from,to:mm.Vec3,can:=ai.NAV_CAN_ALL,avoid:=Nav_Areas{},
                      other:^Navigation=nil) -> (corners:Test_Corners,status:ai.Search_Status) {
    mesh:=&f.nav.classes[0].mesh if other==nil else &other.classes[0].mesh
    filter:=filter_make(&f.nav_settings,avoid,can)
    a,start,ok:=ai.nav_find_nearest(mesh,from,{1,2,1},&filter)
    b,end,ok2:=ai.nav_find_nearest(mesh,to,{1,2,1},&filter)
    if !ok || !ok2 {return {},.Invalid}
    q:ai.Nav_Query
    if !ai.nav_query_init(&q,4096) {return {},.Invalid}
    defer ai.nav_query_destroy(&q)
    refs:[1024]ai.Nav_Ref
    count:int
    partial:bool
    count,status,partial=ai.nav_find_path(&q,mesh,a,b,start,end,&filter,refs[:])
    if partial {status=.No_Path}
    corners.count,_=ai.nav_straight_path(mesh,start,end,refs[:count],corners.items[:])
    return
}

@(private)
corners_length :: proc(corners:[]ai.Nav_Corner) -> (length:f32) {
    for i in 1..<len(corners) {length+=linalg.length(corners[i].position-corners[i-1].position)}
    return
}

// What floats at the border of the collision, as a buoy, does not move the
// bounds made from it: the tiles away from it stay built.
@(test)
what_floats_at_the_border_marks_the_tiles_around_it_alone :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    nav_test_box(f,{0,-0.5,0},{10,0.5,10})
    buoy:=nav_test_box(f,{8,6,8},{0.5,0.5,0.5})
    nav_test_settled(t,f)
    if !testing.expect_value(t,len(f.builds.bounds),1) {return}
    bounds:=f.builds.bounds[0]
    mesh,marks:=&f.nav.classes[0].mesh,&f.nav.classes[0].marks
    far:=base.hash_map_ptr(marks,coord_key(ai.nav_mesh_coord(mesh,{-9,0,-9})))
    if !testing.expect(t,far!=nil && !far.dirty) {return}
    for k in 1..<6 {
        core.edit(&f.transforms,buoy).position.y=6-0.1*f32(k%3+1)
        nav_test_step(f)
        testing.expect_value(t,f.builds.bounds[0],bounds)
        testing.expect(t,!far.dirty && !far.building)
    }
    nav_test_settled(t,f)
}

@(test)
a_class_is_made_of_the_collision_that_blocks_its_agents :: proc(t:^testing.T) {
    PLAYER,ZOMBIE,CLIP :: phys.Collision_Category(1),phys.Collision_Category(2),phys.Collision_Category(3)
    PRESET_ZOMBIE :: phys.Collision_Preset(2)
    f:=nav_fixture(t)
    nav_test_box(f,{0,-0.5,0},{10,0.5,10})
    // A clip that blocks zombies alone, across the way.
    wall:=core.create(&f.entities)
    core.add(&f.transforms,wall,core.Transform{{0,1,0},1,{1,1,1}})
    collider:=phys.collider_box({1,1,4})
    phys.collision_custom(&collider,phys.collision_layers(CLIP),phys.collision_layers(ZOMBIE))
    core.add(&f.colliders,wall,collider)
    zombie:=phys.Collision_Preset_Setting{preset=PRESET_ZOMBIE,belongs=phys.collision_layers(ZOMBIE),collides=phys.COLLISION_LAYERS_ALL}
    testing.expect_value(t,phys.collision_preset_setting_set(&f.collision,zombie),phys.Collision_Error.None)
    length :: proc(t:^testing.T,f:^Nav_Test) -> f32 {
        nav_test_settled(t,f)
        path,status:=nav_test_path(f,{-5,0,0},{5,0,0})
        testing.expect_value(t,status,ai.Search_Status.Found)
        return corners_length(path.items[:path.count])
    }
    // The Default preset: the clip does not block it.
    testing.expect(t,length(t,f)<10.5)
    // The zombies' preset: the mesh goes around the clip.
    f.nav_settings.classes[0].collision=PRESET_ZOMBIE
    testing.expect(t,length(t,f)>11)
    // What the preset is changes in Collision_Settings: the class is made again, through the clip.
    zombie.belongs=phys.collision_layers(PLAYER)
    testing.expect_value(t,phys.collision_preset_setting_set(&f.collision,zombie),phys.Collision_Error.None)
    testing.expect(t,length(t,f)<10.5)
    // A preset that blocks nothing makes no mesh and says why.
    name:=base.text_get(f.nav_settings.classes[0].name[:])
    f.nav_settings.classes[0].collision=phys.PRESET_TRIGGER
    nav_test_settled(t,f)
    testing.expect(t,class_find(&f.nav,name)<0,"the class has no mesh")
    testing.expect(t,core.problem_find(&f.problems,core.NONE,"navigation.class")!=nil,"the class says why it has no mesh")
}

@(test)
a_floor_with_a_box_gets_a_mesh_that_goes_around_the_box :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    nav_test_box(f,{0,-0.5,0},{10,0.5,10})
    nav_test_box(f,{0,1,0},{1,1,4})
    nav_test_settled(t,f)
    testing.expect(t,f.nav.ready && f.nav.count==3 && f.nav.stats.built>0)
    testing.expect_value(t,f.problems.count,0)
    corners,status:=nav_test_path(f,{-5,0,0},{5,0,0})
    testing.expect_value(t,status,ai.Search_Status.Found)
    // Around the box: past one of its ends, farther than straight through it.
    length:=corners_length(corners.items[:corners.count])
    testing.expect(t,corners.count>=3 && length>11)
    for c in corners.items[:corners.count] {testing.expect(t,!(abs(c.position.x)<1.2 && abs(c.position.z)<4.2))}
}

@(test)
a_tile_is_published_a_fixed_number_of_ticks_after_its_build_whatever_the_threads :: proc(t:^testing.T) {
    TICKS :: 24
    Run :: struct {built:[TICKS]u64,started:int}
    run :: proc(t:^testing.T,threads:int,blocked:bool) -> (r:Run) {
        f:=nav_fixture(t,threads)
        f.lockstep=true
        // A worker busy with a long job: the builds are not done by their tick, which waits for them.
        busy:jobs.Counter
        running:bool
        defer if blocked {jobs.wait(&f.app.jobs,jobs.OWNER,&busy)}
        if blocked {
            jobs.run(&f.app.jobs,jobs.OWNER,.Background,proc(data:rawptr,worker:int) {
                intrinsics.atomic_store((^bool)(data),true)
                time.sleep(300*time.Millisecond)
            },&running,&busy)
            for !intrinsics.atomic_load(&running) {thread.yield()}
        }
        nav_test_box(f,{0,-0.5,0},{10,0.5,10})
        nav_test_box(f,{0,1,0},{1,1,4})
        r.started=-1
        for &built,tick in r.built {
            nav_test_step(f)
            built=f.nav.stats.built
            for build in f.builds.builds {if build.busy && r.started<0 {r.started=tick}}
        }
        return
    }
    alone:=run(t,0,false)
    testing.expect(t,alone.started>=0 && alone.built[TICKS-1]>0)
    for tick in 0..<alone.started+NAV_BUILD_TICKS {testing.expectf(t,alone.built[tick]==0,"a tile at tick %d, asked at %d",tick,alone.started)}
    testing.expectf(t,alone.built[alone.started+NAV_BUILD_TICKS]>0,"no tile %d ticks after the first build",NAV_BUILD_TICKS)
    cases:=[]struct{threads:int,blocked:bool}{
        {2,false}, // done before their tick: nothing waits
        {1,true},  // still queued at their tick: waited for, and published in that same tick
    }
    for c in cases {
        threaded:=run(t,c.threads,c.blocked)
        testing.expectf(t,threaded==alone,"%d threads, blocked %v: %v, without threads %v",c.threads,c.blocked,threaded,alone)
    }
}

// Outside a run, as in the editor, a tick does not wait for the job of a
// build past its due tick, nor run it itself while it is queued: the tile is
// published in the first tick after a worker ends it.
@(test)
the_editor_does_not_wait_for_a_build_its_worker_has_not_done :: proc(t:^testing.T) {
    f:=nav_fixture(t,1)
    // The one thread is held by a job until the test lets it go (or 2 s pass, so a tick that
    // waits fails instead of hanging): no build can run there meanwhile.
    Hold :: struct {running,release:bool}
    hold:Hold
    busy:jobs.Counter
    jobs.run(&f.app.jobs,jobs.OWNER,.Background,proc(data:rawptr,worker:int) {
        h:=(^Hold)(data)
        intrinsics.atomic_store(&h.running,true)
        start:=time.tick_now()
        for !intrinsics.atomic_load(&h.release) && time.tick_since(start)<2*time.Second {thread.yield()}
    },&hold,&busy)
    for !intrinsics.atomic_load(&hold.running) {thread.yield()}
    released:=false
    defer if !released {intrinsics.atomic_store(&hold.release,true);jobs.wait(&f.app.jobs,jobs.OWNER,&busy)}
    nav_test_box(f,{0,-0.5,0},{10,0.5,10})
    nav_test_box(f,{0,1,0},{1,1,4})
    testing.expect(t,!f.time.playing)
    started:=-1
    TICKS :: 3*NAV_BUILD_TICKS
    stepping:=time.tick_now()
    for tick in 0..<TICKS {
        nav_test_step(f)
        for build in f.builds.builds {if build.busy && started<0 {started=tick}}
    }
    testing.expectf(t,time.tick_since(stepping)<time.Second,"the ticks took %v: they waited for the builds",time.tick_since(stepping))
    if !testing.expect(t,started>=0 && started+NAV_BUILD_TICKS<TICKS,"no build started early enough") {return}
    // Long past their due tick: still on their way, and none published.
    busy_builds:=0
    for build in f.builds.builds {if build.busy {busy_builds+=1;testing.expect(t,jobs.pending(&build.ticket.counter))}}
    testing.expect(t,busy_builds>0,"the builds were done on the thread of the tick")
    testing.expect_value(t,f.nav.stats.built,0)
    // The worker free, they are published in later ticks, and the meshes settle.
    intrinsics.atomic_store(&hold.release,true)
    jobs.wait(&f.app.jobs,jobs.OWNER,&busy)
    released=true
    for _ in 0..<5000 {
        nav_test_step(f)
        waiting:=false
        for build in f.builds.builds {waiting||=build.busy}
        for i in 0..<f.nav.count {waiting||=f.nav.classes[i].pending>0}
        if !waiting {break}
        time.sleep(time.Millisecond)
    }
    nav_test_settled(t,f)
    testing.expect(t,f.nav.stats.built>0)
    testing.expect_value(t,f.problems.count,0)
}

// With simulation sources, the marked tiles build nearest them first, in
// metres past what each keeps around it: with one build a tick, no tile is
// published farther from them than one published after.
@(test)
tiles_build_nearest_the_streaming_sources_first :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    nav_test_box(f,{0,-0.5,0},{30,0.5,30})
    f.nav_settings.builds=1
    f.sources.items[0]={position={-26,0,-26}}
    f.sources.items[1]={position={40,0,40},distance=20}
    f.sources.count=2
    published:[256][2]i32
    count:=0
    farthest:=f32(0)
    for _ in 0..<400 {
        nav_test_step(f)
        c:=&f.nav.classes[0]
        for &tile in c.mesh.tiles {
            if !tile.used || slice.contains(published[:count],tile.data.coord) || count==len(published) {continue}
            published[count]=tile.data.coord
            count+=1
            rect:=ai.nav_tile_rect(c.config,tile.data.coord)
            away:=max(f32)
            for source in f.sources.items[:f.sources.count] {
                outside:=mm.Vec2{max(rect.min.x-source.position.x,0,source.position.x-rect.max.x),max(rect.min.z-source.position.z,0,source.position.z-rect.max.z)}
                away=min(away,max(linalg.length(outside)-source.distance,0))
            }
            testing.expectf(t,away>=farthest-1e-3,"tile %v, %.1f m from the sources, published after one %.1f m from them",tile.data.coord,away,farthest)
            farthest=max(farthest,away)
        }
        if f.nav.count>0 && f.nav.classes[0].pending==0 && count>0 {break}
    }
    testing.expect(t,count>16 && farthest>25)
    testing.expect_value(t,f.problems.count,0)
}

// An agent that waits for its path far from the simulation sources gets the
// tiles it stands on and goes to before the nearer ones: it walks while most
// of the floor still waits for its build.
@(test)
the_tiles_a_waiting_agent_needs_build_before_those_nearer_the_sources :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    nav_test_box(f,{0,-0.5,0},{30,0.5,30})
    f.nav_settings.builds=1
    f.sources.items[0]={position={-26,0,-26}}
    f.sources.count=1
    e:=agents_test_walker(f,{26,0,26})
    nav_test_settle(f)
    nav_move_to(&f.nav_requests,e,{22,0,22})
    left:=-1
    for _ in 0..<400 {
        agents_test_step(f)
        p,_:=core.get(&f.paths,e)
        if f.nav.count>0 && p.state!=.Waiting {left=f.nav.classes[0].pending;break}
    }
    testing.expectf(t,left>20,"it found its path with %d tiles left to build",left)
    testing.expect_value(t,f.problems.count,0)
}

// The tile between an agent and its goal still waits for its build: the agent
// walks to where its partial path ends and waits there without arriving, and
// goes on to its goal once the tile is built.
@(test)
an_agent_cut_short_by_a_tile_not_built_yet_goes_on_once_it_is :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    nav_test_box(f,{0,-0.5,1.5},{18,0.5,1.5})
    wall:=nav_test_box(f,{4.8,1,1.5},{0.3,1,2})
    nav_test_settled(t,f)
    // The wall goes where the collision is not loaded: its tile waits, keeping the wall.
    append(&f.unloaded,mm.Aabb{{1,-1,-1},{8.6,3,4}})
    core.push(&f.ground.unloaded,mm.Aabb{})
    core.destroy(&f.entities,wall)
    to:=mm.Vec3{14,0,1.5}
    e:=agents_test_walker(f,{-14,0,1.5})
    nav_test_settle(f)
    nav_move_to(&f.nav_requests,e,to)
    arrived:=false
    for _ in 0..<600 {
        agents_test_step(f)
        clear(&f.ground.unloaded.items)
        for event in f.nav_events.items {arrived|=event.entity==e && event.kind==.Arrived}
    }
    pose,_:=core.get(&f.worlds,e)
    p,_:=core.get(&f.paths,e)
    testing.expectf(t,!arrived && p.state!=.Arrived && p.goal==to && pose.position.x>2,"it is %v at %v, arrived %v",p.state,pose.position,arrived)
    clear(&f.unloaded)
    core.push(&f.ground.unloaded,mm.Aabb{})
    for _ in 0..<600 {
        agents_test_step(f)
        clear(&f.ground.unloaded.items)
        if p,_=core.get(&f.paths,e);p.state==.Arrived {break}
    }
    pose,_=core.get(&f.worlds,e)
    testing.expectf(t,p.state==.Arrived && !p.partial && linalg.distance(pose.position.xz,to.xz)<0.5,"it is %v at %v",p.state,pose.position)
    testing.expect_value(t,f.problems.count,0)
}

@(test)
moving_collision_builds_again_only_the_tiles_it_touches :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    nav_test_box(f,{0,-0.5,0},{10,0.5,10})
    region:=core.create(&f.entities)
    core.add(&f.transforms,region,core.Transform{{0,0,0},1,{1,1,1}})
    core.add(&f.bounds,region,Nav_Bounds{})
    core.add(&f.volumes,region,volume.box({10,4,10}))
    wall:=nav_test_box(f,{0,1,0},{0.5,1,10})
    nav_test_settled(t,f)
    _,status:=nav_test_path(f,{-5,0,0},{5,0,0})
    testing.expect_value(t,status,ai.Search_Status.No_Path)
    built:=f.nav.stats.built
    tiles:=0
    for &tile in f.nav.classes[0].mesh.tiles {if tile.used {tiles+=1}}
    // The wall slides away to the side: the way opens.
    core.add(&f.transforms,wall,core.Transform{{0,1,14},1,{1,1,1}})
    nav_test_settled(t,f)
    _,status=nav_test_path(f,{-5,0,0},{5,0,0})
    testing.expect_value(t,status,ai.Search_Status.Found)
    rebuilt:=f.nav.stats.built+f.nav.stats.emptied-built
    testing.expect(t,rebuilt>0 && rebuilt<u64(tiles))
}

@(test)
tiles_where_the_collision_is_not_loaded_keep_what_they_have_until_it_loads :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    nav_test_box(f,{0,-0.5,0},{10,0.5,10})
    region:=core.create(&f.entities)
    core.add(&f.transforms,region,core.Transform{{0,0,0},1,{1,1,1}})
    core.add(&f.bounds,region,Nav_Bounds{})
    core.add(&f.volumes,region,volume.box({10,4,10}))
    wall:=nav_test_box(f,{0,1,0},{0.5,1,10})
    nav_test_settled(t,f)
    _,status:=nav_test_path(f,{-5,0,0},{5,0,0})
    testing.expect_value(t,status,ai.Search_Status.No_Path)
    built:=f.nav.stats.built+f.nav.stats.emptied
    // The wall leaves where a paging library says the collision is not loaded: nothing is built there.
    append(&f.unloaded,mm.Aabb{{-2,-1,-12},{2,3,12}})
    core.push(&f.ground.unloaded,mm.Aabb{})
    core.destroy(&f.entities,wall)
    nav_test_settled(t,f)
    _,status=nav_test_path(f,{-5,0,0},{5,0,0})
    testing.expect_value(t,status,ai.Search_Status.No_Path)
    testing.expect_value(t,f.nav.stats.built+f.nav.stats.emptied,built)
    unloaded:=0
    it:=base.hash_map_iterator(&f.nav.classes[0].marks)
    for _,mark in base.hash_map_iterate(&it) {if mark.unloaded {unloaded+=1}}
    testing.expect(t,unloaded>0)
    // It loads: the tiles build from what is there now.
    clear(&f.unloaded)
    core.push(&f.ground.unloaded,mm.Aabb{})
    nav_test_settled(t,f)
    _,status=nav_test_path(f,{-5,0,0},{5,0,0})
    testing.expect_value(t,status,ai.Search_Status.Found)
    testing.expect(t,f.nav.stats.built+f.nav.stats.emptied>built)
}

// The order the static collision gives its triangles in depends on how its
// shapes were added: the same triangles are the same input.
@(test)
the_hash_of_triangles_does_not_depend_on_their_order :: proc(t:^testing.T) {
    vertices:=[][3]f32{{0,0,0},{1,0,0},{0,0,1},{5,1,5},{6,1,5},{5,1,6}}
    first:=triangles_hash(vertices,{0,1,2,3,4,5})
    testing.expect_value(t,triangles_hash(vertices,{3,4,5,0,1,2}),first)
    moved:=[][3]f32{{5,1,5},{6,1,5},{5,1,6},{0,0,0},{1,0,0},{0,0,1}}
    testing.expect_value(t,triangles_hash(moved,{0,1,2,3,4,5}),first)
    testing.expect(t,triangles_hash(vertices,{0,1,2})!=first,"other triangles are another input")
}

// In a run, the tiles that read only where the terrain is not loaded go, and
// one that reads across its edge waits and keeps what it has; the edited
// world keeps them all. Loaded again, they come back from the bake of the
// scene with their hashes and the build finds them unchanged.
@(test)
the_tiles_where_the_terrain_is_not_loaded_go_in_a_run_and_come_back_from_the_bake :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    nav_test_box(f,{0,-0.5,0},{10,0.5,10})
    region:=core.create(&f.entities)
    core.add(&f.transforms,region,core.Transform{{0,0,0},1,{1,1,1}})
    core.add(&f.bounds,region,Nav_Bounds{})
    core.add(&f.volumes,region,volume.box({10,4,10}))
    nav_test_settled(t,f)
    root:=base.test_folder(t,"nav-paging")
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=root,capacity=8})) {return}
    defer host.assets_destroy(&assets)
    f.root.scene={0x6e6176,1}
    id:=navmesh_id(f.root.scene)
    bytes,error:=bake_bytes(&f.nav,id,&assets.types,allocator=context.temp_allocator)
    testing.expect_value(t,error,asset.Error.None)
    testing.expect_value(t,asset.registry_memory_set(&assets.registry,"scene.navmesh",bytes),asset.Error.None)
    baked:=nav_test_tiles(&f.nav)
    navigation_free(&f.nav)
    f.app.assets=&assets
    nav_test_step(f)
    testing.expect(t,len(f.builds.bakes)==1 && f.builds.bakes[0].id==id)
    testing.expect(t,baked>0 && nav_test_tiles(&f.nav)==baked && f.nav.stats.built==0)
    nav_test_settled(t,f)
    testing.expect_value(t,f.problems.count,0)
    mesh:=&f.nav.classes[0].mesh
    marks:=&f.nav.classes[0].marks
    far,near:=ai.nav_mesh_coord(mesh,{-9,0,0}),ai.nav_mesh_coord(mesh,{-4,0,0})
    tile:=ai.nav_mesh_tile_at(mesh,far)
    if !testing.expect(t,far!=near && tile!=nil && ai.nav_mesh_tile_at(mesh,near)!=nil) {return}
    hash:=tile.data.hash
    before,built:=nav_test_tiles(&f.nav),f.nav.stats.built+f.nav.stats.emptied
    // The terrain west of x=0 is not loaded: the edited world keeps its tiles.
    append(&f.unloaded,mm.Aabb{{-40,-1e4,-40},{0,1e4,40}})
    core.push(&f.ground.unloaded,mm.Aabb{})
    nav_test_settled(t,f)
    testing.expect_value(t,nav_test_tiles(&f.nav),before)
    testing.expect_value(t,f.nav.stats.dropped,0)
    // In a run, the tiles that read only there go.
    f.time.playing=true
    nav_test_settled(t,f)
    testing.expect(t,f.nav.stats.dropped>0 && nav_test_tiles(&f.nav)==before-int(f.nav.stats.dropped))
    testing.expect(t,ai.nav_mesh_tile_at(mesh,far)==nil && base.hash_map_ptr(marks,coord_key(far))==nil)
    // Marked, the one that reads across x=0 waits for the terrain and keeps what it has.
    mark_box(&f.nav,{{-4,-1,-1},{-3,1,1}},{f.builds.bounds[:],f.builds.air[:],f.builds.water[:],f.builds.dry[:]})
    nav_test_settled(t,f)
    waiting:=base.hash_map_ptr(marks,coord_key(near))
    testing.expect(t,ai.nav_mesh_tile_at(mesh,near)!=nil && waiting!=nil && waiting.dirty && waiting.unloaded)
    // Loaded: they come back from the bake as they were, and none is built.
    unchanged:=f.nav.stats.unchanged
    clear(&f.unloaded)
    core.push(&f.ground.unloaded,mm.Aabb{})
    nav_test_settled(t,f)
    testing.expect_value(t,nav_test_tiles(&f.nav),before)
    testing.expect_value(t,f.nav.stats.built+f.nav.stats.emptied,built)
    testing.expect(t,f.nav.stats.unchanged>unchanged)
    back:=ai.nav_mesh_tile_at(mesh,far)
    mark:=base.hash_map_ptr(marks,coord_key(far))
    testing.expect(t,back!=nil && back.data.hash==hash && mark!=nil && mark.hash==hash)
    _,status:=nav_test_path(f,{-9,0,0},{9,0,0})
    testing.expect_value(t,status,ai.Search_Status.Found)
    testing.expect_value(t,f.problems.count,0)
}

// A section that streams keeps its tiles while it is not on, as the terrain
// that is not loaded; on again, they build from what it has.
@(test)
the_tiles_of_a_section_that_streams_wait_for_it_to_be_on :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    nav_test_box(f,{0,-0.5,0},{10,0.5,10})
    region:=core.create(&f.entities)
    core.add(&f.transforms,region,core.Transform{{0,0,0},1,{1,1,1}})
    core.add(&f.bounds,region,Nav_Bounds{})
    core.add(&f.volumes,region,volume.box({10,4,10}))
    wall:=nav_test_box(f,{0,1,0},{0.5,1,10})
    section:=core.create(&f.entities)
    core.add(&f.references,section,scene.Scene_Reference{scene={1,1},extents={2,3,12},rule=.Spatial,state=.Active,loaded={1,1}})
    core.add(&f.worlds,section,core.World_Transform{transform={rotation=1,scale=1}})
    nav_test_settled(t,f)
    built:=f.nav.stats.built+f.nav.stats.emptied
    // It goes off and its wall with it: nothing is built there.
    core.edit(&f.references,section).streamed=.Loaded
    core.destroy(&f.entities,wall)
    nav_test_settled(t,f)
    _,status:=nav_test_path(f,{-5,0,0},{5,0,0})
    testing.expect_value(t,status,ai.Search_Status.No_Path)
    testing.expect_value(t,f.nav.stats.built+f.nav.stats.emptied,built)
    core.edit(&f.references,section).streamed=.Active
    nav_test_settled(t,f)
    _,status=nav_test_path(f,{-5,0,0},{5,0,0})
    testing.expect_value(t,status,ai.Search_Status.Found)
}

// Without Nav_Bounds the box of the static collision bounds the meshes: a
// terrain that lets its colliders go does not take the tiles with it.
@(test)
the_bounds_of_the_collision_keep_the_tiles_where_it_is_not_loaded :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    nav_test_box(f,{-6,-0.5,0},{6,0.5,6})
    far:=nav_test_box(f,{6,-0.5,0},{6,0.5,6})
    nav_test_settled(t,f)
    tiles :: proc(f:^Nav_Test) -> (count:int) {for &tile in f.nav.classes[0].mesh.tiles {if tile.used {count+=1}};return}
    before:=tiles(f)
    append(&f.unloaded,mm.Aabb{{0.5,-1e4,-7},{13,1e4,7}})
    core.push(&f.ground.unloaded,mm.Aabb{})
    core.destroy(&f.entities,far)
    nav_test_settled(t,f)
    testing.expect_value(t,tiles(f),before)
    _,status:=nav_test_path(f,{-8,0,0},{8,0,0})
    testing.expect_value(t,status,ai.Search_Status.Found)
}

// Its box is the Volume of its entity: the strip grows and goes with it, and
// an area whose entity has no box Volume blocks nothing and says so.
@(test)
a_blocked_area_takes_the_surface_under_the_volume_of_its_entity :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    f.nav_settings.classes[0].jump_across=4
    nav_test_box(f,{0,-0.5,0},{10,0.5,10})
    zone:=core.create(&f.entities)
    core.add(&f.transforms,zone,core.Transform{{0,0,0},1,{1,1,1}})
    core.add(&f.areas,zone,Nav_Area{area=AREA_BLOCKED})
    core.add(&f.volumes,zone,volume.box({1,2,10}))
    nav_test_settled(t,f)
    // An agent that cannot jump: one that can jumps over the strip, by the links generated across it.
    _,status:=nav_test_path(f,{-5,0,0},{5,0,0},{})
    testing.expect_value(t,status,ai.Search_Status.No_Path)
    _,status=nav_test_path(f,{-5,0,0},{5,0,0})
    testing.expect_value(t,status,ai.Search_Status.Found)
    // A strip that leaves a way round its end.
    core.edit(&f.volumes,zone).extents={1,2,4}
    nav_test_settled(t,f)
    _,status=nav_test_path(f,{-5,0,0},{5,0,0},{})
    testing.expect_value(t,status,ai.Search_Status.Found)
    core.edit(&f.volumes,zone).extents={1,2,10}
    nav_test_settled(t,f)
    _,status=nav_test_path(f,{-5,0,0},{5,0,0},{})
    testing.expect_value(t,status,ai.Search_Status.No_Path)
    // An outline blocks by its loop: an L across the floor whose notch, inside its box, keeps its floor.
    core.edit(&f.volumes,zone)^=volume.outline(4)
    core.add(&f.splines,zone,volume.Spline{count=6,points={0={position={-1,0,-10}},1={position={1,0,-10}},2={position={1,0,8}},3={position={6,0,8}},4={position={6,0,10}},5={position={-1,0,10}}}})
    nav_test_settled(t,f)
    _,status=nav_test_path(f,{-5,0,0},{5,0,0},{})
    testing.expect_value(t,status,ai.Search_Status.No_Path)
    _,status=nav_test_path(f,{3,0,0},{5,0,0},{})
    testing.expect_value(t,status,ai.Search_Status.Found)
    for shapeless in ([2]bool{false,true}) {

        if shapeless {core.remove(&f.volumes,zone)} else {core.edit(&f.volumes,zone)^=volume.plane()}
        nav_test_settled(t,f)
        _,status=nav_test_path(f,{-5,0,0},{5,0,0},{})
        testing.expect_value(t,status,ai.Search_Status.Found)
        testing.expect(t,core.problem_find(&f.problems,zone,"navigation.volume")!=nil)
    }
    // A sphere blocks by the octagon around it: this one leaves no floor where the path starts.
    core.add(&f.volumes,zone,volume.sphere(10))
    nav_test_settled(t,f)
    _,status=nav_test_path(f,{-5,0,0},{5,0,0},{})
    testing.expect_value(t,status,ai.Search_Status.Invalid)
    core.remove(&f.areas,zone)
    nav_test_settled(t,f)
    _,status=nav_test_path(f,{-5,0,0},{5,0,0},{})
    testing.expect_value(t,status,ai.Search_Status.Found)
}

// Two roofs 2.5 m apart over a street 6 m down: the class jumps 1.2 m up and
// 4 m across and drops 4 m, so it jumps from roof to roof but cannot drop to
// the street, nor jump back up to the higher roof.
@(test)
links_are_generated_between_roofs_for_what_the_class_can_do :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    nav_test_box(f,{0,-6.5,0},{12,0.5,12})
    nav_test_box(f,{-4,-3,0},{2.75,3,3})
    nav_test_box(f,{4,-2.5,0},{2.75,3.5,3})
    nav_test_settled(t,f)
    for link in f.nav.classes[0].mesh.links {
        testing.expect(t,!link.used,"the default class generates no links")
    }
    f.nav_settings.classes[0].jump_up,f.nav_settings.classes[0].jump_across,f.nav_settings.classes[0].drop=1.2,4,4
    nav_test_settled(t,f)
    mesh:=&f.nav.classes[0].mesh
    across,down:=0,0
    for &link in mesh.links {
        if !link.used || link.desc.owner&LINK_OWNER_GENERATED==0 {continue}
        if link.desc.need.down>4.5 {down+=1}
        if (link.desc.start.x<0)!=(link.desc.end.x<0) && link.desc.start.y>-1 && link.desc.end.y>-1 {across+=1}
    }
    testing.expect(t,across>=2 && down==0)
    can:=ai.Nav_Need{up=1.2,across=4,down=4}
    corners,status:=nav_test_path(f,{-5,0,0},{5,1,0},can)
    testing.expect_value(t,status,ai.Search_Status.Found)
    jumped:=false
    for c in corners.items[:corners.count] {jumped|=.Link in c.flags}
    testing.expect(t,jumped)
    // One that cannot jump stays on its roof.
    _,status=nav_test_path(f,{-5,0,0},{5,1,0},{})
    testing.expect_value(t,status,ai.Search_Status.No_Path)
    // An agent jumps as far as its gravity lets it: under four times the gravity
    // (Character.gravity_scale) the gap is too wide, and it stays on its roof.
    for scale in ([?]f32{1,4}) {
        e:=agents_test_walker(f,{-5,0,0})
        nav_test_settle(f)
        core.edit(&f.characters,e).gravity_scale=scale
        nav_move_to(&f.nav_requests,e,{5,1,0})
        arrived,_,crossed,_:=agents_test_travel(f,e,8)
        pose,_:=core.get(&f.worlds,e)
        if scale==1 {
            testing.expectf(t,arrived && len(crossed)==1 && crossed[0]==LINK_JUMP,"it arrives %v by the links %v",arrived,crossed)
        } else {
            p,_:=core.get(&f.paths,e)
            partial:=false
            for event in f.nav_events.items {partial|=event.entity==e && event.kind==.Arrived_Partial}
            testing.expect(t,partial)
            testing.expectf(t,!arrived && p.state==.Arrived_Partial && p.partial && pose.position.x<0 && pose.position.y>-0.5,"it is %v at %v",p.state,pose.position)
        }
        core.destroy(&f.entities,e)
    }
    // A wall between the roofs closes the arc: the links go.
    nav_test_box(f,{0,0,0},{0.25,6,6})
    nav_test_settled(t,f)
    for &link in mesh.links {
        if !link.used || link.desc.owner&LINK_OWNER_GENERATED==0 {continue}
        testing.expect(t,(link.desc.start.x<0)==(link.desc.end.x<0) || link.desc.start.y< -1 || link.desc.end.y< -1)
    }
}

// A body that drops steps off the edge first: a platform lower than the drop of
// the class gets drop links down from its edges, and a path from it to the
// floor takes one.
@(test)
a_platform_gets_drop_links_off_its_edges :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    nav_test_box(f,{0,-0.5,0},{10,0.5,10})
    nav_test_box(f,{0,1.75,0},{3,1.75,3})
    f.nav_settings.classes[0].drop=4
    nav_test_settled(t,f)
    drops:=0
    for &link in f.nav.classes[0].mesh.links {
        if link.used && link.desc.kind==u8(LINK_DROP) {
            drops+=1
            testing.expect(t,link.desc.start.y>3 && link.desc.end.y<1)
        }
    }
    testing.expect(t,drops>=4)
    corners,status:=nav_test_path(f,{0,3.5,0},{0,0,8},{down=4})
    testing.expect_value(t,status,ai.Search_Status.Found)
    dropped:=false
    for c in corners.items[:corners.count] {dropped|=.Link in c.flags}
    testing.expect(t,dropped)
}

@(test)
a_link_component_joins_what_the_mesh_does_not :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    f.nav_settings.classes[0].jump_up,f.nav_settings.classes[0].jump_across,f.nav_settings.classes[0].drop=0,0,0
    nav_test_box(f,{-4,-0.5,0},{2.5,0.5,3})
    nav_test_box(f,{4,1.5,0},{2.5,0.5,3})
    ladder:=core.create(&f.entities)
    core.add(&f.transforms,ladder,core.Transform{{-2,0,0},1,{1,1,1}})
    core.add(&f.links,ladder,Nav_Link{enabled=true,end={4,2,0},kind=LINK_LADDER,two_way=true,area=AREA_WALKABLE})
    nav_test_settled(t,f)
    _,status:=nav_test_path(f,{-5,0,0},{5,2,0},{})
    testing.expect_value(t,status,ai.Search_Status.No_Path)
    climber:=ai.Nav_Need{abilities=1<<u32(ABILITY_LADDER)}
    corners,found:=nav_test_path(f,{-5,0,0},{5,2,0},climber)
    testing.expect_value(t,found,ai.Search_Status.Found)
    _,status=nav_test_path(f,{5,2,0},{-5,0,0},climber)
    testing.expect_value(t,status,ai.Search_Status.Found)
    at:=core.entity_map_index(&f.builds.links,ladder)
    ref:=f.builds.links.values[at].refs[0]
    mesh:=&f.nav.classes[0].mesh
    stats:=f.nav.stats
    for enabled in ([2]bool{false,true}) {
        core.edit(&f.links,ladder).enabled=enabled
        nav_test_step(f)
        link:=ai.nav_link_of(mesh,ref)
        testing.expect(t,link!=nil && link.enabled==enabled && link.desc.owner==u64(ladder))
        testing.expect(t,f.nav.stats==stats && f.nav.classes[0].pending==0)
        _,status=nav_test_path(f,{-5,0,0},{5,2,0},climber)
        testing.expect_value(t,status,ai.Search_Status.Found if enabled else ai.Search_Status.No_Path)
    }
    core.remove(&f.links,ladder)
    nav_test_settled(t,f)
    _,status=nav_test_path(f,{-5,0,0},{5,2,0},climber)
    testing.expect_value(t,status,ai.Search_Status.No_Path)
}

// A jump of a Nav_Link is checked against the physics as a generated one: a
// low ceiling over the gap leaves it out of the class until it goes, and a
// wall that comes where it lands takes it out again.
@(test)
the_arc_of_a_link_component_is_checked_against_the_collision :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    f.nav_settings.classes[0].jump_up,f.nav_settings.classes[0].jump_across,f.nav_settings.classes[0].drop=0,0,0
    nav_test_box(f,{-4,-0.5,0},{2.5,0.5,3})
    nav_test_box(f,{4,-0.5,0},{2.5,0.5,3})
    ceiling:=nav_test_box(f,{0,0.9,0},{1.6,0.2,3})
    jump:=core.create(&f.entities)
    core.add(&f.transforms,jump,core.Transform{{-2,0,0},1,{1,1,1}})
    core.add(&f.links,jump,Nav_Link{enabled=true,end={4,0,0},kind=LINK_JUMP,two_way=true,area=AREA_WALKABLE})
    nav_test_settled(t,f)
    jumper:=ai.Nav_Need{up=1,down=1,across=5}
    _,status:=nav_test_path(f,{-5,0,0},{5,0,0},jumper)
    testing.expect_value(t,status,ai.Search_Status.No_Path)
    testing.expect(t,core.problem_find(&f.problems,jump,"navigation.link_arc")!=nil,"the blocked arc is a problem of the link")
    core.destroy(&f.entities,ceiling)
    nav_test_settled(t,f)
    corners,found:=nav_test_path(f,{-5,0,0},{5,0,0},jumper)
    testing.expect_value(t,found,ai.Search_Status.Found)
    crossed:=false
    for c in corners.items[:corners.count] {crossed|=.Link in c.flags}
    testing.expect(t,crossed)
    _,status=nav_test_path(f,{5,0,0},{-5,0,0},jumper)
    testing.expect_value(t,status,ai.Search_Status.Found)
    // A wall where it lands takes it out again.
    nav_test_box(f,{2.3,1.8,0},{0.3,1,3})
    nav_test_settled(t,f)
    _,status=nav_test_path(f,{-5,0,0},{5,0,0},jumper)
    testing.expect_value(t,status,ai.Search_Status.No_Path)
}

@(test)
a_copied_navigation_keeps_its_meshes_and_builds_again_only_what_changed :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    nav_test_box(f,{0,-0.5,0},{10,0.5,10})
    nav_test_settled(t,f)
    copied:Navigation
    testing.expect(t,navigation_copy(&copied,&f.nav))
    defer navigation_free(&copied)
    testing.expect(t,copied.uid==0 && copied.count==3)
    stats:=f.nav.stats
    // The copy goes to the builds as a world they did not see, but with the meshes of its collision:
    // they neither build nor check a tile.
    navigation_free(&f.nav)
    f.nav=copied
    copied={}
    nav_test_settled(t,f)
    testing.expect(t,f.nav.uid!=0 && f.nav.stats.built==stats.built && f.nav.stats.unchanged==stats.unchanged)
}

// What pressing Play does to what the builds see: the Navigation and the
// physics of the run are copies of those of the edited world (the copy of
// the physics begins its change log again), and the builds of the world of
// the run start having seen nothing of it.
@(private)
nav_test_play :: proc(t:^testing.T,f:^Nav_Test) {
    played:Navigation
    testing.expect(t,navigation_copy(&played,&f.nav))
    navigation_free(&f.nav)
    f.nav=played
    physics:phys.Physics_State
    testing.expect(t,phys.physics_state_copy(&physics,&f.state))
    phys.physics_state_free(&f.state)
    f.state=physics
    navigation_builds_free(&f.builds)
    f.builds={}
    f.time={dt=1.0/60,playing=true}
}

// The tiles a gather of their input looked at, built or not.
@(private)
nav_test_checked :: proc(n:^Navigation) -> u64 {return n.stats.built+n.stats.emptied+n.stats.unchanged+n.stats.discarded}

// A run copied from a world whose meshes settled starts with them: it
// builds and checks no tile, and builds again only where something changes
// after: an obstacle that comes or moves, the static collision, the settings.
@(test)
a_run_copied_from_a_settled_world_builds_no_tile_again :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    nav_test_box(f,{0,-0.5,0},{20,0.5,20})
    nav_test_settled(t,f)
    tiles:=nav_test_tiles(&f.nav)
    testing.expect(t,tiles>=9)
    checked,built:=nav_test_checked(&f.nav),f.nav.stats.built
    nav_test_play(t,f)
    nav_test_settled(t,f)
    testing.expect_value(t,nav_test_checked(&f.nav),checked)
    testing.expect_value(t,f.nav.stats.built,built)
    testing.expect_value(t,nav_test_tiles(&f.nav),tiles)
    _,found:=nav_test_path(f,{-15,0,-15},{15,0,15})
    testing.expect_value(t,found,ai.Search_Status.Found)
    // An obstacle that comes to rest carves the tiles under it, and those only.
    obstacle:=core.create(&f.entities)
    core.add(&f.transforms,obstacle,core.Transform{{5,0.5,5},1,{1,1,1}})
    core.add(&f.obstacles,obstacle,Nav_Obstacle{})
    core.add(&f.volumes,obstacle,volume.box({0.5,0.5,0.5}))
    nav_test_settled(t,f)
    carved:=f.nav.stats.built-built
    testing.expect(t,carved>0 && carved<u64(tiles),"the tiles under the obstacle are built, not the others")
    // It moves: where it was and where it is are built again.
    built=f.nav.stats.built
    core.edit(&f.transforms,obstacle).position={-5,0.5,-5}
    nav_test_settled(t,f)
    testing.expect(t,f.nav.stats.built>built && f.nav.stats.built-built<u64(tiles))
    // A wall across the floor in the run: its tiles build, and no way crosses it.
    built=f.nav.stats.built
    nav_test_box(f,{0,1,0},{0.3,1,20.5})
    nav_test_settled(t,f)
    testing.expect(t,f.nav.stats.built>built && f.nav.stats.built-built<u64(tiles))
    _,found=nav_test_path(f,{-15,0,-15},{15,0,15})
    testing.expect_value(t,found,ai.Search_Status.No_Path)
    // Other settings make every mesh again.
    built=f.nav.stats.built
    f.nav_settings.classes[0].radius+=0.1
    nav_test_settled(t,f)
    testing.expect(t,f.nav.stats.built-built>=u64(tiles))
}

// A run copied while tiles still waited to build, or were building, builds
// them in the run, and only them: the copy keeps their marks.
@(test)
a_run_copied_before_its_tiles_settled_builds_those_that_waited :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    nav_test_box(f,{0,-0.5,0},{20,0.5,20})
    nav_test_settled(t,f)
    tiles:=nav_test_tiles(&f.nav)
    _,found:=nav_test_path(f,{-15,0,-15},{15,0,15})
    testing.expect_value(t,found,ai.Search_Status.Found)
    built:=f.nav.stats.built
    // A wall across the floor marks its tiles; one tick starts some of them, and the run is copied then.
    nav_test_box(f,{0,1,0},{0.3,1,20.5})
    nav_test_step(f)
    pending:=0
    for i in 0..<f.nav.count {pending+=f.nav.classes[i].pending}
    testing.expect(t,pending>0,"tiles wait for a build when the run is copied")
    nav_test_play(t,f)
    nav_test_settled(t,f)
    _,found=nav_test_path(f,{-15,0,-15},{15,0,15})
    testing.expect_value(t,found,ai.Search_Status.No_Path)
    testing.expect(t,f.nav.stats.built>built && f.nav.stats.built-built<u64(tiles),"the tiles of the wall build, not the others")
}

@(test)
the_class_of_an_agent_is_the_smallest_that_holds_it :: proc(t:^testing.T) {
    n:Navigation
    n.classes[0].class=NAVIGATION_SETTINGS_DEFAULT.classes[0]
    n.classes[1].class={name={0='B'},radius=1,height=3,climb=0.3,max_slope=0.7}
    n.count=2
    human:=phys.character_default()
    class,_,_:=class_of(&n,human,phys.collider_character(),{1,1,1},.Surface)
    testing.expect_value(t,class,0)
    class,_,_=class_of(&n,human,phys.collider_character(0.8,2.5),{1,1,1},.Surface)
    testing.expect_value(t,class,1)
    class,_,_=class_of(&n,human,phys.collider_character(0.3,1.8),{2,1.5,2},.Surface)
    testing.expect_value(t,class,1)
    radius,height:f32
    class,radius,height=class_of(&n,human,phys.collider_character(2,4),{1,1,1},.Surface)
    testing.expect(t,class==-1 && abs(radius-2)<1e-4 && abs(height-4)<1e-4)
    steep:=human
    steep.max_slope=0.3
    class,_,_=class_of(&n,steep,phys.collider_character(),{1,1,1},.Surface)
    testing.expect_value(t,class,-1)
    // Who flies takes a class of the air, and only them, whatever its step and slope.
    class,_,_=class_of(&n,human,phys.collider_character(),{1,1,1},.Air)
    testing.expect_value(t,class,-1)
    n.classes[2].class={name={0='F'},space=.Air,radius=0.5,height=2}
    n.count=3
    class,_,_=class_of(&n,steep,phys.collider_character(),{1,1,1},.Air)
    testing.expect_value(t,class,2)
    class,_,_=class_of(&n,human,phys.collider_character(0.3,0.9),{1,1,1},.Surface)
    testing.expect_value(t,class,0)
    zombie:=phys.Collision_Preset(2)
    n.classes[1].class.collision=zombie
    capsule:=phys.collider_character()
    capsule.preset=zombie
    class,_,_=class_of(&n,human,capsule,{1,1,1},.Surface)
    testing.expect_value(t,class,1)
    class,_,_=class_of(&n,human,capsule,{1,1,1},.Surface,0)
    testing.expect_value(t,class,0)
    n.classes[1].class.climb=human.step_height+1
    class,_,_=class_of(&n,human,capsule,{1,1,1},.Surface)
    testing.expect_value(t,class,-1)
    capsule.preset=phys.Collision_Preset(3)
    class,_,_=class_of(&n,human,capsule,{1,1,1},.Surface)
    testing.expect_value(t,class,0)
}

@(test)
a_jump_launch_lands_on_the_end_of_its_link :: proc(t:^testing.T) {
    from,to:=mm.Vec3{0,0,0},mm.Vec3{3,1,0}
    g:=f32(9.81)
    velocity,_,total:=jump_launch(from,to,LINK_JUMP,g)
    // Integrate the flight in small steps.
    p,v:=from,velocity
    top:=f32(0)
    dt:=total/1000
    for _ in 0..<1000 {
        v.y-=g*dt
        p+=v*dt
        top=max(top,p.y)
    }
    testing.expect(t,linalg.length(p-to)<0.05)
    testing.expect(t,abs(top-(1+ai.NAV_JUMP_CLEARANCE))<0.05)
}

@(test)
a_baked_navmesh_reads_back_the_same_tiles_and_links :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    f.nav_settings.classes[0].jump_up,f.nav_settings.classes[0].jump_across=1.2,4
    nav_test_box(f,{0,-6.5,0},{12,0.5,12})
    nav_test_box(f,{-4,-3,0},{2.75,3,3})
    nav_test_box(f,{4,-2.5,0},{2.75,3.5,3})
    nav_test_settled(t,f)
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    bytes,error:=bake_bytes(&f.nav,{1,2},&types)
    defer delete(bytes)
    testing.expect_value(t,error,asset.Error.None)
    file:asset.Asset
    testing.expect_value(t,asset.asset_open(&file,bytes),asset.Error.None)
    defer asset.asset_close(&file)
    back:Navigation
    defer navigation_free(&back)
    testing.expect(t,navigation_configure(&back,&f.nav_settings,&f.collision,&f.problems))
    count,status:=bake_read(&back,&file,&types)
    tiles,links,generated:=0,0,0
    for &tile in f.nav.classes[0].mesh.tiles {if tile.used {tiles+=1}}
    for &link in f.nav.classes[0].mesh.links {if link.used && link.desc.owner&LINK_OWNER_GENERATED!=0 {generated+=1}}
    for &link in back.classes[0].mesh.links {if link.used {links+=1}}
    testing.expect(t,status==.Ok && count==tiles && tiles>0 && links==generated && generated>0)
    // Every tile reads back as it was, with its hash in its mark.
    for &tile in f.nav.classes[0].mesh.tiles {
        if !tile.used {continue}
        other:=ai.nav_mesh_tile_at(&back.classes[0].mesh,tile.data.coord)
        testing.expect(t,other!=nil)
        if other==nil {continue}
        testing.expect(t,len(other.data.polys)==len(tile.data.polys) && other.data.hash==tile.data.hash && other.data.bounds==tile.data.bounds)
        for p,i in tile.data.polys {testing.expect(t,other.data.polys[i]==p)}
        mark:=base.hash_map_ptr(&back.classes[0].marks,coord_key(tile.data.coord))
        testing.expect(t,mark!=nil && mark.hash==tile.data.hash)
    }
    // A class made of other collision is not seeded with the tiles of the bake.
    other:=f.nav_settings
    other.classes[0].collision=phys.Collision_Preset(2)
    collision:=f.collision
    testing.expect_value(t,phys.collision_preset_setting_set(&collision,{preset=phys.Collision_Preset(2),belongs=phys.collision_layers(phys.Collision_Category(2)),collides=phys.COLLISION_LAYERS_ALL}),phys.Collision_Error.None)
    mismatch:Navigation
    defer navigation_free(&mismatch)
    testing.expect(t,navigation_configure(&mismatch,&other,&collision,&f.problems))
    _,status=bake_read(&mismatch,&file,&types,problems=&f.problems)
    testing.expect(t,status==.Mismatch && core.problem_find(&f.problems,core.NONE,"nav.bake_mismatch")!=nil)
    for tile in mismatch.classes[0].mesh.tiles {testing.expect(t,!tile.used)}
    // Another version is not read and leaves the meshes alone.
    file.blob.header.kind_version+=1
    _,status=bake_read(&back,&file,&types)
    testing.expect(t,status==.Invalid)
}

@(private)
volume_agent :: proc(f:^Nav_Test,feet:[3]f32,space:Nav_Space,amphibian:=false) -> core.Entity {
    e:=core.create(&f.entities)
    core.add(&f.transforms,e,core.Transform{feet,1,{1,1,1}})
    core.add(&f.colliders,e,phys.collider_character(0.25,0.8))
    character:=phys.character_default()
    if amphibian || space==.Water {character.density=1000}
    core.add(&f.characters,e,character)
    core.add(&f.moves,e,phys.Character_Move{})
    core.add(&f.bodies,e,core.Motion{})
    if amphibian || space==.Air {core.add(&f.walks,e,locomotion.WALK_DEFAULT)}
    if space==.Air {
        core.add(&f.flights,e,locomotion.Fly{speed=3,acceleration=20})
        if !amphibian {locomotion.set_mode(&f.loco,e,locomotion.MODE_FLYING)}
    } else {
        core.add(&f.swims,e,locomotion.Swim{speed=2,acceleration=8,depth=1.2,surface_offset=0.25})
    }
    core.add(&f.inputs,e,input.Move_Input{})
    core.add(&f.agents,e,NAV_AGENT_DEFAULT)
    return e
}

@(private)
nav_test_cross :: proc(f:^Nav_Test,time:core.Time) {
    navigation_crossing(&f.run,&f.paths,&f.inputs,core.ref(&f.seat_state),core.ref(&f.places),&f.loco,core.read(&f.moves),core.read(&f.characters),core.read(&f.walks),core.read(&f.bodies),core.read(&f.worlds),core.ref(&f.state),core.ref(&f.nav_crossings),time,core.ref(&f.sync_check),&f.problems)
}

@(private)
nav_test_agents :: proc(f:^Nav_Test,time:core.Time) {
    navigation_agents(core.ref(&f.nav),&f.run,core.read(&f.agents),&f.paths,&f.nav_requests,&f.build_requests,&f.nav_events,&f.inputs,core.read(&f.links),core.read(&f.seats),core.ref(&f.seat_state),core.read(&f.characters),core.read(&f.loco_states),core.read(&f.colliders),core.read(&f.walks),core.read(&f.flights),core.read(&f.swims),core.read(&f.character_states),&f.bodies,core.read(&f.worlds),core.read(&f.obstacles),core.read(&f.volumes),core.read(&f.splines),&f.loco,core.ref(&f.state),core.ref(&f.builds),&f.fars,
        &f.roamings,&f.disabled,{&f.transforms,core.read(&f.parents),&f.places,&f.jumps},&f.requests,&f.nav_crossings,core.ref(&f.sources),time,&f.app.jobs,&f.problems,core.ref(&f.sync_check))
}

@(private)
agents_test_step :: proc(f:^Nav_Test,late:Maybe(core.Place_Request)=nil,replay:=false) {
    clear(&f.nav_events.items) // the log of a tick, as its readers are handed it
    clear(&f.loco_events.items)
    time:=core.Time{tick=f.tick,seconds=f64(f.tick)/60,dt=1.0/60,playing=true,resimulating=replay}
    f.tick+=1
    nav_test_settle(f)
    input.input_seat_index(core.ref(&f.entities),core.read(&f.seats),&f.seat_state,nil)
    phys.physics_pose_targets(&f.state,core.read(&f.replicas),&f.transforms,
        core.read(&f.parents),core.read(&f.rigids),core.read(&f.characters))
    for row in 0..<core.count(&f.transforms) {
        e:=core.entity_at(&f.transforms,row)
        t:=mm.Transform(core.at(&f.transforms,row))
        if w:=core.edit(&f.worlds,e);w!=nil {w.transform=t} else {core.add(&f.worlds,e,core.World_Transform{transform=t})}
    }
    nav_test_settle(f)
    nav_test_agents(f,time)
    nav_test_settle(f)
    if asked,ok:=late.(core.Place_Request);ok {
        core.place({&f.transforms,core.read(&f.parents),&f.places,&f.jumps},
                   asked.entity,asked.position,asked.rotation,at_rest=asked.at_rest)
    }
    nav_test_cross(f,time)
    locomotion.locomotion_prepare(core.read(&f.characters),core.read(&f.colliders),&f.loco_states,&f.moves,core.read(&f.remotes),
        core.read(&f.walks),core.read(&f.flights),core.read(&f.swims),&f.loco,time,&f.problems)
    nav_test_settle(f)
    locomotion.locomotion_step(core.read(&f.characters),core.read(&f.colliders),&f.loco_states,&f.moves,&f.inputs,core.read(&f.walks),core.read(&f.flights),core.read(&f.swims),core.read(&f.character_states),core.read(&f.bodies),core.read(&f.transforms),core.read(&f.parents),core.read(&f.remotes),core.ref(&f.state),core.ref(&f.places),{},{},time,core.CLOCK_DEFAULT,&f.problems)
    nav_test_settle(f)
    phys.physics_places(&f.places,&f.requests,core.ref(&f.state),core.read(&f.rigids),core.read(&f.characters))
    phys.physics_step(
        &f.state,core.ref(&f.settings),&f.requests,&f.events,&f.meshes,&f.app,time,
        core.read(&f.rigids),core.read(&f.colliders),core.read(&f.characters),&f.moves,
        &f.joints,core.read(&f.statics),core.read(&f.parents),core.read(&f.names),
        &f.transforms,&f.bodies,core.read(&f.replicas),&f.character_states,&f.joint_states,core.read(&f.fluids),&f.joint_requests,core.ref(&f.collision),core.ref(&f.sync_check),&f.simulation_hash,nil,&f.problems,{},core.read(&f.volumes),{},{},{},core.ref(&f.hierarchy),{},{},{},{},nil,nil,
    )
    nav_test_settle(f)
    locomotion.locomotion_settle(&f.loco_states,core.read(&f.characters),core.read(&f.walks),
        core.read(&f.swims),core.read(&f.character_states),core.read(&f.remotes),
        &f.loco_events,time,&f.app,&f.problems)
    if !f.unasked {builds_want(&f.builds)}
    if !time.resimulating || !f.sync_check.on {nav_adopt(f)}
    navigation_build(&f.nav,&f.builds,core.ref(&f.nav_settings),core.ref(&f.root),core.ref(&f.state),&f.build_requests,core.read(&f.bounds),core.read(&f.areas),core.read(&f.links),core.read(&f.obstacles),core.read(&f.colliders),core.read(&f.volumes),core.read(&f.splines),time,core.read(&f.transforms),core.read(&f.parents),core.ref(&f.ground),core.ref(&f.sources),core.read(&f.nav_sources),core.read(&f.paths),test_world_ref(&f.w),core.read(&f.references),core.read(&f.worlds),core.read(&f.ids),&f.app,&f.problems,core.read(&f.agents),core.read(&f.characters),core.read(&f.walks),core.read(&f.flights),core.read(&f.swims),core.ref(&f.sync_check))
}

// A world with meshes and no agent spends nothing on them: no memory for the
// searches and no gathering of what agents step aside from, until one comes.
@(test)
a_world_without_agents_prepares_no_search :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    nav_test_box(f,{5,-0.5,2},{8,0.5,4})
    nav_test_settled(t,f)
    obstacle:=core.create(&f.entities)
    core.add(&f.transforms,obstacle,core.Transform{{5,0.5,2},1,{1,1,1}})
    core.add(&f.obstacles,obstacle,Nav_Obstacle{})
    core.add(&f.volumes,obstacle,volume.box({0.5,0.5,0.5}))
    for _ in 0..<3 {agents_test_step(f)}
    testing.expect(t,f.nav.ready && f.nav.count>0)
    testing.expect(t,len(f.run.query.points)==0 && len(f.run.refs)==0 && len(f.run.near)==0)
    agents_test_walker(f,{2,0,2})
    for _ in 0..<3 {agents_test_step(f)}
    testing.expect(t,len(f.run.query.points)>0 && len(f.run.near)>0)
    testing.expect(t,len(f.run.volume_query.points)==0 && len(f.run.medium_query.points)==0)
    testing.expect(t,len(f.run.coarse.g)==0)
    testing.expect(t,size_of(Nav_Path)<=64)
}

@(test)
agents_pass_each_other_under_a_cave_wall_in_air_and_water :: proc(t:^testing.T) {
    for space in ([]Nav_Space{.Air,.Water}) {
        f:=nav_fixture(t)
        f.nav_settings.classes[1].space=space
        f.nav_settings.classes[1].height=0.9
        nav_test_box(f,{5,-0.5,2},{8,0.5,4})
        nav_test_box(f,{5,6.25,2},{0.5,3.75,3})
        bounds:=core.create(&f.entities)
        core.add(&f.transforms,bounds,core.Transform{{5,5,2},1,{1,1,1}})
        core.add(&f.volumes,bounds,volume.box({5,5,2}))
        if space==.Air {
            core.add(&f.bounds,bounds,Nav_Bounds{air=true})
        } else {
            core.add(&f.fluids,bounds,phys.FLUID_DEFAULT)
            dry:=core.create(&f.entities)
            core.add(&f.transforms,dry,core.Transform{{8.5,2,2},1,{1,1,1}})
            core.add(&f.fluids,dry,phys.Fluid{priority=1})
            core.add(&f.volumes,dry,volume.box({1.5,1.5,2}))
            nav_test_step(f)
        }
        nav_test_settled(t,f)
        testing.expect(t,f.nav.count==3 && class_in_volume(&f.nav,1))
        v:=&f.nav.classes[1].volume
        _,_,inside:=ai.nav_volume_find_nearest(v,{2,6,2},{0.1,0.1,0.1})
        testing.expect(t,inside)
        if space==.Water {
            _,_,in_dry:=ai.nav_volume_find_nearest(v,{8.5,2,2},{0.1,0.1,0.1})
            testing.expect(t,!in_dry)
        }
        a:=volume_agent(f,{2,6,2},space)
        b:=volume_agent(f,{8,6,2},space)
        nav_move_to(&f.nav_requests,a,{8,6,2})
        nav_move_to(&f.nav_requests,b,{2,6,2})
        least,lowest:=f32(1e9),f32(1e9)
        arrived:[2]bool
        seconds:=30 if space==.Air else 40
        for _ in 0..<60*seconds {
            agents_test_step(f)
            pa,_:=core.get(&f.worlds,a)
            pb,_:=core.get(&f.worlds,b)
            least=min(least,linalg.distance(pa.position,pb.position))
            lowest=min(lowest,pa.position.y,pb.position.y)
            for p in ([2]mm.Vec3{pa.position,pb.position}) {
                testing.expect(t,!(p.x>4.3 && p.x<5.7 && p.y+0.8>2.55))
                if space==.Water {testing.expect(t,!(p.x>7.2 && p.y+0.4<3.3 && p.y+0.4>0.7))}
            }
            for e,i in ([2]core.Entity{a,b}) {
                if p,ok:=core.get(&f.paths,e);ok {
                    testing.expect(t,p.state!=.Failed)
                    arrived[i]|=p.state==.Arrived
                }
            }
            if arrived[0] && arrived[1] {break}
        }
        testing.expectf(t,arrived[0] && arrived[1],"%v arrived %v",space,arrived)
        testing.expectf(t,lowest<1.6 && least>0.5,"%v lowest %v, separation %v",space,lowest,least)
        if space==.Air {
            pa,_:=core.get(&f.worlds,a)
            testing.expectf(t,linalg.distance(pa.position+{0,0.4,0},mm.Vec3{8,6,2})<0.5,"a ends at %v",pa.position)
        }
    }
}

@(test)
the_ground_under_deep_water_is_of_the_water_and_only_swimmers_cross_it :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    // A floor across a pool three metres deep over its far half, with a strip of shallows around it.
    nav_test_box(f,{8,-0.5,4},{8,0.5,4})
    pool:=core.create(&f.entities)
    core.add(&f.transforms,pool,core.Transform{{8,1.5,4},1,{1,1,1}})
    core.add(&f.fluids,pool,phys.FLUID_DEFAULT)
    core.add(&f.volumes,pool,volume.box({3,1.5,4.5}))
    nav_test_step(f)
    nav_test_settled(t,f)
    walker:=agent_avoids(NAV_AGENT_DEFAULT,false)
    testing.expect(t,walker&Nav_Areas(1<<u64(AREA_WATER))!=0 && agent_avoids(NAV_AGENT_DEFAULT,true)==NAV_AGENT_DEFAULT.avoid)
    _,status:=nav_test_path(f,{1,0,4},{8,0,4})
    testing.expect_value(t,status,ai.Search_Status.Found)
    // The middle of the pool is its deep ground: a walker that cannot swim does not get there.
    _,status=nav_test_path(f,{1,0,4},{8,0,4},avoid=walker)
    testing.expect(t,status!=.Found)
    _,status=nav_test_path(f,{1,0,4},{15,0,4},avoid=walker)
    testing.expect(t,status!=.Found)
}

// Sections in a row along x, each with its own floor: the first holds x in
// [-30, -10], the second [-10, 10] and the third [10, 30].
@(private)
Row_Sections :: struct {references,floors:[3]core.Entity,boxes:[3]mm.Aabb,keys:[3]u64}

@(private)
nav_test_sections :: proc(f:^Nav_Test,count:int) -> (s:Row_Sections) {
    for i in 0..<count {
        x:=f32(i-1)*20
        s.floors[i]=nav_test_box(f,{x,-0.5,0},{10,0.5,6})
        e:=core.create(&f.entities)
        reference:=scene.Scene_Reference{scene={1,u64(i+1)},extents={10,3,6},rule=.Spatial,state=.Active,loaded={1,u64(i+1)}}
        world:=core.World_Transform{transform={position={x,0,0},rotation=1,scale=1}}
        core.add(&f.references,e,reference)
        core.add(&f.worlds,e,world)
        core.add(&f.ids,e,core.Id{base.Entity_Id(100+i)})
        s.references[i],s.boxes[i],s.keys[i]=e,scene.section_bounds(reference,world.transform),u64(100+i)
    }
    return
}

// The section goes away, and its floor with it.
@(private)
nav_test_drop :: proc(f:^Nav_Test,s:^Row_Sections,i:int) {
    reference:=core.edit(&f.references,s.references[i])
    reference.loaded,reference.state={},.Unloaded
    core.destroy(&f.entities,s.floors[i])
}

@(private)
nav_test_tiles :: proc(n:^Navigation) -> (count:int) {
    for &tile in n.classes[0].mesh.tiles {if tile.used {count+=1}}
    return
}

// Each section bakes the tiles over its box; a world that reads the two
// bakes has one mesh across their border, and the scene that holds them
// keeps only the coarse graph of both.
@(test)
the_tiles_two_sections_bake_join_at_their_border :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    s:=nav_test_sections(f,2)
    nav_test_settled(t,f)
    testing.expect_value(t,len(f.nav.classes[0].coarse.regions),2)
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    first,e1:=bake_bytes(&f.nav,{1,1},&types,{within=true,inside=s.boxes[0]})
    defer delete(first)
    second,e2:=bake_bytes(&f.nav,{1,2},&types,{within=true,inside=s.boxes[1]})
    defer delete(second)
    root,e3:=bake_bytes(&f.nav,{1,3},&types,{outside=s.boxes[:2],coarse=true})
    defer delete(root)
    testing.expect(t,e1==.None && e2==.None && e3==.None)
    back:Navigation
    defer navigation_free(&back)
    testing.expect(t,navigation_configure(&back,&f.nav_settings,&f.collision,&f.problems))
    read :: proc(t:^testing.T,n:^Navigation,bytes:[]u8,types:^asset.Types) -> int {
        file:asset.Asset
        testing.expect_value(t,asset.asset_open(&file,bytes),asset.Error.None)
        defer asset.asset_close(&file)
        count,status:=bake_read(n,&file,types)
        testing.expect(t,status==.Ok)
        return count
    }
    // The scene keeps no tile: the boxes of its sections cover them all.
    testing.expect_value(t,read(t,&back,root,&types),0)
    testing.expect_value(t,len(back.classes[0].coarse.regions),2)
    a:=read(t,&back,first,&types)
    _,status:=nav_test_path(f,{-25,0,0},{5,0,0},other=&back)
    testing.expect(t,a>0 && status!=.Found)
    // The tiles on the border are in both bakes and read once.
    b:=read(t,&back,second,&types)
    testing.expect_value(t,a+b,nav_test_tiles(&f.nav))
    testing.expect_value(t,nav_test_tiles(&back),nav_test_tiles(&f.nav))
    corners,found:=nav_test_path(f,{-25,0,0},{5,0,0},other=&back)
    testing.expect_value(t,found,ai.Search_Status.Found)
    testing.expect(t,corners.count>=2 && abs(corners_length(corners.items[:corners.count])-30)<1)
}

// A section that goes away takes the tiles only it covers, and keeps those
// it shares with a section here; back, its bake puts them in again before
// they are built, and the tiles are what they were.
@(test)
the_tiles_of_a_section_go_with_it_and_come_back_with_its_bake :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    s:=nav_test_sections(f,3)
    nav_test_settled(t,f)
    before:=nav_test_tiles(&f.nav)
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    bytes,error:=bake_bytes(&f.nav,navmesh_id({1,2}),&types,{within=true,inside=s.boxes[1]})
    defer delete(bytes)
    testing.expect_value(t,error,asset.Error.None)
    mesh:=&f.nav.classes[0].mesh
    middle,border:=ai.nav_mesh_coord(mesh,{1,0,1}),ai.nav_mesh_coord(mesh,{-9,0,1})
    nav_test_drop(f,&s,1)
    nav_test_settled(t,f)
    testing.expect(t,f.nav.stats.dropped>0 && nav_test_tiles(&f.nav)<before)
    testing.expect(t,ai.nav_mesh_tile_at(mesh,middle)==nil && ai.nav_mesh_tile_at(mesh,border)!=nil)
    // Its part of the coarse graph stays.
    testing.expect(t,ai.nav_coarse_region(&f.nav.classes[0].coarse,s.keys[1])!=nil)
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=base.test_folder(t,"nav-section"),capacity=8})) {return}
    defer host.assets_destroy(&assets)
    f.app.assets=&assets
    testing.expect_value(t,asset.registry_memory_set(&assets.registry,"middle.navmesh",bytes),asset.Error.None)
    nav_test_step(f)
    testing.expect_value(t,len(f.builds.bakes),0)
    reference:=core.edit(&f.references,s.references[1])
    reference.loaded,reference.state={1,2},.Active
    s.floors[1]=nav_test_box(f,{0,-0.5,0},{10,0.5,6})
    nav_test_step(f)
    testing.expect(t,len(f.builds.bakes)==1 && f.builds.bakes[0].id==navmesh_id(reference.loaded))
    testing.expect(t,ai.nav_mesh_tile_at(mesh,middle)!=nil)
    nav_test_settled(t,f)
    testing.expect_value(t,nav_test_tiles(&f.nav),before)
    _,status:=nav_test_path(f,{-25,0,0},{25,0,0})
    testing.expect_value(t,status,ai.Search_Status.Found)

    // A copied mesh can intentionally lack a tile present in the original section bake.
    restored:Navigation
    if !testing.expect(t,navigation_copy(&restored,&f.nav)) {return}
    navigation_free(&f.nav)
    f.nav=restored
    navigation_builds_free(&f.builds)
    f.builds={}
    testing.expect(t,ai.nav_mesh_remove_tile(&f.nav.classes[0].mesh,middle))
    nav_test_step(f)
    testing.expect(t,len(f.builds.bakes)==1 && ai.nav_mesh_tile_at(&f.nav.classes[0].mesh,middle)==nil)
}

// Settled with sections here and away, ticks that change nothing build,
// drop and make nothing, and look at nothing.
@(test)
nothing_changes_while_nothing_does :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    s:=nav_test_sections(f,3)
    // An obstacle, a link and an agent's path, each a row the build reads.
    obstacle:=core.create(&f.entities)
    core.add(&f.transforms,obstacle,core.Transform{{-20,0.5,0},1,{1,1,1}})
    core.add(&f.obstacles,obstacle,Nav_Obstacle{})
    core.add(&f.volumes,obstacle,volume.box({0.5,0.5,0.5}))
    ladder:=core.create(&f.entities)
    core.add(&f.transforms,ladder,core.Transform{{-25,0,2},1,{1,1,1}})
    core.add(&f.links,ladder,Nav_Link{enabled=true,end={3,0,0},kind=LINK_LADDER,area=AREA_WALKABLE})
    walker:=core.create(&f.entities)
    core.add(&f.worlds,walker,core.World_Transform{transform={position={-15,0,0},rotation=1,scale=1}})
    core.add(&f.paths,walker,Nav_Path{goal={-25,0,0},state=.Waiting})
    nav_test_settled(t,f)
    nav_test_drop(f,&s,1)
    nav_test_settled(t,f)
    revision,stats,coarse:=f.nav.revision,f.nav.stats,f.builds.coarse_revision
    nav_test_step(f)
    looked:=f.builds.looked
    nav_test_step(f,120)
    testing.expect_value(t,f.nav.revision,revision)
    testing.expect_value(t,f.nav.stats,stats)
    testing.expect_value(t,f.builds.coarse_revision,coarse)
    // Nor do they go through a row of a table, a mark or a build.
    testing.expect_value(t,f.builds.looked,looked)
}

// Two sections in a column, as down a well: the upper holds y in [-1, 5] with
// its floor at 0 for x below 4, the lower y in [-7, -1] with its floor at -3,
// and the edge of the upper drops onto the lower.
@(private)
Well_Sections :: struct {upper,lower,floor,ground:core.Entity,keys:[2]u64}

@(private)
nav_test_well :: proc(f:^Nav_Test) -> (w:Well_Sections) {
    w.floor=nav_test_box(f,{-3,-0.5,0},{7,0.5,6})
    w.ground=nav_test_box(f,{0,-3.5,0},{10,0.5,6})
    for i in 0..<2 {
        e:=core.create(&f.entities)
        reference:=scene.Scene_Reference{scene={1,u64(i+1)},extents={10,3,6},rule=.Spatial,state=.Active,loaded={1,u64(i+1)}}
        core.add(&f.references,e,reference)
        core.add(&f.worlds,e,core.World_Transform{transform={position={0,2 if i==0 else -4,0},rotation=1,scale=1}})
        core.add(&f.ids,e,core.Id{base.Entity_Id(200+i)})
        w.keys[i]=u64(200+i)
        if i==0 {w.upper=e} else {w.lower=e}
    }
    return
}

// With the lower section of the well away, the tiles of the upper one, which
// read its column, build from what is here: a wall there cuts the floor. Made
// again, the upper section keeps the portal down the well.
@(test)
the_tiles_over_a_section_away_build_from_what_is_here :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    f.nav_settings.classes[0].drop=4
    w:=nav_test_well(f)
    nav_test_settled(t,f)
    down :: proc(c:^ai.Nav_Coarse,w:Well_Sections) -> bool {
        region:=ai.nav_coarse_region(c,w.keys[0])
        if region==nil {return false}
        for p in c.portals[region.portal_first:][:region.portal_count] {if p.outside==w.keys[1] {return true}}
        return false
    }
    testing.expect(t,down(&f.nav.classes[0].coarse,w))
    reference:=core.edit(&f.references,w.lower)
    reference.loaded,reference.state={},.Unloaded
    core.destroy(&f.entities,w.ground)
    nav_test_settled(t,f)
    _,status:=nav_test_path(f,{-8,0,0},{2,0,0})
    testing.expect_value(t,status,ai.Search_Status.Found)
    nav_test_box(f,{-3,1,0},{0.5,1,7})
    nav_test_settled(t,f)
    _,status=nav_test_path(f,{-8,0,0},{2,0,0})
    testing.expect_value(t,status,ai.Search_Status.No_Path)
    testing.expect(t,down(&f.nav.classes[0].coarse,w))
}

// A walking character that navigation moves.
@(private)
agents_test_walker :: proc(f:^Nav_Test,feet:[3]f32) -> core.Entity {
    e:=bodyless_player(f,feet)
    core.add(&f.walks,e,locomotion.WALK_DEFAULT)
    core.add(&f.inputs,e,input.Move_Input{})
    core.add(&f.agents,e,NAV_AGENT_DEFAULT)
    return e
}

// The middle section is not loaded: an agent from the first to the third
// walks to the portal its way enters it by, goes on far and off through it,
// and comes out on the mesh of the third, where it walks to its goal.
@(test)
an_agent_crosses_a_section_that_is_not_loaded_and_comes_out_in_the_next :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    s:=nav_test_sections(f,3)
    nav_test_settled(t,f)
    coarse:=&f.nav.classes[0].coarse
    middle:=ai.nav_coarse_region(coarse,s.keys[1])
    testing.expect(t,len(coarse.regions)==3 && middle!=nil && middle.portal_count>=2)
    // The middle one has portals toward both sides, each with its twin.
    sides:[2]bool
    for p in coarse.portals[middle.portal_first:][:middle.portal_count] {
        testing.expect(t,p.twin>=0 && (p.outside==s.keys[0] || p.outside==s.keys[2]))
        sides[0]|=p.outside==s.keys[0]
        sides[1]|=p.outside==s.keys[2]
    }
    testing.expect(t,sides=={true,true})
    nav_test_drop(f,&s,1)
    nav_test_settled(t,f)
    walker:=agents_test_walker(f,{-25,0,0})
    goal:=mm.Vec3{25,0,0}
    nav_move_to(&f.nav_requests,walker,goal)
    far,roamed,arrived,through:=false,false,false,false
    entries:=0
    lowest:=f32(1e9)
    for _ in 0..<60*40 {
        agents_test_step(f)
        pose,_:=core.get(&f.worlds,walker)
        lowest=min(lowest,pose.position.y)
        now:=core.raw_row(core.raw(&f.fars),walker)>=0
        if now {
            if !far {entries+=1}
            roamed|=core.raw_row(core.raw(&f.roamings),walker)>=0
            through|=abs(pose.position.x)<8
            testing.expect(t,core.entity_off(&f.entities,walker))
        }
        far=now
        if p,ok:=core.get(&f.paths,walker);ok {
            testing.expect(t,p.state!=.Failed)
            if p.state==.Arrived {arrived=true;break}
        }
    }
    testing.expectf(t,entries==1 && roamed && through && arrived,"far %d times, roaming %v, through the middle %v, arrived %v",entries,roamed,through,arrived)
    testing.expectf(t,lowest>-1,"it fell to %v",lowest)
    pose,_:=core.get(&f.worlds,walker)
    testing.expectf(t,linalg.length(mm.Vec3{pose.position.x-goal.x,0,pose.position.z-goal.z})<1,"it ends at %v",pose.position)
    agents_test_step(f)
    testing.expect(t,!core.entity_off(&f.entities,walker) && core.raw_row(core.raw(&f.fars),walker)<0 && !core.has(&f.roamings,walker))
}

// Steps until the agent is far and has arrived there, off.
@(private)
agents_test_far_arrival :: proc(t:^testing.T,f:^Nav_Test,e:core.Entity) -> bool {
    for _ in 0..<60*30 {
        agents_test_step(f)
        far:=cast(^Nav_Far)core.raw_find(core.raw(&f.fars),type_info_of(Nav_Far),e)
        if far!=nil && far.arrived {
            p:=cast(^Nav_Path)core.raw_find(core.raw(&f.paths),type_info_of(Nav_Path),e)
            return p!=nil && p.state==.Arrived && core.entity_off(&f.entities,e)
        }
    }
    return false
}

@(test)
far_progress_survives_snapshots_and_saves_but_is_not_authored :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    e:=core.create(&f.entities)
    core.add(&f.ids,e,{value=1})
    core.add(&f.disabled,e,{})
    core.add(&f.fars,e,{arrived=true,spare=0.25})
    test_world_settle(&f.w)
    snapshot:=new(Nav_World)
    defer free(snapshot)
    if !test_world_init(t,snapshot) {return}
    defer test_world_destroy(snapshot)
    if !testing.expect(t,test_world_copy(snapshot,&f.w)) {return}
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    for saved in ([2]bool{false,true}) {
        doc:asset.Scene
        _,err:=scene.capture(test_world_ref(snapshot),&doc,&types,{id={1,2},root=e,saved=saved})
        if !testing.expect_value(t,err,scene.Error.None) {return}
        defer asset.scene_destroy(&doc)
        far,found:=asset.scene_get(&doc,1,"Nav_Far",Nav_Far)
        testing.expect(t,found==saved && (!saved || far.arrived && far.spare==0.25))
    }
}

// An agent whose goal is in a section that is not loaded gets there far and
// off; when the section loads where it is, it is put on its mesh, arrived.
@(test)
an_agent_that_arrives_far_appears_when_its_section_loads :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    s:=nav_test_sections(f,3)
    nav_test_settled(t,f)
    nav_test_drop(f,&s,1)
    nav_test_settled(t,f)
    walker:=agents_test_walker(f,{-25,0,0})
    nav_move_to(&f.nav_requests,walker,{2,0,1})
    testing.expect(t,agents_test_far_arrival(t,f,walker))
    pose,_:=core.get(&f.worlds,walker)
    testing.expectf(t,linalg.length(pose.position-mm.Vec3{2,0,1})<0.5,"it got to %v",pose.position)
    // It stays where it got while its section is away.
    for _ in 0..<60 {agents_test_step(f)}
    testing.expect(t,core.entity_off(&f.entities,walker))
    reference:=core.edit(&f.references,s.references[1])
    reference.loaded,reference.state={1,2},.Active
    s.floors[1]=nav_test_box(f,{0,-0.5,0},{10,0.5,6})
    told:=false
    for _ in 0..<60*10 {
        agents_test_step(f)
        for event in f.nav_events.items {told|=event.kind==.Arrived && event.entity==walker}
        if !core.entity_off(&f.entities,walker) {break}
    }
    testing.expect(t,!core.entity_off(&f.entities,walker) && told)
    testing.expect(t,!core.has(&f.inputs,walker),"a returning agent has no move from its old path")
    p,ok:=core.get(&f.paths,walker)
    testing.expect(t,ok && p.state==.Arrived && core.raw_row(core.raw(&f.fars),walker)<0)
    // On the mesh, and it stands there.
    for _ in 0..<30 {agents_test_step(f)}
    pose,_=core.get(&f.worlds,walker)
    testing.expectf(t,linalg.length(mm.Vec3{pose.position.x-2,0,pose.position.z-1})<0.5 && abs(pose.position.y)<0.5,"it stands at %v",pose.position)
    mesh:=&f.nav.classes[0].mesh
    filter:=filter_make(&f.nav_settings,{},{})
    _,_,on:=ai.nav_find_nearest(mesh,pose.position,{0.1,1,0.1},&filter)
    testing.expect(t,on)
}

// Asked to go back while it is far, an agent walks out of the section that
// is not loaded and on to its goal.
@(test)
an_agent_far_takes_the_requests_of_the_game :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    s:=nav_test_sections(f,3)
    nav_test_settled(t,f)
    nav_test_drop(f,&s,1)
    nav_test_settled(t,f)
    walker:=agents_test_walker(f,{-25,0,0})
    nav_move_to(&f.nav_requests,walker,{0,0,0})
    testing.expect(t,agents_test_far_arrival(t,f,walker))
    back:=mm.Vec3{-25,0,2}
    nav_move_to(&f.nav_requests,walker,back)
    arrived:=false
    for _ in 0..<60*30 {
        agents_test_step(f)
        if p,ok:=core.get(&f.paths,walker);ok && p.state==.Arrived {arrived=true;break}
    }
    pose,_:=core.get(&f.worlds,walker)
    testing.expectf(t,arrived && linalg.length(mm.Vec3{pose.position.x-back.x,0,pose.position.z-back.z})<1,"arrived %v at %v",arrived,pose.position)
    testing.expect_value(t,f.problems.count,0)
}

// Asked to wander, a walker beside the edge of its floor and a flier under the ceiling of its air pick
// points they reach within the radius, never one outside.
@(test)
agents_wander_only_to_points_they_reach :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    f.nav_settings.classes[1]={name={0='B',1='i',2='r',3='d'},space=.Air,radius=0.3,height=0.9}
    nav_test_box(f,{0,-0.5,0},{6,0.5,6})
    air:=core.create(&f.entities)
    core.add(&f.transforms,air,core.Transform{{0,2,0},1,{1,1,1}})
    core.add(&f.bounds,air,Nav_Bounds{air=true})
    core.add(&f.volumes,air,volume.box({6,2,6}))
    nav_test_settled(t,f)
    RADIUS :: f32(5)
    walker,flier:=agents_test_walker(f,{5.3,0,5.3}),volume_agent(f,{5,2.6,5},.Air)
    agents_test_step(f)
    for e in ([]core.Entity{walker,flier}) {
        away:=0
        for _ in 0..<40 {
            pose,_:=core.get(&f.worlds,e)
            nav_wander(&f.nav_requests,e,RADIUS)
            agents_test_step(f)
            p,_:=core.get(&f.paths,e)
            testing.expectf(t,p.state!=.Failed && linalg.length((p.goal-pose.position).xz)<=RADIUS+0.5 && abs(p.goal.x)<6 && abs(p.goal.z)<6,
                "%v at %v wanders to %v",p.state,pose.position,p.goal)
            if linalg.length(p.goal-pose.position)>1 {away+=1}
        }
        testing.expectf(t,away>=30,"it stays where it is %d times of 40",40-away)
    }
    testing.expectf(t,f.problems.count==0,"%v",core.problems_list(&f.problems))
}

// Three sections in a row along x, tall enough to fly in, with the air of
// one Nav_Bounds over them from 0 to 10 m; in the middle one a wall from 2.5 m
// up, with a gap under it. The middle one goes away, wall and all: a flier
// from the first to the third goes far at the portal into it and through it
// by the way its coarse graph has, under where the wall was, not straight.
@(test)
a_flier_far_takes_the_way_through_the_air_of_the_section_away :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    f.nav_settings.classes[1]={name={0='B',1='i',2='r',3='d'},space=.Air,radius=0.3,height=0.9}
    references,floors:[3]core.Entity
    for i in 0..<3 {
        x:=f32(i-1)*20
        floors[i]=nav_test_box(f,{x,-0.5,0},{10,0.5,6})
        e:=core.create(&f.entities)
        core.add(&f.references,e,scene.Scene_Reference{scene={1,u64(i+1)},extents={10,8,6},rule=.Spatial,state=.Active,loaded={1,u64(i+1)}})
        core.add(&f.worlds,e,core.World_Transform{transform={position={x,5,0},rotation=1,scale=1}})
        core.add(&f.ids,e,core.Id{base.Entity_Id(300+i)})
        references[i]=e
    }
    wall:=nav_test_box(f,{0,6.25,0},{0.5,3.75,6})
    air:=core.create(&f.entities)
    core.add(&f.transforms,air,core.Transform{{0,5,0},1,{1,1,1}})
    core.add(&f.bounds,air,Nav_Bounds{air=true})
    core.add(&f.volumes,air,volume.box({30,5,6}))
    // The ways of a region of the air are searched over ticks.
    on_its_way:=0
    for _ in 0..<400 {
        nav_test_step(f)
        if f.builds.region_busy && f.builds.region_class==1 {on_its_way+=1}
        if ai.nav_coarse_region(&f.nav.classes[1].coarse,301)!=nil {break}
    }
    testing.expectf(t,on_its_way>1,"the region was on its way %d ticks",on_its_way)
    nav_test_settled(t,f)
    coarse:=&f.nav.classes[1].coarse
    middle:=ai.nav_coarse_region(coarse,301)
    testing.expect(t,middle!=nil && middle.portal_count>=2)
    reference:=core.edit(&f.references,references[1])
    reference.loaded,reference.state={},.Unloaded
    core.destroy(&f.entities,floors[1])
    core.destroy(&f.entities,wall)
    nav_test_settled(t,f)
    flier:=volume_agent(f,{-25,6,0},.Air)
    goal:=mm.Vec3{25,6,0}
    nav_move_to(&f.nav_requests,flier,goal)
    far,arrived,under:=false,false,false
    entries:=0
    highest:=f32(-1e9)
    for _ in 0..<60*60 {
        agents_test_step(f)
        pose,_:=core.get(&f.worlds,flier)
        now:=core.raw_row(core.raw(&f.fars),flier)>=0
        if now {
            if !far {entries+=1}
            if abs(pose.position.x)<1 {
                highest=max(highest,pose.position.y)
                under=true
            }
        }
        far=now
        if p,ok:=core.get(&f.paths,flier);ok {
            testing.expect(t,p.state!=.Failed)
            if p.state==.Arrived {arrived=true;break}
        }
    }
    testing.expectf(t,entries==1 && under && arrived,"far %d times, under the wall %v, arrived %v",entries,under,arrived)
    // Its feet, under the bottom of the wall less the half of its capsule.
    testing.expectf(t,highest<2.5-0.4,"it went through where the wall was at %v",highest)
    pose,_:=core.get(&f.worlds,flier)
    testing.expectf(t,linalg.distance(pose.position+{0,0.4,0},goal)<1,"it ends at %v",pose.position)
    testing.expect_value(t,f.problems.count,0)
}

// Steps until the agent arrives, and tells what modes the physics gave it and what it crossed.
@(private)
agents_test_travel :: proc(f:^Nav_Test,e:core.Entity,seconds:int) -> (arrived:bool,modes:bit_set[0..<16],crossed:[dynamic]Nav_Link_Kind,failed:bool) {
    crossed=make([dynamic]Nav_Link_Kind,context.temp_allocator)
    for _ in 0..<60*seconds {
        agents_test_step(f)
        c,_:=core.get(&f.loco_states,e)
        if int(c.mode)<16 {modes+={int(c.mode)}}
        for event in f.nav_events.items {if event.entity==e && event.kind==.Crossed {append(&crossed,event.link)}}
        p,_:=core.get(&f.paths,e)
        failed||=p.state==.Failed
        if p.state==.Arrived || p.state==.Arrived_Partial {return !p.partial,modes,crossed,failed}
    }
    return
}

// An agent that walks and swims meets a pool deeper than it wades across
// its way: one plan takes it to the shore, through the volume of the water
// and out on the far side, where it walks to its goal.
@(test)
an_amphibian_walks_into_the_water_at_the_shore_swims_across_and_walks_out :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    nav_test_box(f,{12,-0.5,4},{12,0.5,4})
    pool:=core.create(&f.entities)
    core.add(&f.transforms,pool,core.Transform{{12,1.5,4},1,{1,1,1}})
    core.add(&f.fluids,pool,phys.FLUID_DEFAULT)
    core.add(&f.volumes,pool,volume.box({4,1.5,4}))
    nav_test_step(f)
    nav_test_settled(t,f)
    e:=volume_agent(f,{2,0,4},.Water,amphibian=true)
    nav_move_to(&f.nav_requests,e,{22,0,4})
    for _ in 0..<30 {
        agents_test_step(f)
        if p,_:=core.get(&f.paths,e);p.state==.Moving {break}
    }
    p,_:=core.get(&f.paths,e)
    route:=agent_route(&f.run,e)
    testing.expectf(t,route!=nil && p.state==.Moving && route.medium && p.kind==LINK_SWIM && route.to.x>route.from.x,"its plan crosses into the water: %v %v %v",p.state,route!=nil && route.medium,p.kind)
    arrived,modes,crossed,failed:=agents_test_travel(f,e,60)
    testing.expect(t,arrived && !failed,"it walks out on the far side to its goal")
    testing.expect(t,int(locomotion.MODE_SWIMMING) in modes,"it swims")
    testing.expectf(t,len(crossed)>=2 && crossed[0]==LINK_SWIM && crossed[len(crossed)-1]==LINK_SWIM,"in and out by the shores: %v",crossed)
    at,_:=core.get(&f.worlds,e)
    testing.expectf(t,linalg.distance(at.position,mm.Vec3{22,0,4})<1,"at %v",at.position)
}

// An agent that walks and flies takes off by a Nav_Link of LINK_FLY from the
// ground into the air, flies to the one over a platform it cannot climb, and
// lands there by that link the other way.
@(test)
an_agent_that_walks_and_flies_takes_off_and_lands_by_links_of_the_air :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    f.nav_settings.classes[0].jump_up,f.nav_settings.classes[0].jump_across,f.nav_settings.classes[0].drop=0,0,0
    nav_test_box(f,{12,-0.5,4},{12,0.5,4})
    nav_test_box(f,{20,2,4},{3,2,4})
    sky:=core.create(&f.entities)
    core.add(&f.transforms,sky,core.Transform{{12,5,4},1,{1,1,1}})
    core.add(&f.bounds,sky,Nav_Bounds{air=true})
    core.add(&f.volumes,sky,volume.box({12,5,4}))
    off:=core.create(&f.entities)
    core.add(&f.transforms,off,core.Transform{{4,0,4},1,{1,1,1}})
    core.add(&f.links,off,Nav_Link{enabled=true,end={0,3,0},kind=LINK_FLY,area=AREA_WALKABLE})
    land:=core.create(&f.entities)
    core.add(&f.transforms,land,core.Transform{{19,4,4},1,{1,1,1}})
    core.add(&f.links,land,Nav_Link{enabled=true,end={0,2.5,0},kind=LINK_FLY,two_way=true,area=AREA_WALKABLE})
    nav_test_step(f)
    nav_test_settled(t,f)
    for &link in f.nav.classes[0].mesh.links {testing.expect(t,!link.used || link.desc.kind!=u8(LINK_FLY),"a take-off is no link of the mesh")}
    e:=volume_agent(f,{1,0,4},.Air,amphibian=true)
    nav_move_to(&f.nav_requests,e,{21,4,4})
    arrived,modes,crossed,failed:=agents_test_travel(f,e,60)
    testing.expect(t,arrived && !failed,"it gets onto the platform")
    testing.expect(t,int(locomotion.MODE_FLYING) in modes,"it flies")
    testing.expectf(t,len(crossed)>=2 && crossed[0]==LINK_FLY && crossed[len(crossed)-1]==LINK_FLY,"off and down by the links of the air: %v",crossed)
    // It may arrive still falling onto the platform: there it stands.
    for _ in 0..<60 {agents_test_step(f)}
    at,_:=core.get(&f.worlds,e)
    testing.expectf(t,abs(at.position.y-4)<0.1 && at.position.x>17 && at.position.x<23,"on the platform, at %v",at.position)
}

// An agent that the class it names does not hold fails where it is sent, and says so once, as
// any other that cannot get there.
@(test)
an_agent_its_class_does_not_hold_fails_and_says_so_once :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    e:=core.create(&f.entities)
    core.add(&f.transforms,e,core.Transform{{2,0,2},1,{1,1,1}})
    core.add(&f.colliders,e,phys.collider_character(2,4))
    core.add(&f.characters,e,phys.character_default())
    core.add(&f.moves,e,phys.Character_Move{})
    core.add(&f.bodies,e,core.Motion{})
    core.add(&f.walks,e,locomotion.WALK_DEFAULT)
    core.add(&f.inputs,e,input.Move_Input{})
    agent:=NAV_AGENT_DEFAULT;base.text_set(agent.class[:],"Human")
    core.add(&f.agents,e,agent)
    nav_move_to(&f.nav_requests,e,{4,0,2})
    failed:=0
    for _ in 0..<3 {
        agents_test_step(f)
        for event in f.nav_events.items {if event.entity==e && event.kind==.Failed {failed+=1}}
    }
    p,_:=core.get(&f.paths,e)
    testing.expect(t,p.state==.Failed && failed==1)
}

// One seated body opts into navigation and keeps its buttons. The other stays under its seat.
@(test)
a_seated_agent_walks_where_it_is_asked_while_its_seat_drives_it :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    nav_test_box(f,{0,-0.5,0},{10,0.5,10})
    nav_test_settled(t,f)
    walkers:[2]core.Entity
    for &e,i in walkers {
        e=agents_test_walker(f,{-6,0,f32(i)*4-2})
        core.add(&f.seats,core.create(&f.entities),input.Seat{body=e})
    }
    nav_test_settle(f)
    core.edit(&f.agents,walkers[0]).seated=true
    held:=input.action_bit(2) // a button the seat holds
    core.edit(&f.inputs,walkers[0]).buttons=held
    for e,i in walkers {nav_move_to(&f.nav_requests,e,{6,0,f32(i)*4-2})}
    for _ in 0..<30 {agents_test_step(f)}
    seated,_:=core.get(&f.inputs,walkers[0])
    left,_:=core.get(&f.inputs,walkers[1])
    testing.expect(t,seated.world_velocity && seated.move!={} && seated.buttons==held,"it steers and the seat keeps its buttons")
    testing.expect_value(t,left.move,[3]f32{})
    arrived,_,_,failed:=agents_test_travel(f,walkers[0],10)
    testing.expect(t,arrived && !failed,"the seated agent arrives")
    pose,_:=core.get(&f.worlds,walkers[0])
    stayed,_:=core.get(&f.worlds,walkers[1])
    testing.expectf(t,pose.position.x>5,"it walked to %v",pose.position)
    testing.expectf(t,abs(stayed.position.x+6)<0.1,"the other stayed at %v",stayed.position)
    testing.expect_value(t,f.problems.count,0)
}

// Crouched, a walker could go at its crouch_speed (2.5 m/s), and its path goes at 2 (the max_speed of
// its Walk): it goes at 2, for navigation asks for the velocity it planned, which the locomotion
// takes up to the top speed it has.
@(test)
an_agent_goes_at_the_speed_of_its_path_under_its_top_speed :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    nav_test_box(f,{0,-0.5,0},{10,0.5,10})
    nav_test_settled(t,f)
    e:=agents_test_walker(f,{-6,0,0})
    nav_test_settle(f)
    core.edit(&f.walks,e).max_speed=2
    core.edit(&f.inputs,e).buttons=input.action_bit(input.Action(locomotion.Walk_Action.Crouch)) // its actions start at 0
    nav_move_to(&f.nav_requests,e,{6,0,0})
    for _ in 0..<120 {agents_test_step(f)}
    motion,_:=core.get(&f.bodies,e)
    state,_:=core.get(&f.loco_states,e)
    testing.expect_value(t,state.mode,locomotion.MODE_CROUCHING)
    testing.expectf(t,abs(linalg.length(motion.linear.xz)-2)<0.05,"it goes at %v",motion.linear)
}

// One that stands turns to what it is asked to look at, where it stays, until
// it is stopped again.
@(test)
an_agent_that_stands_turns_to_what_it_looks_at :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    nav_test_box(f,{0,-0.5,0},{10,0.5,10})
    nav_test_settled(t,f)
    e:=agents_test_walker(f,{0,0,0})
    for _ in 0..<5 {agents_test_step(f)}
    nav_stop(&f.nav_requests,e)
    nav_look_at(&f.nav_requests,e,{0,0,5})
    for _ in 0..<90 {agents_test_step(f)}
    pose,_:=core.get(&f.worlds,e)
    forward:=mm.quat_forward(pose.rotation)
    testing.expectf(t,forward.z>0.95,"it faces %v",forward)
    testing.expectf(t,linalg.length(pose.position.xz)<0.1,"it stayed, at %v",pose.position)
    // Stopped again, it looks no more: where the game turns it, it stays turned.
    nav_stop(&f.nav_requests,e)
    agents_test_step(f)
    testing.expect(t,input.move_set(&f.inputs,core.ref(&f.seat_state),e,{look_yaw=mm.yaw_of_direction({1,0,0})}))
    for _ in 0..<90 {agents_test_step(f)}
    pose,_=core.get(&f.worlds,e)
    forward=mm.quat_forward(pose.rotation)
    testing.expectf(t,forward.x>0.95,"it faces %v",forward)
}

// Six walkers patrol the paths of the AI arena of the demo, each from another
// point: up a ladder onto a platform, off it by a drop, around a blocked area
// and over a fence by a link the game crosses. Where they crowd at the start
// of a link, stepping aside pushes none off the platform; and one put off the
// level of its way plans again from where it is, as one asked elsewhere in
// the middle of a drop does once it lands.
@(test)
walkers_that_crowd_at_the_start_of_a_link_keep_to_the_mesh :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    VAULT :: Nav_Link_Kind(7)
    ladder_user :: proc(f:^Nav_Test,feet:[3]f32) -> core.Entity {
        e:=agents_test_walker(f,feet)
        nav_test_settle(f)
        core.edit(&f.agents,e).abilities=Nav_Abilities(1<<u32(ABILITY_LADDER))
        return e
    }
    nav_test_box(f,{0,-0.5,0},{20,0.5,15})
    nav_test_box(f,{11,0.9,0},{0.15,0.9,16})
    nav_test_box(f,{-8,1.75,0},{3,1.75,3})
    nav_test_box(f,{-8,1.75,8.5},{3,1.75,3})
    ladder:=core.create(&f.entities)
    core.add(&f.transforms,ladder,core.Transform{{-11.8,0,0},1,{1,1,1}})
    core.add(&f.links,ladder,Nav_Link{enabled=true,end={1.4,3.5,0},kind=LINK_LADDER,two_way=true,area=AREA_WALKABLE,abilities=Nav_Abilities(1<<u32(ABILITY_LADDER))})
    vault:=core.create(&f.entities)
    core.add(&f.transforms,vault,core.Transform{{10.2,0,0},1,{1,1,1}})
    core.add(&f.links,vault,Nav_Link{enabled=true,end={1.6,0,0},kind=VAULT,two_way=true,area=AREA_WALKABLE})
    zone:=core.create(&f.entities)
    core.add(&f.transforms,zone,core.Transform{{4,0,0},1,{1,1,1}})
    core.add(&f.areas,zone,Nav_Area{area=AREA_BLOCKED})
    core.add(&f.volumes,zone,volume.box({3,1.02,6}))
    f.nav_settings.classes[0].jump_up,f.nav_settings.classes[0].jump_across,f.nav_settings.classes[0].drop=1.2,4,4
    nav_test_settled(t,f)
    points:=[4]mm.Vec3{{-15,0,-10},{-7,3.5,1},{17,0,10},{17,0,-10}}
    walkers:[6]core.Entity
    next,reached,crossing:[6]int
    heights,drops:[6]f32
    for &e,i in walkers {
        e=ladder_user(f,{-15+f32(i%4)*1.5,0,-12+f32(i/4)*1.5})
        next[i]=i%4
        nav_move_to(&f.nav_requests,e,points[next[i]])
    }
    fell:=0
    for _ in 0..<60*120 {
        agents_test_step(f)
        for e,i in walkers {
            p,_:=core.get(&f.paths,e)
            pose,_:=core.get(&f.worlds,e)
            // A fall of a level while it walks, not the end of a drop that lands it.
            drops[i]=drops[i]+heights[i]-pose.position.y if p.state!=.Crossing && pose.position.y<heights[i] else 0
            if drops[i]>1 {fell+=1}
            heights[i]=pose.position.y
            // The game is done with the fence a while after it starts, and navigation puts the
            // walker at its end, as the guards of the demo.
            if p.state==.Crossing && p.manual {
                crossing[i]+=1
                if crossing[i]==36 {nav_crossing_skip(&f.nav_requests,e)}
                continue
            }
            crossing[i]=0
            if p.state!=.Arrived && p.state!=.Failed {continue}
            if p.state==.Arrived {reached[i]+=1}
            next[i]=(next[i]+1)%len(points)
            nav_move_to(&f.nav_requests,e,points[next[i]])
        }
    }
    testing.expectf(t,fell==0,"walkers fell off a level for %d ticks without crossing a link",fell)
    for e,i in walkers {
        pose,_:=core.get(&f.worlds,e)
        p,_:=core.get(&f.paths,e)
        testing.expectf(t,reached[i]>=4,"walker %d reached %d points, at %v, %v",i,reached[i],pose.position,p.state)
    }
    // Put down off the platform as it walks on it, it climbs back by the ladder.
    e:=ladder_user(f,{-10,3.5,-2})
    nav_move_to(&f.nav_requests,e,{-6,3.5,2})
    for _ in 0..<10 {agents_test_step(f)}
    core.place({&f.transforms,core.read(&f.parents),&f.places,nil},e,{-9,0,-5})
    arrived,_,crossed,_:=agents_test_travel(f,e,30)
    testing.expectf(t,arrived && len(crossed)>0 && crossed[0]==LINK_LADDER,"it arrives %v by the links %v",arrived,crossed)
    // Asked elsewhere as it jumps to the roof beside, out of reach of any mesh.
    nav_move_to(&f.nav_requests,e,{-8,3.5,9})
    for _ in 0..<60*10 {
        agents_test_step(f)
        p,_:=core.get(&f.paths,e)
        pose,_:=core.get(&f.worlds,e)
        if p.state==.Crossing && p.kind==LINK_JUMP && abs(pose.position.z-4.25)<0.3 {break}
    }
    nav_move_to(&f.nav_requests,e,{-2,0,-8})
    arrived,_,_,_=agents_test_travel(f,e,30)
    testing.expect(t,arrived,"it goes on from where it lands")
    testing.expect_value(t,f.problems.count,0)
}

// Whether a copy holds what another does: the meshes, and what the looks keep of them.
@(private="file")
nav_test_same :: proc(a,b:^Navigation) -> bool {
    if a.count!=b.count || a.ready!=b.ready || a.revision!=b.revision || a.settings!=b.settings || a.stats!=b.stats || a.uid!=b.uid {return false}
    for i in 0..<a.count {
        x,y:=&a.classes[i],&b.classes[i]
        if x.class!=y.class || x.filter!=y.filter || x.config!=y.config || x.volume_config!=y.volume_config {return false}
        if x.pending!=y.pending || x.ready!=y.ready || x.loading!=y.loading || x.linking!=y.linking || x.marks.count!=y.marks.count {return false}
        it:=base.hash_map_iterator(&x.marks)
        for key,mark in base.hash_map_iterate(&it) {
            other:=base.hash_map_ptr(&y.marks,key)
            if other==nil || other^!=mark^ {return false}
        }
        if !core.value_equal(&x.mesh,&y.mesh,type_info_of(ai.Nav_Mesh)) || !core.value_equal(&x.volume,&y.volume,type_info_of(ai.Nav_Volume)) || !core.value_equal(&x.coarse,&y.coarse,type_info_of(ai.Nav_Coarse)) {return false}
    }
    return true
}

// The copy a history keeps takes the meshes again only when a build changed
// them, and always holds what a whole copy does: also of a world that went
// back to an older copy and built other meshes from there.
@(test)
a_kept_navigation_copies_its_meshes_again_only_when_a_build_changed_them :: proc(t:^testing.T) {
    tracking:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracking,context.allocator)
    defer mem.tracking_allocator_destroy(&tracking)
    kept,whole,first:Navigation
    defer {navigation_free(&kept);navigation_free(&whole);navigation_free(&first)}
    f:=nav_fixture(t)
    nav_test_box(f,{0,-0.5,0},{10,0.5,10})
    nav_test_settled(t,f)
    // How many allocations the copy a history keeps makes of the world as it is, and whether it is what a whole copy holds.
    copies :: proc(t:^testing.T,f:^Nav_Test,tracking:^mem.Tracking_Allocator,kept,whole:^Navigation,what:string) -> (allocations:i64) {
        {
            context.allocator=mem.tracking_allocator(tracking)
            before:=tracking.total_allocation_count
            testing.expectf(t,navigation_copy_kept(kept,&f.nav),"%s: no copy",what)
            allocations=tracking.total_allocation_count-before
            testing.expect(t,navigation_copy(whole,&f.nav))
        }
        testing.expectf(t,nav_test_same(kept,whole),"%s: the copy a history keeps is not what a whole copy holds",what)
        return
    }
    testing.expect(t,navigation_copy(&first,&f.nav))
    testing.expect(t,copies(t,f,&tracking,&kept,&whole,"the first copy")>0)
    testing.expect_value(t,kept.uid,u64(0))
    // Another copy a history keeps, of the same tick as first.
    early,early_whole:Navigation
    defer {navigation_free(&early);navigation_free(&early_whole)}
    testing.expect(t,copies(t,f,&tracking,&early,&early_whole,"another copy")>0)
    nav_test_step(f,3)
    testing.expect_value(t,copies(t,f,&tracking,&kept,&whole,"ticks that build nothing"),0)
    // A wall marks its tiles before any is built: the marks come with the copy, the meshes stay.
    revision:=f.nav.revision
    nav_test_box(f,{2,1,0},{0.3,1,3})
    nav_test_step(f)
    copies(t,f,&tracking,&kept,&whole,"tiles marked")
    nav_test_settled(t,f)
    testing.expect(t,f.nav.revision>revision)
    built:=copies(t,f,&tracking,&kept,&whole,"tiles built")
    // The tiles are held with the world, none copied: the copy takes links of its own for those that changed.
    tiles,held:=0,0
    for &tile,i in f.nav.classes[0].mesh.tiles {
        if !tile.used {continue}
        tiles+=1
        other:=&kept.classes[0].mesh.tiles[i]
        if other.used && raw_data(other.data.block)==raw_data(tile.data.block) && other.links_own && raw_data(other.links)!=raw_data(tile.links) {held+=1}
    }
    testing.expectf(t,tiles>0 && held==tiles && built>0 && int(built)<=tiles,"%d of %d tiles held, %d allocations",held,tiles,built)
    testing.expect_value(t,copies(t,f,&tracking,&kept,&whole,"the same tiles"),0)
    // Other settings make every mesh again, for the same uid: the revision goes on, and the copy takes them.
    f.nav_settings.classes[0].radius+=0.1
    nav_test_settled(t,f)
    testing.expect(t,f.nav.uid==kept.kept[0] && f.nav.revision>kept.kept[1])
    testing.expect(t,copies(t,f,&tracking,&kept,&whole,"meshes of other settings")>0)
    // The world goes back to its first copy, before any build looks at it: the copy of that tick
    // holds its meshes already, and the one of the last tick takes them.
    built_revision:=f.nav.revision
    f.nav_settings.classes[0].radius-=0.1
    testing.expect(t,navigation_copy(&f.nav,&first))
    testing.expect_value(t,f.nav.uid,u64(0))
    testing.expect_value(t,copies(t,f,&tracking,&early,&early_whole,"the copy of the tick it went back to"),0)
    testing.expect(t,copies(t,f,&tracking,&kept,&whole,"a later copy of a world that went back")>0)
    testing.expect_value(t,copies(t,f,&tracking,&kept,&whole,"the same meshes"),0)
    // From there it builds the wall again, under another uid: other meshes, whatever the revision.
    nav_test_settled(t,f)
    testing.expect(t,f.nav.uid!=0 && f.nav.uid!=first.kept[0] && f.nav.revision!=first.revision)
    f.nav.revision=built_revision
    testing.expect(t,copies(t,f,&tracking,&kept,&whole,"other meshes at the same revision")>0)
    testing.expect(t,copies(t,f,&tracking,&early,&early_whole,"other meshes than those of the first tick")>0)
}

// Eight walkers follow a runner around a wall: the first plans its own way
// and the rest read theirs from one search toward the runner, begun again no
// more than twice a second as it moves; all of them walk to it, and none
// stops while it plans again.
@(test)
followers_of_one_target_share_one_search_toward_it :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    nav_test_box(f,{0,-0.5,0},{20,0.5,12})
    nav_test_box(f,{0,1,-3},{0.3,1,9})
    // A yard 100 m away, where a crate moves.
    nav_test_box(f,{100,-0.5,0},{5,0.5,5})
    crate:=nav_test_box(f,{100,0.5,0},{0.5,0.5,0.5})
    nav_test_settled(t,f)
    runner:=core.create(&f.entities)
    core.add(&f.transforms,runner,core.Transform{{14,0,-8},1,{1,1,1}})
    walkers:[8]core.Entity
    for &e,i in walkers {
        e=agents_test_walker(f,{-16+f32(i%4)*1.2,0,-6+f32(i/4)*1.2})
        nav_follow(&f.nav_requests,e,runner,1)
    }
    nav_test_settle(f)
    SECONDS :: 12
    halts,moved:=0,[8]bool{}
    for tick in 0..<60*SECONDS {
        // It runs along the far side for a while, then waits for them.
        core.edit(&f.transforms,runner).position.z=-8+min(f32(tick)/60,6)*2
        agents_test_step(f)
        at,_:=core.get(&f.worlds,runner)
        for e,i in walkers {
            mi,_:=core.get(&f.inputs,e)
            pose,_:=core.get(&f.worlds,e)
            moved[i]||=mi.move!={}
            if moved[i] && mi.move=={} && linalg.distance(pose.position,at.position)>3 {halts+=1}
        }
    }
    testing.expectf(t,halts==0,"followers stood still for %d ticks while they planned again",halts)
    trees,begun:=0,u64(0)
    // Let go once they all arrived, the search keeps its count.
    for &tree in f.run.trees {
        if len(tree.query.points)==0 {continue}
        trees+=1
        begun+=tree.query.search.stats.searches
    }
    own:=f.run.query.search.stats.searches
    replans:u32
    at,_:=core.get(&f.worlds,runner)
    for e,i in walkers {
        p,_:=core.get(&f.paths,e)
        pose,_:=core.get(&f.worlds,e)
        if r:=agent_route(&f.run,e);r!=nil {replans+=r.replans}
        testing.expectf(t,(p.state==.Arrived || p.state==.Moving) && linalg.distance(pose.position,at.position)<4,"walker %d is %v at %v, the runner at %v",i,p.state,pose.position,at.position)
    }
    testing.expectf(t,trees==1 && begun>=1 && begun<=2,"%d searches shared, begun %d times",trees,begun)
    testing.expectf(t,own<=4,"%d searches of their own beside the shared one",own)
    searched :: proc(f:^Nav_Test) -> (searches:u64) {
        for &tree in f.run.trees {searches+=tree.query.search.stats.searches}
        return searches+f.run.query.search.stats.searches
    }
    // It steps 2 m aside: the ends of their corridors slide after it, with no search and no wait.
    before:=searched(f)
    waited:=0
    for tick in 0..<60*3 {
        core.edit(&f.transforms,runner).position.x=14-min(f32(tick)/30,1)*2
        agents_test_step(f)
        for e in walkers {
            p,_:=core.get(&f.paths,e)
            if p.state==.Waiting {waited+=1}
        }
    }
    at,_=core.get(&f.worlds,runner)
    for e,i in walkers {
        pose,_:=core.get(&f.worlds,e)
        testing.expectf(t,linalg.distance(pose.position,at.position)<4,"walker %d is at %v, the runner at %v",i,pose.position,at.position)
    }
    testing.expectf(t,waited==0 && searched(f)==before,"they waited %d ticks and searched %d times",waited,searched(f)-before)
    // Asked again, they begin the search where it stands; a tile built again 100 m away
    // does not begin it again for those asked after.
    for e in walkers {nav_follow(&f.nav_requests,e,runner,1)}
    for _ in 0..<60 {agents_test_step(f)}
    begun=0
    for &tree in f.run.trees {begun+=tree.query.search.stats.searches}
    built:=f.nav.stats.built
    core.edit(&f.transforms,crate).position.x=102
    for _ in 0..<60 {agents_test_step(f)}
    testing.expect(t,f.nav.stats.built>built)
    for e in walkers {nav_follow(&f.nav_requests,e,runner,1)}
    for _ in 0..<30 {agents_test_step(f)}
    again:=u64(0)
    for &tree in f.run.trees {again+=tree.query.search.stats.searches}
    testing.expectf(t,again==begun,"the shared search began %d more times",again-begun)
    testing.expect_value(t,f.problems.count,0)
}

// Matching points beyond a wall share a search. A different filter and a different
// point on the same polygon keep their own. All of them get a turn on a small budget.
@(test)
walkers_share_a_search_only_to_the_same_point_with_the_same_filter :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    f.nav_settings.path_iterations=8
    nav_test_box(f,{0,-0.5,0},{20,0.5,12})
    nav_test_box(f,{0,1,-3},{0.3,1,9})
    nav_test_settled(t,f)
    walkers:[12]core.Entity
    goal:=mm.Vec3{12,0,-5}
    beside:=goal+{0.5,0,0}
    for &e,i in walkers {
        e=bodyless_walker(f,{-16+f32(i%4),0,-6+f32(i/4)})
    }
    nav_test_settle(f)
    core.edit(&f.agents,walkers[5]).avoid=1<<3
    for e,i in walkers {nav_move_to(&f.nav_requests,e,beside if i==7 else goal)}
    for _ in 0..<60 {
        agents_test_step(f)
        if f.run.query.search.stats.searches>0 && f.run.waiting_count==0 && f.run.searching==core.NONE {break}
    }
    testing.expect_value(t,f.run.query.search.stats.searches,3)
    shared:u64
    for &tree in f.run.trees {shared+=tree.query.search.stats.searches}
    testing.expect_value(t,shared,1)
    for e,i in walkers {
        p,_:=core.get(&f.paths,e)
        testing.expect_value(t,p.state,.Moving)
        testing.expect_value(t,p.goal,beside if i==7 else goal)
        r:=agent_route(&f.run,e)
        testing.expect(t,linalg.distance(r.corridor.target.xz,p.goal.xz)<0.01)
        testing.expect(t,ai.nav_corridor_last(&r.corridor)==ai.nav_corridor_last(&agent_route(&f.run,walkers[0]).corridor))
    }

    // The new point is asked while an old search is still in flight.
    other:=mm.Vec3{11,0,9}
    for e in walkers {nav_move_to(&f.nav_requests,e,other)}
    agents_test_step(f)
    for e in walkers {nav_move_to(&f.nav_requests,e,goal)}
    for _ in 0..<60 {agents_test_step(f)}
    for e in walkers {
        p,_:=core.get(&f.paths,e)
        testing.expect_value(t,p.goal,goal)
        testing.expect_value(t,p.state,.Moving)
        testing.expect(t,linalg.distance(agent_route(&f.run,e).corridor.target.xz,goal.xz)<0.01)
    }
    testing.expect_value(t,f.problems.count,0)
}

// A tile at the destination changes while the shared search spans several ticks.
@(test)
a_shared_point_is_projected_again_when_its_tile_expires :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    f.nav_settings.path_iterations=2
    nav_test_box(f,{0,-0.5,0},{20,0.5,12})
    nav_test_settled(t,f)
    walkers:[4]core.Entity
    goal:=mm.Vec3{12,0,-5}
    for &e,i in walkers {
        e=bodyless_walker(f,{-16,0,-6+f32(i)})
        nav_move_to(&f.nav_requests,e,goal)
    }
    for _ in 0..<60 {
        agents_test_step(f)
        if f.run.searching_tree!=0 {break}
    }
    if !testing.expect(t,f.run.searching_tree!=0) {return}
    old:=f.run.trees[f.run.searching_tree-1].end_ref
    nav_test_box(f,{10,1,-4},{0.5,1,0.5})
    nav_test_settled(t,f)
    mesh:=&f.nav.classes[0].mesh
    testing.expect(t,!ai.nav_ref_valid(mesh,old))
    for _ in 0..<90 {agents_test_step(f)}
    for e in walkers {
        p,_:=core.get(&f.paths,e)
        testing.expect_value(t,p.state,.Moving)
        r:=agent_route(&f.run,e)
        testing.expect(t,ai.nav_ref_valid(mesh,ai.nav_corridor_last(&r.corridor)))
        testing.expect(t,linalg.distance(r.corridor.target.xz,goal.xz)<0.01)
    }
    for &tree in f.run.trees {
        testing.expect(t,tree.first==core.NONE || ai.nav_ref_valid(mesh,tree.end_ref),"expired fixed-goal tree slot must be cleared")
    }
    testing.expect_value(t,f.run.waiting_count,0)
    testing.expect_value(t,f.problems.count,0)
}

// Mixed crowds (own points, shared fixed point, shared moving target) retarget
// cleanly with zero steady allocations, zero unserved agents, and identical
// per-tick positions across job thread counts.
@(test)
crowds_share_goals_deterministically_without_steady_allocations :: proc(t:^testing.T) {
    run :: proc(t:^testing.T,threads:int) -> (hash:u64,ok:bool) {
        tracker:mem.Tracking_Allocator
        if threads==0 {
            mem.tracking_allocator_init(&tracker,context.allocator)
            context.allocator=mem.tracking_allocator(&tracker)
        }
        defer if threads==0 {mem.tracking_allocator_destroy(&tracker)}
        f:=nav_fixture(t,threads)
        f.lockstep=true
        nav_test_box(f,{0,-0.5,0},{20,0.5,12})
        nav_test_box(f,{0,1,-3},{0.3,1,9})
        nav_test_settled(t,f)
        runner:=core.create(&f.entities)
        core.add(&f.transforms,runner,core.Transform{{14,0,-8},1,{1,1,1}})
        walkers:[48]core.Entity
        for &e,i in walkers {
            e=bodyless_walker(f,{-16+f32(i%8)*0.9,0,-8+f32(i/8)*0.9})
            switch i%3 {
            case 0: nav_move_to(&f.nav_requests,e,{14,0,-8+f32(i%6)*2})
            case 1: nav_move_to(&f.nav_requests,e,{14,0,-6})
            case 2: nav_follow(&f.nav_requests,e,runner,1)
            }
        }
        nav_test_settle(f)
        steady_allocs:i64
        for tick in 0..<120 {
            if tick==60 {
                core.edit(&f.transforms,runner).position={14,0,6}
                for e,i in walkers {
                    switch i%3 {
                    case 0: nav_move_to(&f.nav_requests,e,{12,0,8-f32(i%6)*2})
                    case 1: nav_move_to(&f.nav_requests,e,{14,0,4})
                    case 2:
                    }
                }
            }
            before:=tracker.total_allocation_count
            agents_test_step(f)
            if threads==0 && (tick>=20 && tick<60 || tick>=85) {steady_allocs+=tracker.total_allocation_count-before}
            for e in walkers {
                pose,_:=core.get(&f.transforms,e)
                p,_:=core.get(&f.paths,e)
                hash=base.hash_mix(hash,base.hash64(mem.ptr_to_bytes(&pose.position),u64(p.state)))
            }
        }
        if threads==0 {testing.expect_value(t,steady_allocs,i64(0))}
        testing.expect_value(t,f.run.waiting_count,0)
        testing.expect_value(t,f.problems.count,0)
        for e in walkers {
            p,_:=core.get(&f.paths,e)
            testing.expect(t,p.state==.Moving || p.state==.Arrived)
        }
        return hash,true
    }
    single,ok1:=run(t,0)
    parallel,ok2:=run(t,4)
    if ok1 && ok2 {testing.expect_value(t,parallel,single)}
}

// A crowd follows one target around a wall with a small budget: the ways read from the search
// they share are paid by their polygons, so no tick hands out more of them than its budget and
// the last way it began, and every follower gets its own within the ticks that takes.
@(test)
the_ways_read_from_a_shared_search_are_paid_from_the_budget_of_the_tick :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    BUDGET :: 24
    f.nav_settings.path_iterations=BUDGET
    nav_test_box(f,{0,-0.5,0},{20,0.5,12})
    nav_test_box(f,{0,1,-3},{0.3,1,9})
    nav_test_settled(t,f)
    runner:=core.create(&f.entities)
    core.add(&f.transforms,runner,core.Transform{{14,0,-8},1,{1,1,1}})
    walkers:[48]core.Entity
    for &e,i in walkers {
        e=bodyless_walker(f,{-16+f32(i%8)*0.9,0,-8+f32(i/8)*0.9})
        nav_follow(&f.nav_requests,e,runner,1)
    }
    nav_test_settle(f)
    served:[48]bool
    refs:[256]ai.Nav_Ref
    most,ticks:=0,0
    for tick in 0..<60*4 {
        agents_test_step(f)
        read,longest,left:=0,0,0
        for e,i in walkers {
            p,_:=core.get(&f.paths,e)
            if p.state==.Waiting {left+=1}
            if served[i] || p.state!=.Moving {continue}
            served[i]=true
            // What it read: the way from its polygon in the search toward the runner, which stands still.
            for &tree in f.run.trees {
                if tree.target!=runner || !tree.built {continue}
                count,_:=ai.nav_toward_path(&tree.query,ai.nav_corridor_first(&agent_route(&f.run,e).corridor),refs[:])
                read+=count
                longest=max(longest,count)
            }
        }
        testing.expectf(t,read<BUDGET+longest,"tick %d read ways of %d polygons, the longest of %d, with a budget of %d",tick,read,longest,BUDGET)
        most=max(most,read)
        if left>0 {ticks=tick+1}
    }
    for done,i in served {testing.expectf(t,done,"walker %d got no way",i)}
    testing.expectf(t,most>0 && ticks>2,"the ways were read in %d ticks, %d polygons at most in one",ticks,most)
    testing.expect_value(t,f.problems.count,0)
}

// A way of more polygons than its corridor holds: the agent plans the rest
// before the end of the part it holds, and arrives once, at its goal.
@(test)
an_agent_arrives_once_at_the_end_of_a_way_longer_than_its_corridor :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    nav_test_box(f,{0,-0.5,0},{42,0.5,3})
    // Pillars on either side in turn cut the floor into many polygons.
    for i in 0..<32 {nav_test_box(f,{-39+f32(i)*2.5,1,1.5 if i%2==0 else -1.5},{0.3,1,0.3})}
    f.nav_settings.tile_cells=16
    nav_test_settled(t,f)
    from,to:=mm.Vec3{-41,0,0},mm.Vec3{41,0,0}
    mesh:=&f.nav.classes[0].mesh
    filter:=filter_make(&f.nav_settings,{},ai.NAV_CAN_ALL)
    a,start,_:=ai.nav_find_nearest(mesh,from,{1,2,1},&filter)
    b,end,_:=ai.nav_find_nearest(mesh,to,{1,2,1},&filter)
    q:ai.Nav_Query
    if !testing.expect(t,ai.nav_query_init(&q,4096)) {return}
    defer ai.nav_query_destroy(&q)
    refs:[1024]ai.Nav_Ref
    count,_,_:=ai.nav_find_path(&q,mesh,a,b,start,end,&filter,refs[:])
    testing.expectf(t,count>ai.NAV_CORRIDOR_CAPACITY,"the way has only %d polygons",count)
    e:=agents_test_walker(f,from)
    nav_move_to(&f.nav_requests,e,to)
    arrivals:=0
    for _ in 0..<60*25 {
        agents_test_step(f)
        for event in f.nav_events.items {if event.entity==e && event.kind==.Arrived {arrivals+=1}}
    }
    pose,_:=core.get(&f.worlds,e)
    p,_:=core.get(&f.paths,e)
    testing.expectf(t,arrivals==1 && p.state==.Arrived && !p.partial && linalg.distance(pose.position.xz,to.xz)<0.5,"it arrived %d times, is %v at %v",arrivals,p.state,pose.position)
    testing.expect_value(t,f.problems.count,0)
}

// An agent pushed against a body its navmesh does not hold walks in place: it
// plans once more and then fails, and says why.
@(test)
an_agent_that_walks_in_place_against_a_body_fails :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    nav_test_box(f,{0,-0.5,0},{10,0.5,1})
    nav_test_box(f,{0,1,1.3},{10,1,0.3})
    nav_test_box(f,{0,1,-1.3},{10,1,0.3})
    nav_test_settled(t,f)
    crate:=nav_test_box(f,{0,0.6,0},{0.5,0.6,1})
    core.add(&f.rigids,crate,phys.RIGID_BODY_KINEMATIC)
    e:=agents_test_walker(f,{-3,0,0})
    nav_move_to(&f.nav_requests,e,{6,0,0})
    arrived,_,_,failed:=agents_test_travel(f,e,5)
    p,_:=core.get(&f.paths,e)
    route:=agent_route(&f.run,e)
    testing.expectf(t,!arrived && failed && p.state==.Failed && route.replans>=1,"it is %v after %d plans",p.state,route.replans)
    testing.expect(t,core.problem_find(&f.problems,e,"navigation.blocked")!=nil)
}

// An agent takes a turn of a corridor a metre wide without leaving its mesh:
// neither carried past the turn nor led into the outer wall before it (as a
// turn taken wide would, with nothing to clamp its body to the mesh).
@(test)
an_agent_takes_a_narrow_turn_within_its_mesh :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    nav_test_box(f,{0,-0.5,0},{10,0.5,10})
    // A corridor a metre wide along x that turns along z at x=0.
    nav_test_box(f,{0,1,-1},{10,1,0.5})
    nav_test_box(f,{1,1,4},{0.5,1,5.5})
    nav_test_box(f,{-5.25,1,5.25},{4.75,1,4.75})
    nav_test_settled(t,f)
    e:=agents_test_walker(f,{-8,0,0})
    nav_move_to(&f.nav_requests,e,{0,0,8})
    mesh:=&f.nav.classes[0].mesh
    filter:=filter_make(&f.nav_settings,{},ai.NAV_CAN_ALL)
    off,worst:=0,f32(0)
    for _ in 0..<60*8 {
        agents_test_step(f)
        pose,_:=core.get(&f.worlds,e)
        _,on,found:=ai.nav_find_nearest(mesh,pose.position,{1,2,1},&filter)
        away:=linalg.length(pose.position.xz-on.xz) if found else 1
        // Half a voxel: the edge of the mesh against a wall the body touches.
        if away>0.075 {off+=1}
        worst=max(worst,away)
        p,_:=core.get(&f.paths,e)
        if p.state==.Arrived {break}
    }
    p,_:=core.get(&f.paths,e)
    testing.expectf(t,off==0 && p.state==.Arrived,"%d ticks off its mesh, %.2f m at most; it is %v",off,worst,p.state)
}

// A path that says it crosses a link is driven only while navigation counts
// one crossing: with none, the crossing of links looks at no path.
@(test)
the_crossing_of_links_looks_at_no_path_while_none_crosses :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    e:=agents_test_walker(f,{0,0,0})
    nav_test_settle(f)
    core.add(&f.worlds,e,core.World_Transform{transform={rotation=1,scale=1}})
    core.add(&f.paths,e,Nav_Path{state=.Crossing,kind=LINK_LADDER,class=0})
    core.entity_map_put(&f.run.routes,e,Nav_Route{to={0,3,0},partner=-1})
    nav_test_settle(f)
    time:=core.Time{tick=1,seconds=1,dt=1.0/60,playing=true}
    claimed :: proc(f:^Nav_Test,e:core.Entity) -> (move:phys.Character_Move,found:bool) {
        for r in f.loco.queue.items {
            if r.kind==.Claim_Mode && r.entity==e && r.mode==MODE_NAV_LINK {move,found=r.claim,true}
        }
        return
    }
    nav_test_cross(f,time)
    _,looked:=claimed(f,e)
    testing.expect(t,!looked,"With no crossing counted, the path was looked at")
    f.nav_crossings.count=1
    nav_test_cross(f,time)
    move,found:=claimed(f,e)
    testing.expect(t,found && .No_Gravity in move.value.flags,"With a crossing counted, the ladder is not climbed")
    // Navigation counts those that cross as it steers them, and none once they are done.
    core.edit(&f.paths,e).state=.Idle
    f.nav_crossings.count=7
    nav_test_box(f,{0,-0.5,0},{4,0.5,4})
    nav_test_settled(t,f)
    agents_test_step(f)
    testing.expect_value(t,f.nav_crossings.count,0)
}

// The polygons of every tile of the first class, tile by tile in the order of their coordinates.
@(private="file")
nav_test_tile_bytes :: proc(f:^Nav_Test,allocator:=context.allocator) -> (bytes:[dynamic]byte) {
    bytes=make([dynamic]byte,allocator)
    mesh:=&f.nav.classes[0].mesh
    low,high:=ai.nav_mesh_coord(mesh,{-40,0,-40}),ai.nav_mesh_coord(mesh,{40,0,40})
    for z in low.y..=high.y {
        for x in low.x..=high.x {
            tile:=ai.nav_mesh_tile_at(mesh,{x,z})
            if tile==nil {continue}
            append(&bytes,..mem.slice_to_bytes(tile.data.vertices))
            append(&bytes,..mem.slice_to_bytes(tile.data.polys))
            append(&bytes,..mem.slice_to_bytes(tile.data.detail_vertices))
            append(&bytes,..mem.slice_to_bytes(tile.data.detail_triangles))
            hash:=tile.data.hash
            append(&bytes,..mem.ptr_to_bytes(&hash))
        }
    }
    return
}

// An area and an obstacle come, move and go over a floor with a box: their
// tiles are built again from the heightfields their builds kept, without the
// collision, and are the tiles a build of everything from the collision
// gives. Collision that changes under a tile has it read again.
@(test)
a_tile_that_an_area_or_an_obstacle_changes_is_built_again_from_its_heightfield :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    nav_test_box(f,{0,-0.5,0},{10,0.5,10})
    crate:=nav_test_box(f,{-4,0.5,3},{0.5,0.5,0.5})
    nav_test_settled(t,f)
    testing.expect(t,len(f.builds.fields)>0 && len(f.builds.fields)<=NAV_FIELDS && f.nav.stats.carved==0)
    // What the tiles are when everything is built from the collision.
    whole :: proc(t:^testing.T,f:^Nav_Test,what:string) {
        carved:=nav_test_tile_bytes(f)
        defer delete(carved)
        built:=f.nav.stats.built+f.nav.stats.emptied
        nav_rebuild(&f.build_requests)
        nav_test_settled(t,f)
        again:=nav_test_tile_bytes(f)
        defer delete(again)
        testing.expectf(t,f.nav.stats.built+f.nav.stats.emptied>built && slice.equal(carved[:],again[:]),"%s: the tiles built from their heightfields are not those the collision gives",what)
    }
    steps:=[?]struct {what:string,area,obstacle:Maybe([3]f32)}{
        {"an area comes",[3]f32{3,0,0},nil},
        {"an obstacle settles",[3]f32{3,0,0},[3]f32{-2,0.5,-3}},
        {"the obstacle moves onto the area",[3]f32{3,0,0},[3]f32{3.4,0.5,0.6}},
        {"the area goes",nil,[3]f32{3.4,0.5,0.6}},
        {"the obstacle goes",nil,nil},
    }
    zone,block:core.Entity
    for step in steps {
        if at,there:=step.area.?;there && zone==core.NONE {
            zone=core.create(&f.entities)
            core.add(&f.transforms,zone,core.Transform{at,1,{1,1,1}})
            core.add(&f.areas,zone,Nav_Area{area=Nav_Area_Kind(5)})
            core.add(&f.volumes,zone,volume.box({1.5,2,2.5}))
        } else if !there && zone!=core.NONE {
            core.destroy(&f.entities,zone)
            zone=core.NONE
        }
        if at,there:=step.obstacle.?;there {
            if block==core.NONE {
                block=core.create(&f.entities)
                core.add(&f.obstacles,block,Nav_Obstacle{})
                core.add(&f.volumes,block,volume.box({0.6,0.5,0.6}))
            }
            core.add(&f.transforms,block,core.Transform{at,1,{1,1,1}})
        } else if block!=core.NONE {
            core.destroy(&f.entities,block)
            block=core.NONE
        }
        before:=f.nav.stats
        nav_test_settled(t,f)
        built:=f.nav.stats.built-before.built
        testing.expectf(t,built>0 && f.nav.stats.carved-before.carved==built,"%s: %d tiles built, %d of them from their heightfields",step.what,built,f.nav.stats.carved-before.carved)
        whole(t,f,step.what)
    }
    // The crate slides: its tiles read the collision again, and their heightfields are kept anew.
    core.add(&f.transforms,crate,core.Transform{{-4,0.5,-2},1,{1,1,1}})
    before:=f.nav.stats
    nav_test_settled(t,f)
    testing.expect(t,f.nav.stats.built>before.built && f.nav.stats.carved==before.carved)
    zone=core.create(&f.entities)
    core.add(&f.transforms,zone,core.Transform{{-4,0,-2},1,{1,1,1}})
    core.add(&f.areas,zone,Nav_Area{area=AREA_BLOCKED})
    core.add(&f.volumes,zone,volume.box({2,2,2}))
    before=f.nav.stats
    nav_test_settled(t,f)
    testing.expect(t,f.nav.stats.carved>before.carved)
    whole(t,f,"an area where the crate went")
    testing.expect_value(t,f.problems.count,0)
}

// Two walkers that close head-on step aside from as far as they meet within
// the horizon, cells of the neighbor grid apart; out of that reach, neither
// turns. One out of the avoidance reach of the streaming sources does not step
// aside, and the other steps aside from it as it goes.
@(test)
agents_step_aside_from_those_they_meet_within_the_horizon :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    a,b:=core.create(&f.entities),core.create(&f.entities)
    Case :: struct {apart:f32,reach:f32,a_turns,b_turns:bool}
    // The source stands by a: b, 9 m away, is out of a reach of 5 m.
    f.sources.items[0]={position={0,1,0}}
    f.sources.count=1
    for c in ([]Case{{9,0,true,true},{40,0,false,false},{9,20,true,true},{9,5,true,false}}) {
        f.nav.settings.avoidance_reach=c.reach
        core.add(&f.paths,a,Nav_Path{state=.Moving,velocity={4,0,0},class=-1})
        core.add(&f.paths,b,Nav_Path{state=.Moving,velocity={-4,0,0},class=-1})
        nav_test_settle(f)
        clear(&f.run.near)
        append(&f.run.near,Near{entity=a,position={0,1,0.05},velocity={4,0,0},radius=0.4,height=2,avoids=true})
        append(&f.run.near,Near{entity=b,position={c.apart,1,0},velocity={-4,0,0},radius=0.4,height=2,avoids=true})
        agents_avoid(&f.nav,&f.run,&f.paths,&f.sources,1.0/60,&f.problems)
        first,_:=core.get(&f.paths,a)
        second,_:=core.get(&f.paths,b)
        a_turns,b_turns:=first.velocity!=[3]f32{4,0,0},second.velocity!=[3]f32{-4,0,0}
        testing.expectf(t,a_turns==c.a_turns && b_turns==c.b_turns,"%v: they go at %v and %v",c,first.velocity,second.velocity)
    }
    testing.expect_value(t,f.problems.count,0)
}

// The neighbors an agent gathers from the grid are, among those it may meet
// within the horizon at their real velocities, the nearest ones ORCA counts:
// the same as a look at every other agent finds, in a crowd, far apart, on two
// floors, in the air, beside an obstacle and with positions that are not
// numbers or are huge.
@(test)
agents_gather_the_nearest_neighbors_they_may_meet :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    Case :: enum {Crowd,Apart,Floors,Air,Stack,Obstacle,Hostile}
    rng:=mm.rng_make(3)
    for c in Case {
        clear(&f.run.near)
        jitter :: proc(rng:^mm.Rng) -> mm.Vec3 {return {mm.random_range(rng,-0.1,0.1),0,mm.random_range(rng,-0.1,0.1)}}
        walker :: proc(f:^Nav_Test,position,velocity:mm.Vec3) {append(&f.run.near,Near{entity=core.Entity(len(f.run.near)+1),position=position,velocity=velocity,radius=0.4,height=1.8,avoids=true})}
        switch c {
        case .Crowd:
            for i in 0..<240 {walker(f,mm.Vec3{f32(i%20)*0.7,1,f32(i/20)*0.7}+jitter(&rng),{1,0,0})}
        case .Apart:
            for d in ([?]f32{0,3,7,11,15,30,70}) {walker(f,{d,1,0}+jitter(&rng),{-2,0,0})}
        case .Floors:
            for i in 0..<40 {walker(f,mm.Vec3{f32(i%10),1+f32(i/20)*4,f32(i/10%2)}+jitter(&rng),{0,0,1})}
        case .Air:
            for i in 0..<60 {
                position:=mm.Vec3{f32(i%5)*1.5,2+f32(i/5%4)*1.2,f32(i/20)*1.5}+jitter(&rng)
                append(&f.run.near,Near{entity=core.Entity(i+1),position=position,velocity={0,1,0},radius=0.3,height=0.8,avoids=true,flies=true})
            }
        case .Stack:
            for i in 0..<130 {
                walker(f,{1,f32(i)*0.5,1},{0,3,0})
                f.run.near[i].flies=i%5!=0
            }
        case .Obstacle:
            for i in 0..<12 {walker(f,mm.Vec3{f32(i)*0.9,1,0}+jitter(&rng),{3,0,0})}
            append(&f.run.near,Near{entity=100,position={4,1,1},velocity={5,0,0},radius=1.5,height=2})
        case .Hostile:
            nan:=math.nan_f32()
            for i in 0..<10 {walker(f,{f32(i),1,0},{1,0,0})}
            walker(f,{nan,1,0},{1,0,0})
            walker(f,{1e30,1,-1e30},{1,0,0})
            walker(f,{2,1,nan},{nan,0,0})
        }
        // Without a path that moves nobody steps aside: the tick only fills the grid.
        agents_avoid(&f.nav,&f.run,&f.paths,&f.sources,1.0/60,&f.problems)
        fastest,widest:f32
        for near in f.run.near {
            fastest=max(fastest,linalg.length(near.velocity))
            widest=max(widest,near_sphere(near))
        }
        for near,i in f.run.near {
            if !(abs(near.position.x)<1e6) || !(abs(near.position.z)<1e6) {continue}
            top:=linalg.length(near.velocity)
            scratch:Avoid_Scratch
            reach:=NAV_AGENT_HORIZON*(top+fastest)+near_sphere(near)+widest
            count:=agent_neighbors(&f.run,&scratch,i,core.NONE,top,reach)
            gathered,every:[dynamic]f32
            defer delete(gathered)
            defer delete(every)
            for other in scratch.ground[:0 if near.flies else count] {
                append(&gathered,linalg.length2(other.position-near.position.xz))
                // The obstacle, which does not step aside, comes with its real velocity.
                if other.radius==1.5 {testing.expectf(t,other.velocity==[2]f32{5,0} && other.ignores,"%v: the obstacle is met at %v, ignoring %v",c,other.velocity,other.ignores)}
            }
            for other in scratch.air[:count if near.flies else 0] {
                append(&gathered,linalg.length2(other.position-near.position))
            }
            for other,j in f.run.near {
                if j==i {continue}
                reach:=NAV_AGENT_HORIZON*(top+linalg.length(other.velocity))
                distance2:f32
                if near.flies {
                    reach+=near_sphere(near)+near_sphere(other)
                    distance2=linalg.length2(other.position-near.position)
                } else {
                    if !(abs(other.position.y-near.position.y)<=max(near.height,other.height)) {continue}
                    reach+=near.radius+other.radius
                    distance2=linalg.length2(other.position.xz-near.position.xz)
                }
                if distance2<=reach*reach {append(&every,distance2)}
            }
            slice.sort(gathered[:])
            slice.sort(every[:])
            nearest:=min(len(every),ai.AVOID_MAX_NEIGHBORS)
            same:=len(gathered)==nearest && slice.equal(gathered[:],every[:nearest])
            testing.expectf(t,same,"%v: agent %d gathers %v nearest, and is near %v",c,i,gathered[:min(len(gathered),nearest)],every[:nearest])
        }
    }
    testing.expect_value(t,f.problems.count,0)
}

@(test)
baked_classes_report_why_their_content_was_rejected :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    nav_test_box(f,{0,-0.5,0},{5,0.5,5})
    air:=core.create(&f.entities)
    core.add(&f.transforms,air,core.Transform{{0,4,0},1,{1,1,1}})
    core.add(&f.volumes,air,volume.box({4,4,4}))
    core.add(&f.bounds,air,Nav_Bounds{air=true})
    nav_test_settled(t,f)
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    counts:Bake_Counts
    bytes,err:=bake_bytes(&f.nav,navmesh_id({1,2}),&types,counts=&counts)
    testing.expect(t,counts.tiles>0 && counts.zones>0)
    defer delete(bytes)
    if !testing.expect(t,err==.None) {return}
    file:asset.Asset
    if !testing.expect(t,asset.asset_open(&file,bytes)==.None) {return}
    defer asset.asset_close(&file)
    revision:=f.nav.revision
    added,_:=bake_read(&f.nav,&file,&types)
    testing.expect(t,added==0 && revision==f.nav.revision)
    f.nav.classes[0].config.cell_size*=2
    f.nav.classes[1].volume_config.voxel*=2
    only:[NAV_CLASS_CAPACITY]base.Hash_Map(u64)
    bake_read(&f.nav,&file,&types,&only,&f.problems)
    testing.expect_value(t,f.problems.count,0)
    bake_read(&f.nav,&file,&types,problems=&f.problems)
    if problem:=core.problem_find(&f.problems,core.NONE,"nav.bake_mismatch");problem!=nil {
        msg:=core.problem_text(problem)
        testing.expect(t,problem.count==1 && strings.contains(msg,"Human") && strings.contains(msg,"Flier"))
    } else {testing.expect(t,false)}
    testing.expect_value(t,revision,f.nav.revision)
    for reason in ([]string{"surface build settings","collision filter","volume settings",
                            "class is missing","navigation space"}) {
        n:Navigation
        defer navigation_free(&n)
        if !testing.expect(t,navigation_configure(&n,&f.nav_settings,&f.collision,&f.problems)) {return}
        switch reason {
        case "surface build settings": n.classes[0].config.cell_size*=2
        case "collision filter": n.classes[0].filter.filter.block=0
        case "volume settings": n.classes[1].volume_config.voxel*=2
        case "class is missing": n.classes[0].class.name={}
        case "navigation space": n.classes[0].class.space=.Air
        }
        core.problems_clear(&f.problems)
        count,status:=bake_read(&n,&file,&types,problems=&f.problems)
        problem:=core.problem_find(&f.problems,core.NONE,"nav.bake_mismatch")
        if !testing.expectf(t,status==.Mismatch && problem!=nil && count>0,"%s",reason) {continue}
        description:=core.problem_text(problem)
        name:="Flier" if reason=="volume settings" else "Human"
        for part in ([]string{name,reason,"nav.bake"}) {
            testing.expectf(t,strings.contains(description,part),"%s missing from %s",part,description)
        }
    }
}


@(private)
nav_adopt :: proc(f:^Nav_Test) {
    if f.held {return}
    if f.app.assets!=nil {
        for file in f.app.assets.registry.files {
            if file.kind==NAVMESH_KIND {bake_file(&f.builds,file.id,&f.app)}
        }
    }
    host.app_content_adopt(&f.app)
    if !f.lockstep {return}
    for build in f.builds.builds {if build.busy {jobs.wait(&f.app.jobs,jobs.OWNER,&build.ticket.counter)}}
    host.app_content_adopt(&f.app)
}

// Opt in with -define:MIRAI_BENCH=true. One timed tick, with storage already reserved.
@(test)
bench_vertical_swimmers :: proc(t:^testing.T) {
    if !#config(MIRAI_BENCH,false) {return}
    for count in ([2]int{1000,5000}) {
        f:=nav_fixture(t)
        for _ in 0..<count {
            e:=core.create(&f.entities)
            core.add(&f.paths,e,Nav_Path{state=.Moving,velocity={2,0,0}})
        }
        nav_test_settle(f)
        if !testing.expect(t,agents_scratch_ready(&f.run,count)) {return}
        for e,i in f.paths.entities {
            append(&f.run.near,Near{
                entity=e,position={1,f32(i)*0.625,1},velocity={2,0,0},
                radius=0.25,height=0.5,flies=true,avoids=true,path_row=i+1,
            })
        }
        start:=time.tick_now()
        agents_avoid(&f.nav,&f.run,&f.paths,nil,1.0/60,&f.problems)
        elapsed:=time.tick_since(start)
        fmt.printf("CPU swimmers %d: %v\n",count,elapsed)
        testing.expect_value(t,len(f.paths.entities),count)
        for p in f.paths.values {testing.expect_value(t,p.velocity,mm.Vec3{2,0,0})}
    }
}

@(private)
direct_requests :: proc(t:^testing.T,f:^Nav_Test,count:int) {
    nav_test_box(f,{5,-0.5,2},{8,0.5,4})
    f.nav_settings.classes[1].space=.Water
    f.nav_settings.classes[1].height=0.9
    bounds:=core.create(&f.entities)
    core.add(&f.transforms,bounds,core.Transform{{5,5,2},1,{1,1,1}})
    core.add(&f.volumes,bounds,volume.box({5,5,2}))
    core.add(&f.fluids,bounds,phys.FLUID_DEFAULT)
    nav_test_step(f)
    nav_test_settled(t,f)
    f.run.waiting=make([dynamic]core.Entity,count)
    for i in 0..<count {
        e:=core.create(&f.entities)
        y:=2+f32(i%50)*0.1
        core.add(&f.worlds,e,core.World_Transform{transform={{2,y,2},1,{1,1,1}}})
        core.add(&f.agents,e,NAV_AGENT_DEFAULT)
        core.add(&f.paths,e,Nav_Path{state=.Waiting,class=1,goal={8,y,2}})
        r,ok:=core.entity_map_put(&f.run.routes,e,Nav_Route{partner=-1})
        if !testing.expect(t,ok) {return}
        agent_enqueue(&f.run,r,e)
    }
    nav_test_settle(f)
}

@(private)
search_tick :: proc(f:^Nav_Test,budget:int) {
    agents_search(&f.nav,&f.run,nil,nil,&f.paths,&f.agents,&f.characters,&f.character_states,
                  &f.colliders,&f.walks,&f.swims,&f.worlds,core.ref(&f.state),nil,budget,
                  {playing=true,dt=1.0/60},&f.nav_events,&f.problems)
}

@(test)
bench_direct_requests :: proc(t:^testing.T) {
    if !#config(MIRAI_BENCH,false) {return}
    f:=nav_fixture(t)
    direct_requests(t,f,1000)
    start:=time.tick_now()
    search_tick(f,2048)
    elapsed:=time.tick_since(start)
    moving:=0
    for p in f.paths.values {if p.state==.Moving {moving+=1}}
    fmt.printf("CPU 1000 requests: %v (%d moving)\n",elapsed,moving)
    testing.expect(t,moving>0 && moving+f.run.waiting_count==1000)
}

@(test)
direct_water_routes_reach_the_projected_goal :: proc(t:^testing.T) {
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    context.allocator=mem.tracking_allocator(&tracker)
    f:=nav_fixture(t)
    direct_requests(t,f,7)
    if !testing.expect(t,core.table_edit_reserve(&f.paths,7)) {return}
    for admitted in 1..=4 {
        before:=tracker.total_allocation_count
        search_tick(f,NAV_PATH_PREPARE*2)
        testing.expect_value(t,tracker.total_allocation_count,before)
        testing.expect_value(t,f.run.waiting_count,max(7-2*admitted,0))
        for e,i in f.run.waiting {
            p,_:=core.get(&f.paths,e)
            testing.expect(t,p.state==(.Moving if i<2*admitted else .Waiting))
        }
    }
    for e,i in f.paths.entities {
        p:=f.paths.values[i]
        testing.expect_value(t,p.state,.Moving)
        testing.expect_value(t,agent_route(&f.run,e).corridor.target,p.goal)
    }
}

// A vertical column has distance ties on either side. In the XZ cell the latest
// insertion was visited first. Compare ORCA against that exhaustive ordering.
@(test)
swimmers_avoid_the_same_collisions_without_steady_allocations :: proc(t:^testing.T) {
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    context.allocator=mem.tracking_allocator(&tracker)
    f:=nav_fixture(t)
    COUNT :: 64
    for _ in 0..<COUNT {
        core.add(&f.paths,core.create(&f.entities),Nav_Path{state=.Moving})
    }
    nav_test_settle(f)
    for e,i in f.paths.entities {
        v:=mm.Vec3{0,3 if i%2==0 else -3,0}
        append(&f.run.near,Near{
            entity=e,position={1,0.5*f32(i),1},velocity=v,radius=0.3,height=0.6,
            flies=true,avoids=true,path_row=i+1,
        })
    }
    if !testing.expect(t,agents_scratch_ready(&f.run,COUNT)) {return}
    if !testing.expect(t,core.table_edit_reserve(&f.paths,COUNT)) {return}
    for &path,i in f.paths.values {
        path.velocity=f.run.near[i].velocity
        path.target=f.paths.entities[(i+1)%COUNT]
    }
    before:=tracker.total_allocation_count
    agents_avoid(&f.nav,&f.run,&f.paths,nil,1.0/60,&f.problems)
    testing.expect_value(t,tracker.total_allocation_count,before)
    for n,i in f.run.near {
        others:[COUNT]ai.Avoid_Agent(3)
        count:=0
        #reverse for other in f.run.near {
            if other.entity==n.entity || other.entity==f.paths.values[i].target {continue}
            if linalg.length(other.position-n.position)>6*NAV_AGENT_HORIZON+0.6 {continue}
            others[count]={position=other.position,velocity=other.velocity,radius=0.3}
            count+=1
        }
        self:=ai.Avoid_Agent(3){position=n.position,velocity=n.velocity,radius=0.3}
        expected:=ai.avoid_velocity(self,n.velocity,3,others[:count],NAV_AGENT_HORIZON,1.0/60)
        testing.expect_value(t,f.paths.values[i].velocity,expected)
    }
}

@(test)
school_means_are_local_to_a_volume_cell_and_class :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    wanted:=mm.Vec3{2,0,0}
    for _ in 0..<3 {core.add(&f.paths,core.create(&f.entities),Nav_Path{})}
    nav_test_settle(f)
    Case :: enum {Close,Far,Coincident,Layer,Class,Crossing,Disabled,Orca,Ground,Invalid}
    for c in Case {
        clear(&f.run.near)
        for e,i in f.paths.entities {
            f.paths.values[i]={state=.Moving,velocity=wanted}
            append(&f.run.near,Near{
                entity=e,path_row=i+1,position={-1,0.3+0.2*f32(i),1},velocity=wanted,
                radius=0.2,height=0.4,flies=true,avoids=true,school=true,
            })
        }
        other:=&f.run.near[1]
        other.velocity={2,0,2}
        // The third is an unmarked ORCA swimmer in the same cell.
        f.run.near[2].school=false
        switch c {
        case .Close:
        case .Far: other.position.y=1.7
        case .Coincident: other.position=f.run.near[0].position
        case .Layer: other.position.y=-0.1
        case .Class: f.paths.values[1].class=1
        case .Crossing: f.paths.values[1].state=.Crossing
        case .Disabled: other.avoids=false
        case .Orca: other.school=false
        case .Ground: other.flies=false
        case .Invalid: other.velocity.y=math.nan_f32()
        }
        agents_avoid(&f.nav,&f.run,&f.paths,nil,1.0/60,&f.problems)
        v,w:=f.paths.values[0].velocity,f.paths.values[1].velocity
        testing.expect(t,linalg.length(v)<=2.00001)
        #partial switch c {
        case .Close: testing.expect(t,v.y<0 && w.y>0 && v.z>0)
        case .Far: testing.expect(t,v.y>0 && w.y<0 && v.z>0)
        case .Coincident: testing.expect(t,v!=w)
        case: testing.expectf(t,v==wanted,"%v changed the singleton heading to %v",c,v)
        }
        scratch:Avoid_Scratch
        count:=agent_neighbors(&f.run,&scratch,2,core.NONE,2,4)
        testing.expect(t,count>=1)
        found:=false
        for item in scratch.air[:count] {
            if item.position==f.run.near[0].position {found=true;testing.expect(t,item.ignores)}
        }
        testing.expect(t,found)
    }
    testing.expect_value(t,f.problems.count,0)
}

@(test)
school_steering_matches_one_and_four_workers_without_steady_allocations :: proc(t:^testing.T) {
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    context.allocator=mem.tracking_allocator(&tracker)
    COUNT :: 512
    expected:[COUNT]mm.Vec3
    for threads in ([2]int{0,3}) {
        f:=nav_fixture(t,threads)
        if !testing.expect_value(t,jobs.worker_count(&f.app.jobs),threads+1) {return}
        for _ in 0..<COUNT {core.add(&f.paths,core.create(&f.entities),Nav_Path{state=.Moving})}
        nav_test_settle(f)
        if !testing.expect(t,agents_scratch_ready(&f.run,COUNT) &&
            school_reserve(&f.run,COUNT) && core.table_edit_reserve(&f.paths,COUNT)) {return}
        rng:=mm.rng_make(71)
        for e,i in f.paths.entities {
            append(&f.run.near,Near{
                entity=e,position=mm.random_in_sphere(&rng)*4,velocity=mm.random_unit_vec3(&rng),
                radius=0.2,height=0.4,flies=true,avoids=true,school=true,path_row=i+1,
            })
        }
        before:=tracker.total_allocation_count
        for _ in 0..<5 {
            for &path in f.paths.values {path.velocity={2,0,0}}
            agents_avoid(&f.nav,&f.run,&f.paths,nil,1.0/60,&f.problems,&f.app.jobs)
            for &near,i in f.run.near {
                near.velocity=f.paths.values[i].velocity
                near.position+=near.velocity/60
            }
        }
        testing.expect_value(t,tracker.total_allocation_count,before)
        testing.expect(t,len(f.run.schools)>1 && len(f.run.schools)<COUNT)
        testing.expect_value(t,f.run.grid.item_count,0)
        for n,i in f.run.near {
            if threads==0 {expected[i]=n.position} else {testing.expect_value(t,n.position,expected[i])}
        }
        testing.expect_value(t,f.problems.count,0)
    }
}

// Agents no class of the settings holds get one of their size, which those about as big share, and walk its
// mesh; what a bake keeps are the classes of the settings alone.
@(test)
agents_no_class_holds_get_a_class_of_their_size :: proc(t:^testing.T) {
    f:=nav_fixture(t)
    nav_test_box(f,{8,-0.5,8},{8,0.5,8})
    nav_test_step(f)
    nav_test_settled(t,f)
    given:=f.nav.count
    walkers:[2]core.Entity
    for &e,i in walkers {
        e=core.create(&f.entities)
        core.add(&f.transforms,e,core.Transform{{3,0,3+f32(i)*8},1,{1,1,1}})
        core.add(&f.colliders,e,phys.collider_character(0.78-f32(i)*0.01,2.6))
        character:=phys.character_default();character.step_height=0.45
        core.add(&f.characters,e,character)
        core.add(&f.moves,e,phys.Character_Move{})
        core.add(&f.bodies,e,core.Motion{})
        core.add(&f.walks,e,locomotion.WALK_DEFAULT)
        core.add(&f.inputs,e,input.Move_Input{})
        core.add(&f.agents,e,NAV_AGENT_DEFAULT)
        nav_move_to(&f.nav_requests,e,{13,0,3+f32(i)*8})
    }
    for e in walkers {
        arrived,_,_,failed:=agents_test_travel(f,e,20)
        testing.expect(t,arrived && !failed)
    }
    testing.expect_value(t,f.nav.count,given+1)
    made:=f.nav.classes[given]
    testing.expectf(t,made.generated && made.class.radius>=0.78 && made.class.radius<0.85 && made.class.height>=2.6 && made.class.climb==0.45,"%v",made.class)
    testing.expect_value(t,f.problems.count,0)
    copied:Navigation
    defer navigation_free(&copied)
    testing.expect(t,navigation_copy(&copied,&f.nav) && copied.classes[given].generated)
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    bytes,error:=bake_bytes(&f.nav,{1,2},&types)
    file:asset.Asset
    if !testing.expect(t,error==.None && asset.asset_take(&file,bytes)==.None) {return}
    defer asset.asset_close(&file)
    classes,read:=asset.asset_rows(&file,&types,"classes","",Bake_Class)
    testing.expect(t,read==.None && len(classes)==given)
}

// The voxels left automatic follow each class, and those of a person are the ones it always had.
@(test)
automatic_voxels_follow_the_size_of_each_class :: proc(t:^testing.T) {
    settings:=NAVIGATION_SETTINGS_DEFAULT
    Case :: struct {radius,climb,cell,height:f32}
    for c in ([?]Case{{0.3,0.3,0.15,0.1},{0.5,0.45,0.25,0.15},{2,1.5,NAV_CELL_MOST,NAV_CELL_HEIGHT_MOST},{0.05,0.02,NAV_CELL_LEAST,NAV_CELL_LEAST},{0.3,0,0.15,0.1}}) {
        config:=class_config(&settings,{radius=c.radius,climb=c.climb,height=2})
        testing.expectf(t,abs(config.cell_size-c.cell)<1e-6 && abs(config.cell_height-c.height)<1e-6,"%v: %v and %v",c,config.cell_size,config.cell_height)
    }
    person:=class_config(&settings,settings.classes[0])
    testing.expect(t,person.cell_size==0.15 && person.cell_height==0.1,"a bake of a person stays valid")
    settings.cell_size,settings.cell_height=0.4,0.3
    config:=class_config(&settings,settings.classes[0])
    testing.expect(t,config.cell_size==0.4 && config.cell_height==0.3)
}

// The room of a mesh left automatic holds the tiles of any bounds; what the settings give is kept, and says
// when it is short.
@(test)
automatic_room_holds_every_tile_of_the_bounds :: proc(t:^testing.T) {
    for asked in ([2]i32{0,40}) {
        f:=nav_fixture(t)
        for &class in f.nav_settings.classes[1:] {class={}}
        f.nav_settings.cell_size,f.nav_settings.tile_cells,f.nav_settings.builds=0.5,8,64
        f.nav_settings.max_tiles=asked
        nav_test_box(f,{40,-0.5,40},{40,0.5,40})
        nav_test_step(f)
        nav_test_settled(t,f)
        c:=&f.nav.classes[0]
        tiles:=nav_test_tiles(&f.nav)
        if asked==0 {
            testing.expectf(t,tiles>=400 && len(c.mesh.tiles)>=tiles && f.problems.count==0,"%d tiles",tiles)
            _,status:=nav_test_path(f,{2,0,2},{78,0,78})
            testing.expect(t,status==.Found,"a way crosses the mesh that grew")
        } else {
            testing.expectf(t,tiles<=int(asked) && core.problem_find(&f.problems,core.NONE,"navigation.tiles")!=nil,"%d tiles",tiles)
        }
    }
}
