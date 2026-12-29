package streaming

import "core:fmt"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "core:testing"
import "core:time"
import "mirai:asset"
import "mirai:core"
import render "mirai:engine/render"
import scene "mirai:engine/scene"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/jobs"
import mm "mirai:std/math"

@(private)
@(test_world)
Streaming_World :: struct {
    using world:Test_World,
    references:core.Table(scene.Scene_Reference),
    ids:core.Table(core.Id),
    worlds:core.Table(core.World_Transform),
    motions:core.Table(core.Motion),
    owners:core.Table(Crossing_Test_Body),
    parents:core.Table(core.Parent),
    transforms:core.Table(core.Transform),
    members:core.Table(scene.Section_Member),
    roaming:core.Table(scene.Roaming),
    carried:core.Table(core.Carried),
    disabled:core.Table(core.Disabled),
    hierarchy:core.Hierarchy,
    requests:scene.Section_Requests,
    crossings:Streaming_Crossings,
    places:core.Places,
}

@(component,locks="core.Transform")
Crossing_Test_Body :: struct {}

// A source that comes near turns a section on, one at mid distance loads it
// off, each from scene.RESIDENT_ADMIT times its distance on, and one that
// goes away turns it off or drops it only once it is scene.RESIDENT_KEEP
// times as far.
@(test)
a_section_follows_how_near_its_sources_are :: proc(t:^testing.T) {
    w:Streaming_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    e:=core.create(&w.entities)
    core.add(&w.references,e,scene.Scene_Reference{extents={10,10,10},rule=.Spatial,streamed=.Unloaded})
    core.add(&w.worlds,e,core.World_Transform{transform={rotation=1,scale=1}})
    test_world_settle(&w)
    settings:=Streaming_Settings{active=20,load=50}
    seen:Streaming_Seen
    defer streaming_seen_free(&seen)
    sources:scene.Streaming_Sources
    want :: proc(w:^Streaming_World,x:f32,settings:^Streaming_Settings,seen:^Streaming_Seen,sources:^scene.Streaming_Sources) -> scene.Section_State {
        references,worlds,requests:=&w.references,&w.worlds,&w.requests
        sources.revision+=1
        sources.items[0]={position={x,0,0},ahead={x,0,0}}
        sources.count=1
        clear(&w.requests.queue.items)
        streaming_sections(core.ref(sources),core.read(references),core.read(worlds),core.ref(settings),seen,requests,{})
        state:=core.at(references,0).streamed
        if len(w.requests.queue.items)>0 {state=w.requests.queue.items[0].state}
        core.edit(references,core.entity_at(references,0)).streamed=state
        return state
    }
    testing.expect_value(t,want(&w,100,&settings,&seen,&sources),scene.Section_State.Unloaded)
    testing.expect_value(t,want(&w,70,&settings,&seen,&sources),scene.Section_State.Loaded)
    testing.expect_value(t,want(&w,35,&settings,&seen,&sources),scene.Section_State.Active)
    testing.expect_value(t,want(&w,38,&settings,&seen,&sources),scene.Section_State.Active)
    testing.expect_value(t,want(&w,45,&settings,&seen,&sources),scene.Section_State.Loaded)
    testing.expect_value(t,want(&w,80,&settings,&seen,&sources),scene.Section_State.Loaded)
    testing.expect_value(t,want(&w,90,&settings,&seen,&sources),scene.Section_State.Unloaded)
    // A section with a distance of its own loads at it, and turns on at the same share of it.
    testing.expect_value(t,want(&w,90,&settings,&seen,&sources),scene.Section_State.Unloaded)
    core.edit(&w.references,e).distance=100
    testing.expect_value(t,want(&w,90,&settings,&seen,&sources),scene.Section_State.Loaded)
    testing.expect_value(t,want(&w,45,&settings,&seen,&sources),scene.Section_State.Active)
    core.edit(&w.references,e).distance=0
    testing.expect_value(t,want(&w,90,&settings,&seen,&sources),scene.Section_State.Unloaded)
    // Once it looked, nothing is looked at again until a source or a section moves.
    streaming_sections(core.ref(&sources),core.read(&w.references),core.read(&w.worlds),core.ref(&settings),&seen,&w.requests,{})
    clear(&w.requests.queue.items)
    sources.items[0].position,sources.items[0].ahead={25,0,0},{25,0,0}
    streaming_sections(core.ref(&sources),core.read(&w.references),core.read(&w.worlds),core.ref(&settings),&seen,&w.requests,{})
    testing.expect_value(t,len(w.requests.queue.items),0)
}

// A section that takes longer to load than Source.ahead looks is asked for further along the motion of a source,
// as far as the last ones took, and still turns on no sooner. What stands still, and loads that keep up, ask
// for no more than the settings say.
@(test)
a_section_loads_as_far_ahead_as_loading_takes :: proc(t:^testing.T) {
    SPEED :: f32(40)
    Case :: struct {name:string,latency,speed,x:f32,now:scene.Section_State}
    for c in ([]Case{
        {"loads that keep up",0.5,SPEED,150,.Unloaded},
        {"slow loads",3,SPEED,150,.Loaded},
        {"slow loads, halfway there",3,SPEED,120,.Loaded},
        {"slow loads, farther than they take",3,SPEED,230,.Unloaded},
        {"the slowest that count",60,SPEED,220,.Loaded},
        {"slow loads, farther than any counts",60,SPEED,270,.Unloaded},
        {"slow loads behind it",3,SPEED,-90,.Unloaded},
        {"slow loads, standing still",3,0,150,.Unloaded},
        {"slow loads, near enough to turn on by where it goes",3,SPEED,60,.Active},
        {"slow loads, near enough to turn on only where it goes later",3,SPEED,100,.Loaded},
    }) {
        w:Streaming_World
        if !test_world_init(t,&w) {return}
        defer test_world_destroy(&w)
        e:=core.create(&w.entities)
        core.add(&w.references,e,scene.Scene_Reference{scene={1,1},rule=.Spatial,streamed=.Unloaded})
        core.add(&w.worlds,e,core.World_Transform{transform={position={c.x,0,0},rotation=1,scale=1}})
        test_world_settle(&w)
        settings:=Streaming_Settings{active=20,load=50}
        seen:=Streaming_Seen{latency={seconds=c.latency}}
        defer streaming_seen_free(&seen)
        sources:=scene.Streaming_Sources{count=1,revision=1}
        sources.items[0]={ahead={c.speed*scene.SOURCE_PREFETCH,0,0}}
        streaming_sections(core.ref(&sources),core.read(&w.references),core.read(&w.worlds),core.ref(&settings),&seen,&w.requests,{})
        state:=scene.Section_State.Unloaded
        for request in w.requests.queue.items {state=request.state}
        testing.expectf(t,state==c.now,"%s: %v",c.name,state)
    }
}

// The time a section takes counts from when it is asked for until it is loaded: a slow one at once, faster ones
// little by little, and one that goes or fails not at all.
@(test)
the_latency_follows_what_the_last_sections_took :: proc(t:^testing.T) {
    w:Streaming_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    e:=core.create(&w.entities)
    core.add(&w.references,e,scene.Scene_Reference{scene={1,1},rule=.Spatial,streamed=.Unloaded})
    core.add(&w.worlds,e,core.World_Transform{transform={rotation=1,scale=1}})
    test_world_settle(&w)
    seen:Streaming_Seen
    defer streaming_seen_free(&seen)
    sources:=scene.Streaming_Sources{count=1}
    DT :: f32(0.25)
    // Asked for by a source that arrives, and loaded after some frames; 0: never.
    load :: proc(w:^Streaming_World,seen:^Streaming_Seen,sources:^scene.Streaming_Sources,e:core.Entity,frames:int,fails:=false) {
        r:=core.edit(&w.references,e)
        r.streamed,r.loaded,r.failed=.Unloaded,{},{}
        sources.revision+=1
        for i in 0..=frames {
            core.queue_clear(&w.requests.queue)
            if i==frames {
                r=core.edit(&w.references,e)
                if fails {r.failed=r.scene} else {r.loaded=r.scene}
            }
            streaming_sections(core.ref(sources),core.read(&w.references),core.read(&w.worlds),{},seen,&w.requests,{dt=DT})
            for request in w.requests.queue.items {core.edit(&w.references,e).streamed=request.state}
        }
    }
    near :: proc(a,b:f32) -> bool {return abs(a-b)<1e-4}
    load(&w,&seen,&sources,e,9)
    slow:=seen.latency.seconds
    testing.expectf(t,near(slow,8*DT),"%v",slow)
    load(&w,&seen,&sources,e,1)
    testing.expectf(t,near(seen.latency.seconds,0.75*slow),"%v",seen.latency.seconds)
    load(&w,&seen,&sources,e,1,fails=true)
    testing.expectf(t,near(seen.latency.seconds,0.75*slow) && seen.latency.waits=={},"%v",seen.latency.seconds)
    load(&w,&seen,&sources,e,100)
    testing.expectf(t,near(seen.latency.seconds,LATENCY_MAX) && seen.latency.waits=={},"%v",seen.latency.seconds)
}

// The squared distance rounds up even though the exact box test rounds
// the length to the keep boundary. A broad rejection must still keep it.
@(test)
the_sphere_does_not_drop_a_point_on_the_keep_boundary :: proc(t:^testing.T) {
    w:Streaming_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    e:=core.create(&w.entities)
    core.add(&w.references,e,scene.Scene_Reference{rule=.Spatial,streamed=.Loaded})
    core.add(&w.worlds,e,core.World_Transform{transform={rotation=1,scale=1}})
    test_world_settle(&w)
    sources:=scene.Streaming_Sources{count=1}
    p:=[3]f32{4.5,0.001,0}
    sources.items[0]={position=p,ahead=p,distance=3}
    seen:Streaming_Seen
    defer streaming_seen_free(&seen)
    testing.expect_value(t,scene.box_distance({},{},p)/3,scene.RESIDENT_KEEP)
    streaming_sections(core.ref(&sources),core.read(&w.references),core.read(&w.worlds),{},&seen,&w.requests,{})
    testing.expect_value(t,len(w.requests.queue.items),0)
}

@(private)
@(test_world)
Far_World :: struct {
    using world:Test_World,
    time:core.Time,
    frame:core.Frame_Time,
    ids:core.Table(core.Id),
    references:core.Table(scene.Scene_Reference),
    worlds:core.Table(core.World_Transform),
    transforms:core.Table(core.Transform),
    parents:core.Table(core.Parent),
    disabled:core.Table(core.Disabled),
    proxies:core.Table(scene.Section_Proxy),
    renderers:core.Table(render.Mesh_Renderer),
    hierarchy:core.Hierarchy,
}

// A loaded section whose far mesh was never read, asked to go the frame
// after it shows: it stays
// until jobs read its far mesh, which then shows in its place in the same
// frame it goes; no frame shows neither, and the proxy never names a mesh
// that is not loaded, which a frame would read.
@(test)
a_section_goes_once_its_far_mesh_is_read_to_take_its_place :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"streaming-far")
    if folder=="" {return}
    ROOM :: base.Asset_Id{0xfa,1}
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    room:asset.Scene;asset.scene_init(&room,&types,ROOM)
    asset.scene_entity_add(&room,1,0,"Floor")
    testing.expect_value(t,asset.scene_save(&room,fmt.tprintf("%s/room.scene",folder)),asset.Error.None)
    asset.scene_destroy(&room)
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=folder,capacity=8})) {return}
    defer host.assets_destroy(&assets)
    // Its far mesh, as the editor part makes it into the cache.
    FAR :: 64*1024
    mesh:=asset.far_cache_id(asset.far_key(&assets.registry,ROOM))
    {
        count:=FAR-FAR%3
        vertices:=make([]asset.Vertex,count,context.temp_allocator)
        indices:=make([]u32,count,context.temp_allocator)
        for &v,i in vertices {v={position={f32(i%97),f32(i/97),0},normal=mm.normal_pack({0,0,1})}}
        for &index,i in indices {index=u32(i)}
        desc:=asset.Mesh_Desc{id=mesh}
        testing.expect(t,asset.mesh_build({vertices=vertices},indices,&desc.geometry,context.temp_allocator))
        testing.expect_value(t,asset.mesh_save(fmt.tprintf("%s/%x-%x.mesh",folder,mesh[0],mesh[1]),&types,desc),asset.Error.None)
    }
    host.assets_scan(&assets)
    info,ok:=test_info(t,Far_World)
    if !ok {return}
    defer test_info_destroy(&info)
    app:=host.App{info=&info,assets=&assets,allocator=context.allocator}
    if !testing.expect(t,jobs.system_init(&app.jobs,{threads=2})) {return}
    w:=cast(^Far_World)host.app_world_create(&app)
    defer {
        host.app_world_free(&app,w)
        host.app_assets_releases_stop(&app)
        jobs.system_destroy(&app.jobs)
        delete(app.worlds)
        host.assets_marks_free(&app.asset_marks)
        host.app_content_destroy(&app)
    }
    world:=host.app_world_ref(&app,w)
    e:=core.create(&w.entities)
    core.add(&w.ids,e,core.Id{1})
    core.add(&w.references,e,scene.Scene_Reference{scene=ROOM,rule=.Manual,loaded=ROOM})
    core.add(&w.transforms,e,core.TRANSFORM_IDENTITY)
    core.world_settle(world)
    far:Streaming_Far
    defer streaming_far_free(&far)
    followed:Streaming_Far_Shown
    defer streaming_far_shown_free(&followed)
    loads:scene.Section_Loads
    defer scene.section_loads_free(&loads)
    requests:scene.Section_Requests
    defer delete(requests.queue.items)
    stays:scene.Section_Stays
    defer delete(stays.queue.items)
    loading:scene.Section_Loading
    problems:core.Problems
    frame :: proc(app:^host.App,world:core.World_Ref,w:^Far_World,requests:^scene.Section_Requests,loads:^scene.Section_Loads,loading:^scene.Section_Loading,far:^Streaming_Far,shown:^Streaming_Far_Shown,stays:^scene.Section_Stays,problems:^core.Problems) {
        app.stats.frames+=1
        scene.scene_sections(world,app,&w.references,requests,{},core.read(&w.worlds),core.read(&w.ids),loads,loading,{},{},nil,stays,problems)
        core.world_settle(world)
        streaming_far(world,app,core.read(&w.references),{},&w.transforms,core.read(&w.parents),core.read(&w.proxies),core.read(&w.renderers),far,shown,stays,problems)
        core.world_settle(world)
    }
    shown:=false
    for frame_at in 0..<64 {
        frame(&app,world,w,&requests,&loads,&loading,&far,&followed,&stays,&problems)
        reference,_:=core.get(&w.references,e)
        proxied:=core.count(&w.proxies)>0
        if proxied {testing.expect(t,host.assets_loaded(&assets,core.at(&w.renderers,0).mesh),"the proxy names its far mesh once it is loaded")}
        testing.expect(t,reference.loaded!={} || proxied,"the section or its far mesh shows")
        shown||=proxied
        if shown && reference.loaded=={} {break}
        if frame_at==0 {scene.section_request(&requests,e,.Unloaded)}
        // Its jobs end between frames, whatever the speed of their threads.
        if far.scenes[0].warm!=nil {jobs.wait(&app.jobs,jobs.OWNER,&far.scenes[0].warm.counter)}
    }
    reference,_:=core.get(&w.references,e)
    testing.expect(t,shown && reference.loaded=={},"its far mesh took its place")
    // A turn after the read cancels the join. The far mesh stays visible throughout.
    scene.section_request(&requests,e,.Active)
    frame(&app,world,w,&requests,&loads,&loading,&far,&followed,&stays,&problems)
    if !testing.expect(t,loads.items[0].job!=nil && core.count(&w.proxies)==1,"it loads behind its far mesh") {return}
    jobs.wait(&app.jobs,jobs.OWNER,&loads.items[0].job.counter)
    scene.section_request(&requests,e,.Unloaded)
    alive:=core.world_entities(world).alive
    frame(&app,world,w,&requests,&loads,&loading,&far,&followed,&stays,&problems)
    reference,_=core.get(&w.references,e)
    testing.expect(t,loads.items[0].job==nil && reference.loaded=={},"the obsolete load never joined")
    testing.expect_value(t,core.world_entities(world).alive,alive)
    testing.expect_value(t,core.count(&w.proxies),1)
    // When asked again it still joins, then hands back to the same far mesh without a gap.
    scene.section_request(&requests,e,.Active)
    frame(&app,world,w,&requests,&loads,&loading,&far,&followed,&stays,&problems)
    if !testing.expect(t,loads.items[0].job!=nil && core.count(&w.proxies)==1) {return}
    jobs.wait(&app.jobs,jobs.OWNER,&loads.items[0].job.counter)
    frame(&app,world,w,&requests,&loads,&loading,&far,&followed,&stays,&problems)
    reference,_=core.get(&w.references,e)
    testing.expect(t,loads.items[0].job==nil && reference.loaded==ROOM,"it joined")
    scene.section_request(&requests,e,.Unloaded)
    frame(&app,world,w,&requests,&loads,&loading,&far,&followed,&stays,&problems)
    reference,_=core.get(&w.references,e)
    testing.expect(t,reference.loaded=={} && core.count(&w.proxies)==1,"it went, its far mesh in its place")
    testing.expect_value(t,core.world_entities(world).alive,alive)
}

// A crate that rolls out of its section passes, where it is, to the section
// whose box holds it, and out of every box to the root.
@(test)
what_moves_out_of_its_section_hangs_from_the_one_that_holds_it :: proc(t:^testing.T) {
    w:Streaming_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    a,b,crate:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    core.add(&w.references,a,scene.Scene_Reference{scene={1,1},extents={10,10,10},loaded={1,1}})
    core.add(&w.references,b,scene.Scene_Reference{scene={2,2},extents={10,10,10},loaded={2,2}})
    core.add(&w.worlds,a,core.World_Transform{transform={position={0,0,0},rotation=1,scale=1}})
    core.add(&w.worlds,b,core.World_Transform{transform={position={30,0,0},rotation=1,scale=1}})
    core.add(&w.parents,crate,core.Parent{a,0})
    core.add(&w.members,crate,scene.Section_Member{7})
    core.add(&w.motions,crate,core.Motion{awake=true})
    core.add(&w.transforms,crate,core.Transform{{25,0,0},1,{1,1,1}})
    core.add(&w.worlds,crate,core.World_Transform{transform={position={25,0,0},rotation=1,scale=1}})
    run :: proc(w:^Streaming_World) {
        test_world_settle(w)
        streaming_crossings(core.read(&w.motions),core.read(&w.references),core.read(&w.worlds),core.read(&w.roaming),core.read(&w.carried),core.ref(&w.hierarchy),&w.parents,&w.transforms,&w.places,&w.members,&w.crossings,nil)
        test_world_settle(w)
    }
    run(&w)
    parent,_:=core.get(&w.parents,crate)
    testing.expect_value(t,parent.entity,b)
    pose,_:=core.get(&w.transforms,crate)
    testing.expect_value(t,pose.position,[3]f32{-5,0,0})
    testing.expect(t,!core.has(&w.members,crate),"it is no longer of the scene of a")
    core.add(&w.owners,crate,Crossing_Test_Body{})
    core.edit(&w.worlds,crate).position={100,0,0}
    run(&w)
    testing.expect(t,!core.has(&w.parents,crate),"out of every box, a root")
    pose,_=core.get(&w.transforms,crate)
    testing.expect_value(t,pose.position,[3]f32{-5,0,0})
    pending:=w.places.queue.items
    if !testing.expect_value(t,len(pending),1) {return}
    testing.expect(t,pending[0].entity==crate && pending[0].position==[3]f32{100,0,0} &&
        !pending[0].at_rest,"the owner gets the world pose and keeps the body's velocity")
    // An agent that roams, off at the root, hangs again from the section on whose box holds it.
    agent:=core.create(&w.entities)
    core.add(&w.roaming,agent,scene.Roaming{})
    core.disable(&w.roaming,agent)
    core.add(&w.transforms,agent,core.Transform{{32,0,0},1,{1,1,1}})
    core.add(&w.worlds,agent,core.World_Transform{transform={position={32,0,0},rotation=1,scale=1}})
    run(&w)
    parent,_=core.get(&w.parents,agent)
    testing.expect_value(t,parent.entity,b)
    pose,_=core.get(&w.transforms,agent)
    testing.expect_value(t,pose.position,[3]f32{2,0,0})
}

// A member of a section that mounts on the tick it would cross keeps the parent input_mounts gave
// it: that step runs first and owns the Parent of what is carried, which this one never touches.
// Here the mount stands still in the section and the rider's pose is still the one of the tick
// before, out of the box of its section and inside another's.
@(test)
a_rider_that_mounts_as_it_would_cross_keeps_its_mount :: proc(t:^testing.T) {
    w:Streaming_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    a,b,mount,rider:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    core.add(&w.references,a,scene.Scene_Reference{scene={1,1},extents={10,10,10},loaded={1,1}})
    core.add(&w.references,b,scene.Scene_Reference{scene={2,2},extents={10,10,10},loaded={2,2}})
    core.add(&w.worlds,a,core.World_Transform{transform={position={0,0,0},rotation=1,scale=1}})
    core.add(&w.worlds,b,core.World_Transform{transform={position={30,0,0},rotation=1,scale=1}})
    core.add(&w.parents,mount,core.Parent{a,0})
    core.add(&w.transforms,mount,core.Transform{{8,0,0},1,{1,1,1}})
    core.add(&w.worlds,mount,core.World_Transform{transform={position={8,0,0},rotation=1,scale=1}})
    core.add(&w.parents,rider,core.Parent{a,1})
    core.add(&w.members,rider,scene.Section_Member{9})
    core.add(&w.motions,rider,core.Motion{awake=true})
    core.add(&w.transforms,rider,core.Transform{{8,0,0},1,{1,1,1}})
    core.add(&w.worlds,rider,core.World_Transform{transform={position={8,0,0},rotation=1,scale=1}})
    cross :: proc(w:^Streaming_World) {
        streaming_crossings(core.read(&w.motions),core.read(&w.references),core.read(&w.worlds),core.read(&w.roaming),core.read(&w.carried),core.ref(&w.hierarchy),&w.parents,&w.transforms,&w.places,&w.members,&w.crossings,nil)
        test_world_settle(w)
    }
    test_world_settle(&w)
    cross(&w)
    // The tick it mounts: what input_mounts writes (stage input), then the crossing (intent).
    core.edit(&w.worlds,rider).position={25,0,0}
    core.edit(&w.parents,rider)^={entity=mount}
    core.add(&w.carried,rider,core.Carried{by=mount})
    test_world_settle(&w)
    cross(&w)
    parent,_:=core.get(&w.parents,rider)
    testing.expect_value(t,parent.entity,mount)
    testing.expect(t,core.has(&w.members,rider),"it is still of the scene of its section")
    // Without the mount it is a crate that left its section again.
    core.remove(&w.carried,rider)
    test_world_settle(&w)
    core.edit(&w.worlds,rider).position={26,0,0}
    test_world_settle(&w)
    cross(&w)
    parent,_=core.get(&w.parents,rider)
    testing.expect_value(t,parent.entity,b)
}

// A rollback to any tick and the ticks run again give the state of the straight run: what the
// crossings keep of the tables is not state, and it says the same however much of it is looked at.
@(test)
a_rollback_repeats_the_crossings_of_the_straight_run :: proc(t:^testing.T) {
    TICKS :: 7
    Case :: struct {
        name:string,
        x:[TICKS]f32, // of the mover, which begins in the box of inner, itself in that of outer
        off:int,      // the tick inner stops being a section, -1: never
        ends:int,     // the section it hangs from at the end: outer, inner, far or none
    }
    for c in ([]Case{
        {"stays in its section",{0,1,2,3,2,1,0},-1,1},
        {"crosses to another and stops",{0,2,50,50,50,50,50},-1,2},
        {"crosses, comes back and leaves",{0,50,50,0,0,200,200},-1,3},
        {"its section goes, so it is of the one around",{0,1,2,2,2,50,50},2,2},
    }) {
        w,stage:Streaming_World
        if !test_world_init(t,&w) {return}
        defer test_world_destroy(&w)
        if !test_world_init(t,&stage) {return}
        defer test_world_destroy(&stage)
        info,ref:=test_world_info(&w),test_world_ref(&w)
        history:core.Prediction_History
        if !testing.expect(t,core.prediction_init(&history,info,TICKS,context.allocator)) {return}
        defer core.prediction_destroy(&history)
        sections:[3]core.Entity
        for &e,i in sections {
            e=core.create(&w.entities)
            at:=[3]f32{i==2?50:0,0,0}
            core.add(&w.references,e,scene.Scene_Reference{scene={1,u64(i+1)},extents=i==1?{5,5,5}:{20,20,20},loaded={1,u64(i+1)}})
            core.add(&w.transforms,e,core.Transform{at,1,1})
            core.add(&w.worlds,e,core.World_Transform{transform={position=at,rotation=1,scale=1}})
        }
        mover:=core.create(&w.entities)
        core.add(&w.parents,sections[1],core.Parent{sections[0],0})
        core.add(&w.parents,mover,core.Parent{sections[1],0})
        core.add(&w.motions,mover,core.Motion{awake=true})
        core.add(&w.transforms,mover,core.TRANSFORM_IDENTITY)
        core.add(&w.worlds,mover,core.World_Transform{transform=mm.TRANSFORM_IDENTITY})
        test_world_settle(&w)
        tick :: proc(w:^Streaming_World,c:^Case,at:int,mover,inner:core.Entity) -> u64 {
            if at==c.off {core.remove(&w.references,inner)}
            streaming_crossings(core.read(&w.motions),core.read(&w.references),core.read(&w.worlds),core.read(&w.roaming),core.read(&w.carried),core.ref(&w.hierarchy),&w.parents,&w.transforms,&w.places,&w.members,&w.crossings,nil)
            // The loop marks the storages a step writes, for the history to copy them again.
            for &revision in w.storage_revisions {revision+=1}
            // The solver runs after it and writes only a pose that changes: the next tick crosses.
            if at==0 || c.x[at]!=c.x[at-1] {core.edit(&w.worlds,mover).position.x=c.x[at]}
            test_world_settle(w)
            return core.world_state_hash(w,test_world_info(w))
        }
        c:=c
        hashes:[TICKS]u64
        for &hash,at in hashes {
            if !testing.expect(t,core.prediction_save(&history,at,ref)) {return}
            hash=tick(&w,&c,at,mover,sections[1])
        }
        parent,_:=core.get(&w.parents,mover)
        testing.expectf(t,parent.entity==(c.ends<3?sections[c.ends]:core.NONE),"%s: it hangs from %v",c.name,parent.entity)
        for from:=TICKS-1;from>=0;from-=1 {
            if !testing.expect(t,core.prediction_restore(&history,from,ref,&stage)) {return}
            for at in from..<TICKS {
                testing.expectf(t,tick(&w,&c,at,mover,sections[1])==hashes[at],"%s: back to tick %d, tick %d differs",c.name,from,at)
            }
        }
    }
}

@(private)
SECTION_COUNT :: 5000

@(private)
section_grid :: proc(t:^testing.T,w:^Streaming_World,count:=SECTION_COUNT) {
    ROOM :: base.Asset_Id{7,1}
    for i in 0..<count {
        e:=core.create(&w.entities)
        core.add(&w.references,e,scene.Scene_Reference{scene=ROOM,far=ROOM,extents={15,6,15},rule=.Spatial,streamed=.Unloaded})
        p:=[3]f32{32*f32(i%100),0,32*f32(i/100)}
        core.add(&w.worlds,e,core.World_Transform{transform={position=p,rotation=1,scale=1}})
    }
    test_world_settle(w)
    testing.expect_value(t,core.count(&w.references),count)
}

// Compare every request with residency computed directly on the oriented boxes.
// Unloads are requests too, even for sections far behind every source.
@(test)
moving_sources_and_edited_sections_keep_the_same_residents_as_all_boxes :: proc(t:^testing.T) {
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    context.allocator=mem.tracking_allocator(&tracker)
    w:Streaming_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    section_grid(t,&w)
    testing.expect(t,reserve(&w.requests.queue.items,SECTION_COUNT)==nil)
    settings:=STREAMING_SETTINGS_DEFAULT
    sources:=scene.Streaming_Sources{count=4}
    seen:Streaming_Seen
    defer streaming_seen_free(&seen)
    for &source,j in sources.items[:sources.count] {
        source.position={500*f32(j),0,320*f32(j+1)}
        source.ahead=source.position+{80,0,0}
    }
    sources.items[1].distance=180
    e:=core.entity_at(&w.references,1010)
    for stage in 0..<14 {
        switch stage {
        case 0: sources.revision+=1
        case 1:
            for &source in sources.items[:sources.count] {source.ahead=source.position-{96,0,0}}
            sources.revision+=1
        case 2: core.edit(&w.references,e).extents={400,6,30}
        case 3:
            pose:=core.edit(&w.worlds,e)
            pose.rotation=mm.quat_axis_angle({0,1,0},1.1)
            pose.scale={-2,1,0.5}
        case 4: core.edit(&w.worlds,e).position={12,0,320}
        case 5:
            core.edit(&w.references,e).extents={}
            core.edit(&w.references,core.entity_at(&w.references,1020)).distance=600
        case 6: settings.active=180
        case 7:
            for &source in sources.items[:sources.count] {source.position+={1400,0,0};source.ahead=source.position}
            sources.revision+=1
        case 8: settings.active=0
        case 9: sources.count=0;sources.revision+=1
        case 10:
            sources.count=1
            sources.items[0]={position={0,0,320},ahead={2432,0,320},distance=128}
            sources.revision+=1
            core.edit(&w.references,e).rule=.Manual
        case 11: core.edit(&w.references,e).rule=.Spatial
        case 12: core.remove(&w.references,e)
        case 13:
            sources.items[0].position={2100,0,3100}
            sources.revision+=1
        }
        test_world_settle(&w)
        before:=tracker.total_allocation_count
        {
            context.temp_allocator=context.allocator
            streaming_sections(core.ref(&sources),core.read(&w.references),core.read(&w.worlds),
                core.ref(&settings),&seen,&w.requests,{})
        }
        if stage>0 {testing.expect_value(t,tracker.total_allocation_count,before)}
        requests:=core.take(&w.requests.queue)
        next:=0
        for row in 0..<core.count(&w.references) {
            entity:=core.entity_at(&w.references,row)
            r:=core.at(&w.references,row)
            if r.rule!=.Spatial {continue}
            pose,_:=core.get(&w.worlds,entity)
            reach:=r.distance>0?r.distance:settings.load
            near:=scene.sources_near(&sources,mm.transform_matrix({pose.position,pose.rotation,{1,1,1}}),reach)
            half:=r.extents*linalg.abs(pose.scale)
            d:=scene.box_near(&near,-half,half)
            want:=scene.Section_State.Unloaded
            if scene.resident(d,r.streamed!=.Unloaded) {want=.Loaded}
            if settings.active>0 && scene.resident(d*settings.load/settings.active,r.streamed==.Active) {want=.Active}
            if want==r.streamed {continue}
            if !testing.expectf(t,next<len(requests) && requests[next]==scene.Section_Request{entity,want,true},"stage %d row %d",stage,row) {return}
            core.edit_at(&w.references,row).streamed=want
            next+=1
        }
        testing.expect_value(t,next,len(requests))
        if stage==9 {testing.expect(t,next>0)}
    }
}

// The player leaves several sections at once: each says it is not loaded in the frame what it loaded
// goes, one a frame, and until then what it was, also while its far mesh is not ready. Those the
// player comes back to before their turn never went.
@(test)
a_section_says_it_is_not_loaded_once_what_it_loaded_goes :: proc(t:^testing.T) {
    ROOM :: base.Asset_Id{7,1}
    Case :: struct {name:string,stays,back:int,left:[5]int} // frames the first is kept, the frame the player is back in, sections left after each
    for c in ([]Case{
        {"one a frame",0,-1,{2,1,0,0,0}},
        {"the first waits for its far mesh",3,-1,{2,1,1,0,0}},
        {"the player comes back",0,1,{2,2,2,2,2}},
    }) {
        w:Streaming_World
        if !test_world_init(t,&w) {return}
        defer test_world_destroy(&w)
        assets:host.Assets
        app:=host.App{assets=&assets,allocator=context.allocator}
        world:=test_world_ref(&w)
        sections,rooms:[3]core.Entity
        for &e,i in sections {
            e,rooms[i]=core.create(&w.entities),core.create(&w.entities)
            core.add(&w.ids,e,core.Id{base.Entity_Id(i+1)})
            core.add(&w.references,e,scene.Scene_Reference{scene=ROOM,loaded=ROOM,extents={5,5,5},rule=.Spatial})
            core.add(&w.worlds,e,core.World_Transform{transform={rotation=1,scale=1}})
            core.add(&w.parents,rooms[i],core.Parent{e,0})
        }
        test_world_settle(&w)
        seen:Streaming_Seen
        defer streaming_seen_free(&seen)
        stays:scene.Section_Stays
        defer delete(stays.queue.items)
        problems:core.Problems
        sources:=scene.Streaming_Sources{count=1}
        frame :: proc(w:^Streaming_World,app:^host.App,world:core.World_Ref,seen:^Streaming_Seen,sources:^scene.Streaming_Sources,stays:^scene.Section_Stays,problems:^core.Problems,x:f32) {
            if x!=sources.items[0].position.x {
                sources.revision+=1
                sources.items[0]={position={x,0,0},ahead={x,0,0}}
            }
            app.stats.frames+=1
            streaming_sections(core.ref(sources),core.read(&w.references),core.read(&w.worlds),{},seen,&w.requests,{})
            scene.scene_sections(world,app,&w.references,&w.requests,core.ref(sources),core.read(&w.worlds),core.read(&w.ids),nil,nil,{},{},nil,stays,problems)
            test_world_settle(w)
        }
        for _ in 0..<2 {frame(&w,&app,world,&seen,&sources,&stays,&problems,1)}
        for want,at in c.left {
            if at<c.stays {scene.section_stay(&stays,sections[0])}
            frame(&w,&app,world,&seen,&sources,&stays,&problems,c.back>=0 && at>=c.back?1:1000)
            left:=0
            for e,i in sections {
                r,_:=core.get(&w.references,e)
                there:=core.alive(&w.entities,rooms[i])
                left+=int(there)
                // One that went is asked again once the player is back, and nothing loads here.
                testing.expectf(t,(r.streamed!=.Unloaded)==(there || c.back>=0 && at>=c.back) && (r.loaded!={})==there,"%s, frame %d: section %d says %v with what it loaded there: %v",c.name,at,i,r.streamed,there)
            }
            testing.expectf(t,left==want,"%s, frame %d: %d left, not %d",c.name,at,left,want)
        }
        testing.expect_value(t,problems.count,0)
    }
}

@(test)
crossings_ignore_motion_until_the_first_section_arrives :: proc(t:^testing.T) {
    w:Streaming_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    mover:=core.create(&w.entities)
    core.add(&w.motions,mover,core.Motion{awake=true})
    core.add(&w.worlds,mover,core.World_Transform{transform={rotation=1,scale=1}})
    run :: proc(w:^Streaming_World) {
        test_world_settle(w)
        streaming_crossings(core.read(&w.motions),core.read(&w.references),core.read(&w.worlds),
            core.read(&w.roaming),core.read(&w.carried),core.ref(&w.hierarchy),&w.parents,
            &w.transforms,&w.places,&w.members,&w.crossings,nil)
    }
    run(&w)
    testing.expect(t,len(w.crossings.homes)==0)
    section:=core.create(&w.entities)
    core.add(&w.references,section,scene.Scene_Reference{scene={1,1},loaded={1,1}})
    run(&w)
    testing.expect(t,len(w.crossings.homes)>core.entity_index(mover) &&
        w.crossings.homes[core.entity_index(mover)].entity==mover)
}

@(test)
bench_section_sources :: proc(t:^testing.T) {
    if !#config(SPATIAL_CPU_BENCH,false) {return}
    w:Streaming_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    section_grid(t,&w,10_000)
    seen:Streaming_Seen
    defer streaming_seen_free(&seen)
    sources:=scene.Streaming_Sources{count=1}
    for teleport in ([?]bool{false,true}) {
        samples:[151]f64
        requests:=0
        for i in -5..<len(samples) {
            x:=f32(i+5)*8+256
            if teleport {x=f32((i+5)%2)*2400+256}
            sources.revision+=1
            sources.items[0]={position={x,0,1600},ahead={x+64,0,1600}}
            start:=time.tick_now()
            streaming_sections(core.ref(&sources),core.read(&w.references),core.read(&w.worlds),
                {},&seen,&w.requests,{})
            if i>=0 {samples[i]=time.duration_milliseconds(time.tick_since(start))}
            for request in core.take(&w.requests.queue) {
                core.edit(&w.references,request.entity).streamed=request.state
                requests+=1
            }
        }
        slice.sort(samples[:])
        fmt.printfln("BENCH 10000 sections teleport=%v %.4f ms, %d requests",teleport,
            samples[len(samples)/2],requests)
    }
}
