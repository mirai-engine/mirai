package scene

import "base:runtime"
import "core:fmt"
import os "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import input "mirai:engine/input"
import "mirai:host"
import render "mirai:render"
import "mirai:std/base"
import "mirai:std/jobs"

@(private) Section_Test_Lamp :: struct {range:f32}
@(private) Section_Test_Link :: struct {target:core.Entity}
// Draws a far form of its own, as a terrain does.
@(component,far)
@(private) Section_Test_Ground :: struct {height:f32}

// A World with what sections need, as the generator makes one.
@(private)
@(test_world,steps="scene_holds")
Section_World :: struct {
    using world:Test_World,
    ids:core.Table(core.Id),
    names:core.Table(core.Name),
    transforms:core.Table(core.Transform),
    worlds:core.Table(core.World_Transform),
    parents:core.Table(core.Parent),
    disabled:core.Table(core.Disabled),
    keeps:core.Table(core.Keep),
    references:core.Table(Scene_Reference),
    placed:core.Table(Prefab_Instance),
    pendings:core.Table(Prefab_Pending),
    members:core.Table(Section_Member),
    held:core.Table(Section_Held),
    dormants:core.Table(Dormant),
    tombstones:core.Table(Tombstone),
    roaming:core.Table(Roaming),
    lamps:core.Table(Section_Test_Lamp),
    links:core.Table(Section_Test_Link),
    grounds:core.Table(Section_Test_Ground),
    kept:core.Table(Far_Kept),
    seats:core.Table(input.Seat),
    remotes:core.Table(core.Remote),
    hierarchy:core.Hierarchy,
    unresolved:Unresolved_References,
    records:Section_Records,
    root:Scene_Root,
    frame:core.Frame_Input,
    time:core.Time,
    timing:core.Frame_Time,
    settings:Section_Settings,
}

// A project with that World and its assets in a temporary folder, and the
// loads and requests of its sections.
@(private="file")
Section_Fixture :: struct {
    folder:string,
    types:asset.Types,
    info:core.World_Info,
    app:host.App,
    world:^Section_World,
    loads:Section_Loads,
    loading:Section_Loading,
    requests:Section_Requests,
    sources:Streaming_Sources,
    views:Section_Views,
    problems:^core.Problems,
}

@(private="file")
section_fixture_open :: proc(t:^testing.T,f:^Section_Fixture,name:string) -> bool {
    f.folder=base.test_folder(t,fmt.tprintf("sections-%s",name))
    if f.folder=="" {return false}
    f.info=test_info(t,Section_World) or_return
    asset.types_init(&f.types)
    f.app={info=&f.info,assets=new(host.Assets),allocator=context.allocator}
    if !testing.expect(t,f.app.assets!=nil && host.assets_init(f.app.assets,{root=f.folder,capacity=8})) {
        free(f.app.assets)
        asset.types_destroy(&f.types)
        test_info_destroy(&f.info)
        return false
    }
    f.world=cast(^Section_World)host.app_world_create(&f.app)
    f.problems=new(core.Problems)
    return testing.expect(t,f.world!=nil)
}

@(private="file")
section_fixture_close :: proc(f:^Section_Fixture) {
    section_loads_free(&f.loads)
    delete(f.requests.queue.items)
    delete(f.views.items)
    free(f.problems)
    host.app_world_free(&f.app,f.world)
    delete(f.app.worlds)
    host.assets_destroy(f.app.assets)
    free(f.app.assets)
    asset.types_destroy(&f.types)
    test_info_destroy(&f.info)
}

@(private="file")
section_ref :: proc(f:^Section_Fixture) -> core.World_Ref {return host.app_world_ref(&f.app,f.world)}

// A frame of what sections run: their states, then the fields that wait for them.
@(private="file")
section_frame :: proc(f:^Section_Fixture) {
    w:=section_ref(f)
    scene_sections(w,&f.app,&f.world.references,&f.requests,core.ref(&f.sources),core.read(&f.world.worlds),core.read(&f.world.ids),&f.loads,&f.loading,core.ref(&f.world.root),core.ref(&f.views),nil,nil,f.problems)
    core.world_settle(w)
    scene_references(w,&f.world.unresolved,core.read(&f.world.ids))
    core.world_settle(w)
}

@(private="file")
section_save :: proc(t:^testing.T,f:^Section_Fixture,doc:^asset.Scene,name:string) {
    testing.expect_value(t,asset.scene_save(doc,fmt.tprintf("%s/%s",f.folder,name)),asset.Error.None)
    asset.scene_destroy(doc)
}

@(private="file")
section_entity :: proc(f:^Section_Fixture,id:base.Entity_Id) -> core.Entity {return core.entity_of(&f.world.entities,id)}

// How many entities of the world have an Id.
@(private="file")
section_ids :: proc(f:^Section_Fixture,id:base.Entity_Id) -> (count:int) {
    ids:=core.raw(&f.world.ids)
    for row in 0..<core.raw_count(ids) {
        if (^core.Id)(core.raw_value(ids,type_info_of(core.Id),row)).value==id {count+=1}
    }
    return
}

@(private="file") SECTION_ROOT :: base.Asset_Id{0x6a,1}
@(private="file") SECTION_ROOM :: base.Asset_Id{0x6a,2}

// A level with a room it streams, 10 m along x, and a switch that names the
// lamp of the room; the room has a lamp, a chest with a lid, a crate, a shelf
// with a book, and a wanderer.
@(private="file")
section_level_write :: proc(t:^testing.T,f:^Section_Fixture) {
    at :: proc(x,y:f32) -> core.Transform {return {position={x,y,0},rotation=1,scale={1,1,1}}}
    root:asset.Scene;asset.scene_init(&root,&f.types,SECTION_ROOT)
    asset.scene_entity_add(&root,1,0,"Room")
    asset.scene_set(&root,1,"Transform",&core.Transform{position={10,0,0},rotation=1,scale={1,1,1}})
    asset.scene_set(&root,1,"Scene_Reference",&Scene_Reference{scene=SECTION_ROOM,rule=.Spatial,extents={20,20,20}})
    asset.scene_entity_add(&root,2,0,"Switch")
    asset.scene_set(&root,2,"Section_Test_Link",&Section_Test_Link{core.Entity(id_in(1,10))})
    section_save(t,f,&root,"root.scene")
    room:asset.Scene;asset.scene_init(&room,&f.types,SECTION_ROOM)
    Thing :: struct {id,parent:base.Entity_Id,name:string,x,y,range:f32}
    things:=[]Thing{{10,0,"Lamp",1,0,1},{11,0,"Chest",0,0,2},{16,11,"Lid",0,1,6},{12,0,"Crate",0,0,3},{13,0,"Shelf",5,0,0},{14,13,"Book",0,1,4},{15,0,"Wanderer",2,0,0}}
    for thing in things {
        asset.scene_entity_add(&room,thing.id,thing.parent,thing.name)
        pose:=at(thing.x,thing.y)
        asset.scene_set(&room,thing.id,"Transform",&pose)
        if thing.range>0 {asset.scene_set(&room,thing.id,"Section_Test_Lamp",&Section_Test_Lamp{thing.range})}
    }
    section_save(t,f,&room,"room.scene")
}

// A room streamed loaded and off holds what it loaded, asked on lets go of
// it; dropped, what changed in it sleeps (a chest
// opened, a book whose shelf went, a coin added), what was destroyed leaves a
// tombstone, what roams hangs from the root, and the switch that named its
// lamp waits for it again; loaded again, all of it is there before it joins,
// once, and the switch names the new lamp.
@(test)
a_streamed_section_holds_and_comes_back_as_it_was_left :: proc(t:^testing.T) {
    f:Section_Fixture
    if !section_fixture_open(t,&f,"stream") {return}
    defer section_fixture_close(&f)
    section_level_write(t,&f)
    w:=section_ref(&f)
    if _,error:=load(w,&f.app,"root.scene");!testing.expect_value(t,error,Error.None) {return}
    f.world.frame.view_ready=true
    room,switch_:=section_entity(&f,1),section_entity(&f,2)
    LINK:=base.name_hash("Section_Test_Link")
    testing.expect_value(t,unresolved_target(&f.world.unresolved,switch_,LINK,0),id_in(1,10))

    section_stream(&f.requests,room,.Loaded)
    section_frame(&f)
    links:core.Seen
    _=core.touched(&f.world.links,&links)
    section_frame(&f)
    reference,_:=core.get(&f.world.references,room)
    testing.expect_value(t,reference.state,Section_State.Active)
    testing.expect_value(t,section_state(reference),Section_State.Loaded)
    testing.expect(t,reference.loaded==SECTION_ROOM && reference.held,"it joins off")
    lamp:=section_entity(&f,id_in(1,10))
    testing.expect(t,core.alive(&f.world.entities,lamp) && row_has(&f.world.held,lamp) && row_has(&f.world.disabled,lamp),"what it loaded is held")
    link,_:=core.get(&f.world.links,switch_)
    testing.expect_value(t,link.target,lamp)
    testing.expect(t,core.touched(&f.world.links,&links),"the field resolved is stamped")
    testing.expect(t,len(f.world.unresolved.resolved)==1 && f.world.unresolved.resolved[0].entity==switch_,"and said to be the load's, not an edit")

    section_stream(&f.requests,room,.Active)
    section_frame(&f)
    testing.expect(t,!row_has(&f.world.disabled,lamp) && !row_has(&f.world.held,lamp),"on, it lets go of what it held")

    // A view of the editor shows it off over what streams, and lets go of it as it was.
    section_view(&f.views,room,.Loaded)
    section_frame(&f)
    reference,_=core.get(&f.world.references,room)
    testing.expect(t,reference.held && reference.streamed==.Active && row_has(&f.world.held,lamp),"the view holds it; what streams stays")
    section_view(&f.views,room,{},false)
    section_frame(&f)
    testing.expect(t,!row_has(&f.world.held,lamp),"without the view it is on again")

    chest,crate,book,wanderer:=section_entity(&f,id_in(1,11)),section_entity(&f,id_in(1,12)),section_entity(&f,id_in(1,14)),section_entity(&f,id_in(1,15))
    core.edit(&f.world.lamps,chest).range=9
    core.edit(&f.world.lamps,book).range=8
    core.destroy(&f.world.entities,crate)
    core.add(&f.world.roaming,wanderer,Roaming{})
    coin:=core.create(&f.world.entities)
    core.add(&f.world.ids,coin,core.Id{777})
    core.add(&f.world.parents,coin,core.Parent{room,10})
    core.add(&f.world.transforms,coin,core.Transform{position={3,0,0},rotation=1,scale={1,1,1}})
    core.world_settle(w)

    // The shelf did not change and goes; the book on it did, and stays where it is.
    section_stream(&f.requests,room,.Unloaded)
    section_frame(&f)
    testing.expect(t,f.world.frame.view_ready,"section changes leave local control alone")
    testing.expect(t,!core.alive(&f.world.entities,lamp),"what did not change goes")
    for x in ([]core.Entity{chest,book,coin}) {
        testing.expect(t,row_has(&f.world.dormants,x) && row_has(&f.world.disabled,x) && row_has(&f.world.held,x),"what changed sleeps, off because of its section")
    }
    testing.expect(t,!core.alive(&f.world.entities,section_entity(&f,id_in(1,16))),"the lid, as it was, goes")
    parent,_:=core.get(&f.world.parents,book)
    pose,_:=core.get(&f.world.transforms,book)
    testing.expect_value(t,parent.entity,room)
    testing.expect_value(t,pose.position,[3]f32{5,1,0})
    testing.expect(t,core.alive(&f.world.entities,wanderer) && !row_has(&f.world.parents,wanderer) && !row_has(&f.world.dormants,wanderer),"what roams hangs from the root")
    pose,_=core.get(&f.world.transforms,wanderer)
    testing.expect_value(t,pose.position,[3]f32{12,0,0})
    buried:=map[base.Entity_Id]bool{}
    defer delete(buried)
    for row in 0..<core.raw_count(core.raw(&f.world.tombstones)) {buried[(^Tombstone)(core.raw_value(core.raw(&f.world.tombstones),type_info_of(Tombstone),row)).id]=true}
    testing.expect(t,buried[id_in(1,12)] && buried[id_in(1,15)] && len(buried)==2,"the crate and the wanderer leave tombstones")
    link,_=core.get(&f.world.links,switch_)
    testing.expect_value(t,link.target,core.NONE)
    testing.expect_value(t,unresolved_target(&f.world.unresolved,switch_,LINK,0),id_in(1,10))
    testing.expect(t,len(f.world.unresolved.resolved)==1 && f.world.unresolved.resolved[0].entity==switch_,"the none the drop wrote is said to be the drop's, not an edit")
    saved:asset.Scene
    if _,error:=capture(w,&saved,&f.types,{id=SECTION_ROOT});testing.expect_value(t,error,Error.None) {
        named,_:=asset.scene_get(&saved,2,"Section_Test_Link",Section_Test_Link)
        testing.expect_value(t,named.target,core.Entity(id_in(1,10)))
        asset.scene_destroy(&saved)
    }
    testing.expect_value(t,len(f.world.records.items),0)

    section_stream(&f.requests,room,.Active)
    section_frame(&f)
    section_frame(&f)
    chest=section_entity(&f,id_in(1,11))
    testing.expect_value(t,section_ids(&f,id_in(1,11)),1)
    opened,_:=core.get(&f.world.lamps,chest)
    testing.expect_value(t,opened.range,9)
    lid:=section_entity(&f,id_in(1,16))
    parent,_=core.get(&f.world.parents,lid)
    testing.expect_value(t,parent.entity,chest)
    testing.expect_value(t,section_ids(&f,id_in(1,12)),0)
    testing.expect_value(t,section_ids(&f,id_in(1,15)),1)
    book=section_entity(&f,id_in(1,14))
    parent,_=core.get(&f.world.parents,book)
    pose,_=core.get(&f.world.transforms,book)
    testing.expect(t,parent.entity==room && pose.position==[3]f32{5,1,0},"the book is where it was left")
    testing.expect(t,core.alive(&f.world.entities,coin) && !row_has(&f.world.dormants,coin) && !row_has(&f.world.disabled,coin),"what was added turns on")
    testing.expect_value(t,core.raw_count(core.raw(&f.world.dormants)),0)
    testing.expect_value(t,core.raw_count(core.raw(&f.world.tombstones)),0)
    lamp=section_entity(&f,id_in(1,10))
    link,_=core.get(&f.world.links,switch_)
    testing.expect(t,link.target==lamp && lamp!=core.NONE,"the switch names the lamp that came")

    // What it took from what slept stays changed: dropped again, it sleeps again.
    section_stream(&f.requests,room,.Unloaded)
    section_frame(&f)
    testing.expect(t,row_has(&f.world.dormants,chest) && !core.alive(&f.world.entities,lamp))
}

// What of the scene of a section is not in it any more: of the section
// loaded, what was destroyed since it loaded, not what roams in it; dropped,
// its tombstones, what roamed away among them.
@(test)
a_section_says_which_entities_of_its_scene_are_gone :: proc(t:^testing.T) {
    f:Section_Fixture
    if !section_fixture_open(t,&f,"gone") {return}
    defer section_fixture_close(&f)
    section_level_write(t,&f)
    w:=section_ref(&f)
    if _,error:=load(w,&f.app,"root.scene");!testing.expect_value(t,error,Error.None) {return}
    room:=section_entity(&f,1)
    gone:=make([dynamic]base.Entity_Id,context.temp_allocator)
    documents:=assets_documents(f.app.assets)
    testing.expect(t,section_gone(w,documents,room,&gone) && len(gone)==0,"never loaded, nothing of it is gone")
    testing.expect(t,!section_gone(w,documents,section_entity(&f,2),&gone),"what is not a section says nothing")
    section_stream(&f.requests,room,.Active)
    section_frame(&f)
    section_frame(&f)
    core.destroy(&f.world.entities,section_entity(&f,id_in(1,12)))
    core.add(&f.world.roaming,section_entity(&f,id_in(1,15)),Roaming{})
    core.world_settle(w)
    testing.expect(t,section_gone(w,documents,room,&gone))
    testing.expect_value(t,len(gone),1)
    testing.expect(t,len(gone)==1 && gone[0]==id_in(1,12),"loaded, what was destroyed is gone and what roams in it is not")

    // Without its record, as a saved game loads it, its scene says what it had.
    records:=core.world_storage_of(w,Section_Records)
    saved_records:=records.items
    records.items=nil
    clear(&gone)
    testing.expect(t,section_gone(w,documents,room,&gone))
    testing.expect(t,len(gone)==1 && gone[0]==id_in(1,12),"without a record, what its scene has and the section does not")
    testing.expect(t,!section_gone(w,{},room,&gone),"without its record or its scene it cannot tell")
    records.items=saved_records

    section_stream(&f.requests,room,.Unloaded)
    section_frame(&f)
    clear(&gone)
    testing.expect(t,section_gone(w,documents,room,&gone))
    testing.expect(t,len(gone)==2 && slice.contains(gone[:],id_in(1,12)) && slice.contains(gone[:],id_in(1,15)),"dropped, its tombstones")
}

@(test)
the_launch_scene_holds_the_opening_view_until_the_world_swap :: proc(t:^testing.T) {
    f:Section_Fixture
    if !section_fixture_open(t,&f,"opening") {return}
    defer section_fixture_close(&f)
    section_level_write(t,&f)
    w:=section_ref(&f)
    f.world.frame.awaiting_view=true
    f.app.launch.scene="root.scene"
    requests:Scene_Requests
    results:Scene_Results
    launch:Scene_Launch
    loads:Scene_Loads
    defer delete(requests.queue.items)
    defer delete(results.items)
    defer {load_free(loads.job)}
    scene_requests(w,&f.app,&requests,&results,&launch,&loads,nil,{},f.problems,nil)
    if !testing.expect(t,loads.job!=nil && f.world.frame.preparing) {return}
    f.world.frame.preparing=false
    scene_requests(w,&f.app,&requests,&results,&launch,&loads,nil,{},f.problems,nil)
    testing.expect(t,loads.job==nil && !f.world.frame.preparing && f.world.root.scene==SECTION_ROOT)
    request(&requests,SECTION_ROOM)
    scene_requests(w,&f.app,&requests,&results,&launch,&loads,nil,{},f.problems,nil)
    testing.expect(t,loads.job!=nil && !f.world.frame.preparing,"the current scene stays playable")
}

// Without a view to draw, the launch scene is whole and its simulation readied when the first step of the frame
// ends, once; a player with an opening view leaves it to the phases of scene_requests.
@(test)
the_launch_scene_loads_whole_before_the_network_without_an_opening_view :: proc(t:^testing.T) {
    f:Section_Fixture
    if !section_fixture_open(t,&f,"launch") {return}
    defer section_fixture_close(&f)
    section_level_write(t,&f)
    if !testing.expect(t,jobs.system_init(&f.app.jobs,{threads=2})) {return}
    defer {host.app_assets_releases_stop(&f.app);host.app_content_destroy(&f.app);jobs.system_destroy(&f.app.jobs)}
    steps:=[1]core.Step_Info{{name="ground",library="ground",prepare=true,call=proc(data,shared,editor,app:rawptr) {
        // The passes that ready the scene, which is already the world.
        if (cast(^Section_World)data).root.scene==SECTION_ROOT {(cast(^host.App)app).building+=1}
    }}}
    order:=[1]i32{0}
    f.info.steps=steps[:]
    f.info.order[.Game][.Fixed]=order[:]
    w:=section_ref(&f)
    f.app.launch.scene="root.scene"
    requests:Scene_Requests
    results:Scene_Results
    launch:Scene_Launch
    loads:Scene_Loads
    defer delete(requests.queue.items)
    defer delete(results.items)
    defer {load_free(loads.job)}
    begin :: proc(f:^Section_Fixture,w:core.World_Ref,requests:^Scene_Requests,results:^Scene_Results,launch:^Scene_Launch,loads:^Scene_Loads) {
        scene_launch(w,&f.app,requests,results,launch,loads,nil,{},f.problems,nil)
    }
    f.world.frame.awaiting_view=true
    begin(&f,w,&requests,&results,&launch,&loads)
    testing.expect(t,!launch.taken && f.app.building==0,"the opening view keeps drawing while it loads")
    f.world.frame.awaiting_view=false
    testing.expect(t,launch_at_once(w,&f.app,&launch),"a dedicated server")
    f.app.renderer=new(render.Renderer)
    defer {free(f.app.renderer);f.app.renderer=nil}
    f.app.renderer.pipelines_async=true
    testing.expect(t,!launch_at_once(w,&f.app,&launch),"a window can draw the load in phases")
    f.app.renderer.pipelines_async=false
    f.app.launch.players=1
    for _ in 0..<2 {
        begin(&f,w,&requests,&results,&launch,&loads)
        testing.expect(t,launch.taken && loads.job==nil && f.world.root.scene==SECTION_ROOT && f.world.root.changes==1)
        testing.expect_value(t,f.app.building,1)
    }
}

// A load begun before a scene replaced the world names an entity of the world
// that was, which may be alive in the new one: it goes, and nothing of it
// joins the new world.
@(test)
a_scene_that_replaces_the_world_takes_the_sections_loading :: proc(t:^testing.T) {
    f:Section_Fixture
    if !section_fixture_open(t,&f,"replace") {return}
    defer section_fixture_close(&f)
    section_level_write(t,&f)
    MENU :: base.Asset_Id{0x6a,9}
    menu:asset.Scene;asset.scene_init(&menu,&f.types,MENU)
    asset.scene_entity_add(&menu,1,0,"Title")
    asset.scene_entity_add(&menu,2,0,"Button")
    section_save(t,&f,&menu,"menu.scene")
    w:=section_ref(&f)
    f.world.frame.view_ready=true
    if _,error:=load(w,&f.app,"root.scene");!testing.expect_value(t,error,Error.None) {return}
    testing.expect(t,!f.world.frame.view_ready && f.world.frame.awaiting_view)
    f.world.frame={view_ready=true}
    room:=section_entity(&f,1)
    section_stream(&f.requests,room,.Active)
    section_frame(&f)
    busy:=false
    for l in f.loads.items {busy||=l.job!=nil && l.entity==room}
    testing.expect(t,busy,"the room is loading")
    job,error:=load_begin(&f.app,MENU)
    if !testing.expect_value(t,error,Error.None) {return}
    load_step(job)
    testing.expect(t,f.world.frame.view_ready,"the old world still plays until the swap")
    _,error=load_end(job,w)
    testing.expect_value(t,error,Error.None)
    testing.expect(t,!f.world.frame.view_ready && f.world.frame.awaiting_view)
    testing.expect(t,core.alive(&f.world.entities,room),"the handle of the room names the title now")
    section_frame(&f)
    section_frame(&f)
    testing.expect_value(t,core.raw_count(core.raw(&f.world.lamps)),0)
    for l in f.loads.items {testing.expect(t,l.job==nil,"the load of the world that was went")}
}

// A turn or an edit can arrive after the read ended but before the section joins.
@(test)
a_finished_read_does_not_publish_a_section_no_longer_wanted :: proc(t:^testing.T) {
    for replace in ([]bool{false,true}) {
        f:Section_Fixture
        if !section_fixture_open(t,&f,fmt.tprintf("stale-%v",replace)) {return}
        defer section_fixture_close(&f)
        section_level_write(t,&f)
        if _,error:=load(section_ref(&f),&f.app,"root.scene");!testing.expect_value(t,error,Error.None) {return}
        room:=section_entity(&f,1)
        section_stream(&f.requests,room,.Active)
        section_frame(&f)
        job:=f.loads.items[0].job
        if !testing.expect(t,job!=nil && load_step(job)) {return}
        if replace {core.edit(&f.world.references,room).scene={}}
        else {section_stream(&f.requests,room,.Unloaded)}
        section_frame(&f)
        reference,_:=core.get(&f.world.references,room)
        testing.expect_value(t,reference.loaded,base.Asset_Id{})
        testing.expect_value(t,section_ids(&f,id_in(1,10)),0)
        testing.expect_value(t,len(f.loads.cancelled),0)
        testing.expect(t,f.loads.items[0].job==nil)
    }
}

// A section no longer wanted while its jobs still run, at any stage, leaves
// its place in the frame without waiting for them; the section asked again
// loads in another place meanwhile, and the load that was goes once its jobs
// end. A job that still runs is one its counter has not counted down.
@(test)
a_section_cancelled_mid_load_does_not_wait_for_its_jobs :: proc(t:^testing.T) {
    for stage in ([]Load_Phase{.Reading,.Warming,.Waiting}) {
        f:Section_Fixture
        if !section_fixture_open(t,&f,fmt.tprintf("cancel-%v",stage)) {return}
        defer section_fixture_close(&f)
        section_level_write(t,&f)
        if _,error:=load(section_ref(&f),&f.app,"root.scene");!testing.expect_value(t,error,Error.None) {return}
        room:=section_entity(&f,1)
        section_stream(&f.requests,room,.Active)
        section_frame(&f)
        job:=f.loads.items[0].job
        if !testing.expect(t,job!=nil && f.loads.items[0].entity==room,"the room is loading") {return}
        job.phase=stage
        if stage==.Warming {
            job.budget=host.assets_load_open(f.app.assets)
            host.assets_load_alone(f.app.assets,job.budget)
        }
        job.counter.pending+=1
        section_stream(&f.requests,room,.Unloaded)
        section_frame(&f)
        for l in f.loads.items {testing.expect(t,l.job==nil,"its place is free")}
        testing.expect_value(t,f.app.assets.loads.alone,u64(0))
        testing.expect(t,len(f.loads.cancelled)==1 && f.loads.cancelled[0]==job,"it goes once its jobs end")
        section_stream(&f.requests,room,.Active)
        section_frame(&f)
        section_frame(&f)
        reference,_:=core.get(&f.world.references,room)
        testing.expect_value(t,reference.loaded,SECTION_ROOM)
        testing.expect_value(t,len(f.loads.cancelled),1)
        job.counter.pending-=1
        section_frame(&f)
        testing.expect_value(t,len(f.loads.cancelled),0)
    }
}

// Ten cells in a row, 20 m apart, all asked on, and four places to load
// them: the cell the player stands in loads first, then the nearest, whatever
// the order of the table, and the player is held, on and drawn, until its
// cell joins. A player that teleports to the other end, with every place
// taken, takes the place of the load farthest from it, and is held there; one
// held that teleports into another cell not loaded is held by that one, and
// one that teleports into a loaded cell is let go at once.
@(test)
the_section_a_player_stands_in_loads_first_and_holds_it_until_it_joins :: proc(t:^testing.T) {
    f:Section_Fixture
    if !section_fixture_open(t,&f,"near") {return}
    defer section_fixture_close(&f)
    CELL :: base.Asset_Id{0x6c,1}
    cell:asset.Scene;asset.scene_init(&cell,&f.types,CELL)
    asset.scene_entity_add(&cell,1,0,"Lamp")
    asset.scene_set(&cell,1,"Section_Test_Lamp",&Section_Test_Lamp{1})
    section_save(t,&f,&cell,"cell.scene")
    host.assets_scan(f.app.assets)
    w:=f.world
    cells:[10]core.Entity
    for &c,i in cells {
        c=core.create(&w.entities)
        core.add(&w.ids,c,core.Id{base.Entity_Id(i+1)})
        core.add(&w.references,c,Scene_Reference{scene=CELL,extents={5,5,5},rule=.Manual})
        core.add(&w.worlds,c,core.World_Transform{transform={position={f32(i)*20,0,0},rotation=1,scale=1}})
    }
    body,seat:=core.create(&w.entities),core.create(&w.entities)
    core.add(&w.transforms,body,core.Transform{position={180,0,0},rotation=1,scale=1})
    core.add(&w.worlds,body,core.World_Transform{transform={position={180,0,0},rotation=1,scale=1}})
    core.add(&w.seats,seat,input.Seat{body=body})
    core.world_settle(section_ref(&f))
    stand :: proc(f:^Section_Fixture,x:f32) {
        f.sources.items[0]={position={x,0,0},ahead={x,0,0}}
        f.sources.count=1
    }
    frame :: proc(f:^Section_Fixture) {
        section_frame(f)
        w:=f.world
        f.info.loops[.Game][.Fixed](w,nil,nil,&f.app)
        core.world_settle(section_ref(f))
        scene_opening(&w.frame,core.read(&w.seats),core.read(&w.remotes),{},{},core.read(&w.references),core.read(&w.worlds))
    }
    loading :: proc(f:^Section_Fixture,cells:[]core.Entity) -> (set:bit_set[0..<10]) {
        for l in f.loads.items {for c,i in cells {if l.job!=nil && l.entity==c {set+={i}}}}
        return
    }
    held :: proc(t:^testing.T,f:^Section_Fixture,body:core.Entity,want:bool,why:string,loc:=#caller_location) {
        testing.expect(t,!core.entity_off(&f.world.entities,body),"a held body stays on, drawn",loc=loc)
        testing.expect(t,core.has(&f.world.held,body)==want,why,loc=loc)
    }
    teleport :: proc(f:^Section_Fixture,body:core.Entity,x:f32) {
        core.edit(&f.world.transforms,body).position={x,0,0}
        core.edit(&f.world.worlds,body).position={x,0,0}
        stand(f,x)
    }
    stand(&f,180)
    w.frame.awaiting_view=true
    frame(&f)
    testing.expect(t,w.frame.preparing,"the opening draw still lacks the player's section")
    testing.expect_value(t,loading(&f,cells[:]),bit_set[0..<10]{6,7,8,9})
    held(t,&f,body,true,"held while its cell loads")
    testing.expect(t,!ready_at(core.read(&w.references),core.read(&w.worlds),{180,0,0}),"its cell is not ready")
    hold :: proc(w:^Section_World) -> bool {
        w.frame.preparing=false
        scene_opening(&w.frame,core.read(&w.seats),core.read(&w.remotes),{},{},core.read(&w.references),core.read(&w.worlds))
        return w.frame.preparing
    }
    testing.expect(t,hold(w),"a held seat still needs another opening draw")
    core.add(&w.remotes,body,{})
    core.world_settle(section_ref(&f))
    testing.expect(t,!hold(w),"a remote body does not delay the local opening")
    core.remove(&w.remotes,body)
    core.world_settle(section_ref(&f))
    core.edit(&w.seats,seat).remote=true
    testing.expect(t,!hold(w),"remote drivers do not delay the local opening")
    opening:=Opening_Sources{positions={0={180,0,0}},count=1}
    for wait in Section_Wait {
        w.frame.preparing=false
        scene_opening(&w.frame,core.read(&w.seats),core.read(&w.remotes),core.ref(&opening),{wait=wait},core.read(&w.references),core.read(&w.worlds))
        testing.expect_value(t,w.frame.preparing,wait==.Hold)
    }
    core.edit(&w.seats,seat).remote=false
    testing.expect(t,hold(w),"a local driver took over the held body")
    pending:=core.edit(&w.references,cells[9])
    pending.failed=pending.scene
    testing.expect(t,ready_at(core.read(&w.references),core.read(&w.worlds),{180,0,0}))
    testing.expect(t,!ready_at(core.read(&w.references),core.read(&w.worlds),{180,0,0},allow_failed=false))
    pending.failed={}
    w.frame.preparing=false
    frame(&f)
    testing.expect(t,!w.frame.preparing,"the other cells do not hold the opening")
    w.frame.awaiting_view=false
    reference,_:=core.get(&w.references,cells[9])
    testing.expect_value(t,reference.loaded,CELL)
    held(t,&f,body,false,"its cell joined")
    // One joins in each frame, the nearest first; those that begin go on in their jobs from here on.
    for begun:=5;; begun-=1 {
        for l in f.loads.items {if l.entity==cells[begun] {l.job.counter.pending+=1}}
        testing.expect_value(t,loading(&f,cells[:]),bit_set[0..<10]{begun,begun+1,begun+2,begun+3})
        if begun==2 {break}
        frame(&f)
    }
    // The player teleports to the first cell.
    teleport(&f,body,0)
    frame(&f)
    testing.expect_value(t,loading(&f,cells[:]),bit_set[0..<10]{0,2,3,4})
    testing.expect_value(t,len(f.loads.cancelled),1)
    held(t,&f,body,true,"held where it went")
    testing.expect(t,!w.frame.preparing,"after opening, a teleport holds the body alone")
    // Held, it teleports into the second cell, not loaded either.
    for l in f.loads.items {if l.entity==cells[0] {l.job.counter.pending+=1}}
    teleport(&f,body,20)
    frame(&f)
    testing.expect_value(t,loading(&f,cells[:]),bit_set[0..<10]{0,1,2,3})
    testing.expect_value(t,len(f.loads.cancelled),2)
    held(t,&f,body,true,"held by the cell it went to")
    for l in f.loads.items {
        if l.entity==cells[0] {testing.expect(t,!l.job.whole,"the cell left behind gives the frame back")}
        if l.entity==cells[1] {testing.expect(t,l.job.whole,"the current cell has priority")}
    }
    // Held, it teleports into the last cell, which is loaded.
    for l in f.loads.items {if l.entity==cells[1] {l.job.counter.pending+=1}}
    teleport(&f,body,180)
    frame(&f)
    held(t,&f,body,false,"let go at once where its cell is loaded")
    testing.expect(t,ready_at(core.read(&w.references),core.read(&w.worlds),{180,0,0}),"its cell is ready")
    for l in f.loads.items {if l.job!=nil {l.job.counter.pending-=1}}
    for job in f.loads.cancelled {job.counter.pending-=1}
    for _ in 0..<len(cells) {frame(&f)}
    for c in cells {
        r,_:=core.get(&w.references,c)
        testing.expect_value(t,r.loaded,CELL)
    }
    testing.expect_value(t,len(f.loads.cancelled),0)
}

// Loads that end together join one a frame, and sections asked to go together
// drop one a frame; what waits for its turn stays as it was, on or held. What
// draws a far form of its own is on from the frame its section joins, also off.
@(test)
a_frame_joins_one_section_and_drops_one :: proc(t:^testing.T) {
    for held in ([2]bool{false,true}) {
        f:Section_Fixture
        if !section_fixture_open(t,&f,"turns") {return}
        defer section_fixture_close(&f)
        CELL :: base.Asset_Id{0x6c,2}
        cell:asset.Scene;asset.scene_init(&cell,&f.types,CELL)
        asset.scene_entity_add(&cell,1,0,"Lamp")
        asset.scene_set(&cell,1,"Section_Test_Lamp",&Section_Test_Lamp{1})
        asset.scene_entity_add(&cell,2,0,"Ground")
        asset.scene_set(&cell,2,"Section_Test_Ground",&Section_Test_Ground{3})
        section_save(t,&f,&cell,"cell.scene")
        host.assets_scan(f.app.assets)
        w:=f.world
        cells:[SECTION_LOADS]core.Entity
        for &c,i in cells {
            c=core.create(&w.entities)
            core.add(&w.ids,c,core.Id{base.Entity_Id(i+1)})
            core.add(&w.references,c,Scene_Reference{scene=CELL,extents={5,5,5},rule=.Manual,state=held?.Loaded:.Active})
        }
        core.world_settle(section_ref(&f))
        count :: proc(w:^Section_World) -> (loaded,on:int) {
            for r in w.references.values {if r.loaded!={} {loaded+=1}}
            return loaded,core.count(&w.lamps)
        }
        section_frame(&f)
        for want in 1..=len(cells) {
            section_frame(&f)
            loaded,on:=count(w)
            testing.expect_value(t,[2]int{loaded,on},[2]int{want,held?0:want})
            testing.expect_value(t,core.count(&w.grounds),want)
        }
        for c in cells {section_request(&f.requests,c,.Unloaded)}
        for gone in 1..=len(cells) {
            section_frame(&f)
            loaded,on:=count(w)
            testing.expect_value(t,[2]int{loaded,on},[2]int{len(cells)-gone,held?0:len(cells)-gone})
        }
    }
}

// A section whose file goes while it loads does not load, is not tried
// again, and holds no player standing in it; one that loads with it whose
// file goes stays empty. Either says so.
@(test)
a_section_whose_file_goes_while_it_loads_fails_and_lets_its_player_go :: proc(t:^testing.T) {
    for gone in ([]string{"outer.scene","inner.scene"}) {
        f:Section_Fixture
        if !section_fixture_open(t,&f,fmt.tprintf("gone-%s",gone[:5])) {return}
        defer section_fixture_close(&f)
        OUTER :: base.Asset_Id{0x6d,1}
        INNER :: base.Asset_Id{0x6d,2}
        outer:asset.Scene;asset.scene_init(&outer,&f.types,OUTER)
        asset.scene_entity_add(&outer,1,0,"Inner")
        asset.scene_set(&outer,1,"Scene_Reference",&Scene_Reference{scene=INNER})
        section_save(t,&f,&outer,"outer.scene")
        inner:asset.Scene;asset.scene_init(&inner,&f.types,INNER)
        asset.scene_entity_add(&inner,1,0,"Lamp")
        asset.scene_set(&inner,1,"Section_Test_Lamp",&Section_Test_Lamp{1})
        section_save(t,&f,&inner,"inner.scene")
        host.assets_scan(f.app.assets)
        w:=f.world
        e,body,seat:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
        core.add(&w.ids,e,core.Id{1})
        core.add(&w.references,e,Scene_Reference{scene=OUTER,extents={5,5,5},rule=.Manual,far=OUTER})
        core.add(&w.worlds,e,core.World_Transform{transform={rotation=1,scale=1}})
        core.add(&w.transforms,body,core.TRANSFORM_IDENTITY)
        core.add(&w.worlds,body,core.World_Transform{transform={rotation=1,scale=1}})
        core.add(&w.seats,seat,input.Seat{body=body})
        core.world_settle(section_ref(&f))
        frame :: proc(f:^Section_Fixture) {
            section_frame(f)
            w:=f.world
            f.info.loops[.Game][.Fixed](w,nil,nil,&f.app)
            core.world_settle(section_ref(f))
            scene_opening(&w.frame,core.read(&w.seats),core.read(&w.remotes),{},{},core.read(&w.references),core.read(&w.worlds))
        }
        w.time.tick=37
        testing.expect_value(t,os.remove(fmt.tprintf("%s/%s",f.folder,gone)),nil)
        w.frame.awaiting_view=true
        for _ in 0..<3 {
            w.frame.preparing=false
            frame(&f)
        }
        testing.expect(t,!w.frame.preparing,"a failed section must not freeze the opening")
        reference,_:=core.get(&w.references,e)
        if gone=="inner.scene" {
            testing.expect_value(t,reference.loaded,OUTER)
            inner,_:=core.get(&w.references,core.entity_at(&w.references,1))
            testing.expect(t,inner.loaded==INNER && inner.failed=={},"what loads with it stays empty")
        } else {
            testing.expect_value(t,reference.failed,OUTER)
            testing.expect_value(t,w.timing.fence.oldest,u64(37))
            testing.expect_value(t,reference.loaded,base.Asset_Id{})
        }
        testing.expect_value(t,core.raw_count(core.raw(&w.lamps)),0)
        testing.expect(t,f.problems.count>0,"it says the section did not load")
        testing.expect(t,!core.has(&w.held,body),"the player goes on")
        testing.expect(t,ready_at(core.read(&w.references),core.read(&w.worlds),{0,0,0}),"nothing there is to load")
        for l in f.loads.items {testing.expect(t,l.job==nil,"it is not tried again")}
    }
}

@(private="file") SECTION_A :: base.Asset_Id{0x6b,1}
@(private="file") SECTION_B :: base.Asset_Id{0x6b,2}

// a.scene references b.scene, which references a.scene, both by hand: the
// second does not load, and its problem names the scenes around it.
@(test)
a_section_inside_its_own_scene_names_the_scenes_around_it :: proc(t:^testing.T) {
    f:Section_Fixture
    if !section_fixture_open(t,&f,"cycle") {return}
    defer section_fixture_close(&f)
    a:asset.Scene;asset.scene_init(&a,&f.types,SECTION_A)
    asset.scene_entity_add(&a,1,0,"B")
    asset.scene_set(&a,1,"Scene_Reference",&Scene_Reference{scene=SECTION_B,rule=.Manual,state=.Unloaded})
    section_save(t,&f,&a,"a.scene")
    b:asset.Scene;asset.scene_init(&b,&f.types,SECTION_B)
    asset.scene_entity_add(&b,5,0,"A again")
    asset.scene_set(&b,5,"Scene_Reference",&Scene_Reference{scene=SECTION_A,rule=.Manual,state=.Unloaded})
    section_save(t,&f,&b,"b.scene")
    w:=section_ref(&f)
    if _,error:=load(w,&f.app,"a.scene");!testing.expect_value(t,error,Error.None) {return}
    section_request(&f.requests,section_entity(&f,1),.Active)
    section_frame(&f)
    section_frame(&f)
    inner:=section_entity(&f,id_in(1,5))
    if !testing.expect(t,inner!=core.NONE,"b loaded") {return}
    section_request(&f.requests,inner,.Active)
    section_frame(&f)
    problem:=core.problem_find(f.problems,inner,"scene.section")
    if testing.expect(t,problem!=nil) {
        text:=base.text_get(problem.text[:])
        testing.expect(t,strings.contains(text,"a.scene > b.scene > a.scene"),text)
    }
    reference,_:=core.get(&f.world.references,inner)
    testing.expect_value(t,reference.failed,SECTION_A)
    for l in f.loads.items {testing.expect(t,l.job==nil)}
}

@(private="file") SECTION_FIRST :: base.Asset_Id{0x6c,1}
@(private="file") SECTION_SECOND :: base.Asset_Id{0x6c,2}

// A seat kept across scenes waits for the body it names in the scene that
// comes, and names it once it is there.
@(test)
what_is_kept_across_scenes_keeps_the_fields_it_waits_for :: proc(t:^testing.T) {
    f:Section_Fixture
    if !section_fixture_open(t,&f,"keep") {return}
    defer section_fixture_close(&f)
    first:asset.Scene;asset.scene_init(&first,&f.types,SECTION_FIRST)
    asset.scene_entity_add(&first,1,0,"Seat")
    section_save(t,&f,&first,"first.scene")
    second:asset.Scene;asset.scene_init(&second,&f.types,SECTION_SECOND)
    asset.scene_entity_add(&second,40,0,"Body")
    section_save(t,&f,&second,"second.scene")
    w:=section_ref(&f)
    if _,error:=load(w,&f.app,"first.scene");!testing.expect_value(t,error,Error.None) {return}
    seat:=section_entity(&f,1)
    core.add(&f.world.keeps,seat,core.Keep{})
    core.add(&f.world.links,seat,Section_Test_Link{})
    append(&f.world.unresolved.items,Unresolved_Reference{seat,base.name_hash("Section_Test_Link"),0,40})
    core.world_settle(w)
    job,error:=load_begin(&f.app,SECTION_SECOND)
    if !testing.expect_value(t,error,Error.None) {return}
    load_step(job)
    _,error=load_end(job,w)
    testing.expect_value(t,error,Error.None)
    references_resolve(w)
    seat=section_entity(&f,1)
    link,kept:=core.get(&f.world.links,seat)
    testing.expect(t,kept,"the seat passed")
    testing.expect(t,link.target==section_entity(&f,40) && link.target!=core.NONE,"it names the body of the scene that came")
}

@(private="file") SECTION_OUTER :: base.Asset_Id{0x6d,1}
@(private="file") SECTION_HALL :: base.Asset_Id{0x6d,2}
@(private="file") SECTION_VAULT :: base.Asset_Id{0x6d,3}

// A vault inside a hall: dropping the hall drops the vault first, whose gold
// changed, so the reference of the vault stays asleep with the gold under
// it; loaded again, the hall gives the vault back and the vault its gold.
@(test)
a_section_inside_a_dropped_one_keeps_what_changed_in_it :: proc(t:^testing.T) {
    f:Section_Fixture
    if !section_fixture_open(t,&f,"nested") {return}
    defer section_fixture_close(&f)
    outer:asset.Scene;asset.scene_init(&outer,&f.types,SECTION_OUTER)
    asset.scene_entity_add(&outer,1,0,"Hall")
    asset.scene_set(&outer,1,"Scene_Reference",&Scene_Reference{scene=SECTION_HALL,rule=.Manual})
    section_save(t,&f,&outer,"outer.scene")
    hall:asset.Scene;asset.scene_init(&hall,&f.types,SECTION_HALL)
    asset.scene_entity_add(&hall,20,0,"Door")
    asset.scene_set(&hall,20,"Section_Test_Lamp",&Section_Test_Lamp{1})
    asset.scene_entity_add(&hall,21,0,"Vault")
    asset.scene_set(&hall,21,"Scene_Reference",&Scene_Reference{scene=SECTION_VAULT,rule=.Manual})
    section_save(t,&f,&hall,"hall.scene")
    vault:asset.Scene;asset.scene_init(&vault,&f.types,SECTION_VAULT)
    asset.scene_entity_add(&vault,30,0,"Gold")
    asset.scene_set(&vault,30,"Section_Test_Lamp",&Section_Test_Lamp{5})
    asset.scene_entity_add(&vault,31,0,"Dust")
    asset.scene_set(&vault,31,"Section_Test_Lamp",&Section_Test_Lamp{0.5})
    section_save(t,&f,&vault,"vault.scene")
    w:=section_ref(&f)
    if _,error:=load(w,&f.app,"outer.scene");!testing.expect_value(t,error,Error.None) {return}
    for _ in 0..<4 {section_frame(&f)}
    VAULT_ID:=id_in(1,21)
    gold:=section_entity(&f,id_in(VAULT_ID,30))
    if !testing.expect(t,gold!=core.NONE,"the hall and its vault loaded") {return}
    core.edit(&f.world.lamps,gold).range=50

    hall_entity:=section_entity(&f,1)
    section_request(&f.requests,hall_entity,.Unloaded)
    section_frame(&f)
    reference:=section_entity(&f,VAULT_ID)
    testing.expect(t,row_has(&f.world.dormants,reference),"the vault holds what changed in it: its reference stays")
    testing.expect(t,row_has(&f.world.dormants,gold),"the gold sleeps")
    parent,_:=core.get(&f.world.parents,gold)
    testing.expect_value(t,parent.entity,reference)
    testing.expect_value(t,section_ids(&f,id_in(VAULT_ID,31)),0)
    testing.expect_value(t,section_ids(&f,id_in(1,20)),0)

    section_request(&f.requests,hall_entity,.Active)
    for _ in 0..<4 {section_frame(&f)}
    gold=section_entity(&f,id_in(VAULT_ID,30))
    testing.expect_value(t,section_ids(&f,id_in(VAULT_ID,30)),1)
    value,_:=core.get(&f.world.lamps,gold)
    testing.expect_value(t,value.range,50)
    testing.expect_value(t,section_ids(&f,id_in(VAULT_ID,31)),1)
    testing.expect_value(t,core.raw_count(core.raw(&f.world.dormants)),0)
}

@(private="file") SECTION_FIELD_ROOT :: base.Asset_Id{0x6b,1}
@(private="file") SECTION_FIELD :: base.Asset_Id{0x6b,2}

// A field streamed 10 m along x whose ground draws a far form of its own: it
// hangs from a shelf that goes when the field unloads, and holds a patch.
// Loaded and off, the ground stays on while the rest is held; dropped, it
// stays on with its patch, from the reference, where it was, and the rest
// goes; loaded again, it is the ground of the field, under the new shelf,
// and nothing is there twice.
@(test)
what_draws_a_far_form_of_its_own_stays_on_while_its_section_is_not_loaded :: proc(t:^testing.T) {
    f:Section_Fixture
    if !section_fixture_open(t,&f,"far") {return}
    defer section_fixture_close(&f)
    at :: proc(x,y:f32) -> core.Transform {return {position={x,y,0},rotation=1,scale={1,1,1}}}
    root:asset.Scene;asset.scene_init(&root,&f.types,SECTION_FIELD_ROOT)
    asset.scene_entity_add(&root,1,0,"Field")
    pose:=at(10,0)
    asset.scene_set(&root,1,"Transform",&pose)
    asset.scene_set(&root,1,"Scene_Reference",&Scene_Reference{scene=SECTION_FIELD,rule=.Spatial,extents={20,20,20}})
    section_save(t,&f,&root,"root.scene")
    field:asset.Scene;asset.scene_init(&field,&f.types,SECTION_FIELD)
    Thing :: struct {id,parent:base.Entity_Id,name:string,x:f32}
    for thing in ([]Thing{{1,0,"Shelf",5},{2,1,"Ground",1},{3,2,"Patch",1},{4,0,"Lamp",2}}) {
        asset.scene_entity_add(&field,thing.id,thing.parent,thing.name)
        local:=at(thing.x,0)
        asset.scene_set(&field,thing.id,"Transform",&local)
    }
    asset.scene_set(&field,2,"Section_Test_Ground",&Section_Test_Ground{3})
    asset.scene_set(&field,4,"Section_Test_Lamp",&Section_Test_Lamp{1})
    section_save(t,&f,&field,"field.scene")
    w:=section_ref(&f)
    if _,error:=load(w,&f.app,"root.scene");!testing.expect_value(t,error,Error.None) {return}
    reference_entity:=section_entity(&f,1)

    // The edited reference no longer names the ground this far load read.
    job,err:=far_load_begin(&f.app,w,reference_entity)
    if !testing.expect(t,err==.None && job!=nil) {return}
    f.loads.far[0]={job,reference_entity}
    core.edit(&f.world.references,reference_entity).scene={}
    section_stream(&f.requests,reference_entity,.Unloaded)
    section_frame(&f)
    testing.expect_value(t,section_ids(&f,id_in(1,2)),0)
    testing.expect(t,f.loads.far[0].job==nil)
    core.edit(&f.world.references,reference_entity).scene=SECTION_FIELD

    section_stream(&f.requests,reference_entity,.Loaded)
    section_frame(&f)
    section_frame(&f)
    ground,patch,lamp:=section_entity(&f,id_in(1,2)),section_entity(&f,id_in(1,3)),section_entity(&f,id_in(1,4))
    shelf:=section_entity(&f,id_in(1,1))
    testing.expect(t,core.alive(&f.world.entities,ground) && core.alive(&f.world.entities,patch),"it loaded")
    testing.expect(t,row_has(&f.world.held,lamp) && row_has(&f.world.held,shelf),"loaded and off, what it loaded is held")
    testing.expect(t,!row_has(&f.world.held,ground) && !row_has(&f.world.disabled,ground),"but not its ground")

    // Dropped: the ground stays on, with its patch, from the reference, where it was.
    section_stream(&f.requests,reference_entity,.Unloaded)
    section_frame(&f)
    reference,_:=core.get(&f.world.references,reference_entity)
    testing.expect(t,reference.loaded=={},"it dropped")
    testing.expect(t,!core.alive(&f.world.entities,lamp) && !core.alive(&f.world.entities,shelf),"what did not change goes")
    testing.expect(t,core.alive(&f.world.entities,ground) && core.alive(&f.world.entities,patch),"the ground stays, with what hangs from it")
    testing.expect(t,row_has(&f.world.kept,ground) && !row_has(&f.world.dormants,ground) && !row_has(&f.world.disabled,ground) && !core.entity_off(&f.world.entities,ground),"on")
    above,_:=core.get(&f.world.parents,ground)
    testing.expect_value(t,above.entity,reference_entity)
    local,_:=core.get(&f.world.transforms,ground)
    testing.expect_value(t,local.position,[3]f32{6,0,0})
    below,_:=core.get(&f.world.parents,patch)
    testing.expect_value(t,below.entity,ground)
    height,_:=core.get(&f.world.grounds,ground)
    testing.expect_value(t,height.height,f32(3))

    // Loaded again and on: the ground is the field's again, under the new shelf.
    section_stream(&f.requests,reference_entity,.Active)
    section_frame(&f)
    section_frame(&f)
    reference,_=core.get(&f.world.references,reference_entity)
    testing.expect(t,reference.loaded==SECTION_FIELD,"it loaded")
    testing.expect_value(t,section_entity(&f,id_in(1,2)),ground)
    testing.expect_value(t,section_entity(&f,id_in(1,3)),patch)
    for id in 1..=4 {testing.expectf(t,section_ids(&f,id_in(1,base.Entity_Id(id)))==1,"entity %d is there once",id)}
    testing.expect_value(t,core.raw_count(core.raw(&f.world.grounds)),1)
    testing.expect(t,!row_has(&f.world.kept,ground) && !core.entity_off(&f.world.entities,ground),"it is not kept any more, and on")
    shelf=section_entity(&f,id_in(1,1))
    above,_=core.get(&f.world.parents,ground)
    testing.expect_value(t,above.entity,shelf)
    local,_=core.get(&f.world.transforms,ground)
    testing.expect_value(t,local.position,[3]f32{1,0,0})
    below,_=core.get(&f.world.parents,patch)
    testing.expect_value(t,below.entity,ground)
    lamp=section_entity(&f,id_in(1,4))
    testing.expect(t,core.alive(&f.world.entities,lamp) && !core.entity_off(&f.world.entities,lamp))
}

// A field that never loaded shows its ground alone, kept, where it is in its
// scene; loading it, the ground is the field's, under the shelf, with the
// patch of the load under it.
@(test)
a_section_that_never_loaded_shows_what_draws_a_far_form_of_its_own :: proc(t:^testing.T) {
    f:Section_Fixture
    if !section_fixture_open(t,&f,"far_never") {return}
    defer section_fixture_close(&f)
    at :: proc(x,y:f32) -> core.Transform {return {position={x,y,0},rotation=1,scale={1,1,1}}}
    root:asset.Scene;asset.scene_init(&root,&f.types,SECTION_FIELD_ROOT)
    asset.scene_entity_add(&root,1,0,"Field")
    pose:=at(10,0)
    asset.scene_set(&root,1,"Transform",&pose)
    asset.scene_set(&root,1,"Scene_Reference",&Scene_Reference{scene=SECTION_FIELD,rule=.Spatial,extents={20,20,20}})
    section_save(t,&f,&root,"root.scene")
    field:asset.Scene;asset.scene_init(&field,&f.types,SECTION_FIELD)
    Thing :: struct {id,parent:base.Entity_Id,name:string,x:f32}
    for thing in ([]Thing{{1,0,"Shelf",5},{2,1,"Ground",1},{3,2,"Patch",1},{4,0,"Lamp",2}}) {
        asset.scene_entity_add(&field,thing.id,thing.parent,thing.name)
        local:=at(thing.x,0)
        asset.scene_set(&field,thing.id,"Transform",&local)
    }
    asset.scene_set(&field,2,"Section_Test_Ground",&Section_Test_Ground{3})
    asset.scene_set(&field,4,"Section_Test_Lamp",&Section_Test_Lamp{1})
    section_save(t,&f,&field,"field.scene")
    w:=section_ref(&f)
    if _,error:=load(w,&f.app,"root.scene");!testing.expect_value(t,error,Error.None) {return}
    reference_entity:=section_entity(&f,1)

    section_stream(&f.requests,reference_entity,.Unloaded)
    section_frame(&f)
    reference,_:=core.get(&f.world.references,reference_entity)
    testing.expect(t,reference.loaded=={} && reference.far==SECTION_FIELD,"it did not load; its far forms are of its scene")
    ground:=section_entity(&f,id_in(1,2))
    testing.expect(t,core.alive(&f.world.entities,ground) && row_has(&f.world.kept,ground) && !core.entity_off(&f.world.entities,ground),"its ground shows")
    for id in ([]base.Entity_Id{1,3,4}) {testing.expectf(t,section_ids(&f,id_in(1,id))==0,"entity %d of the field is not there",id)}
    above,_:=core.get(&f.world.parents,ground)
    testing.expect_value(t,above.entity,reference_entity)
    local,_:=core.get(&f.world.transforms,ground)
    testing.expect_value(t,local.position,[3]f32{6,0,0})
    height,_:=core.get(&f.world.grounds,ground)
    testing.expect_value(t,height.height,f32(3))
    // Another frame reads nothing again.
    section_frame(&f)
    testing.expect_value(t,core.raw_count(core.raw(&f.world.grounds)),1)

    section_stream(&f.requests,reference_entity,.Active)
    section_frame(&f)
    section_frame(&f)
    reference,_=core.get(&f.world.references,reference_entity)
    testing.expect(t,reference.loaded==SECTION_FIELD,"it loaded")
    testing.expect_value(t,section_entity(&f,id_in(1,2)),ground)
    for id in 1..=4 {testing.expectf(t,section_ids(&f,id_in(1,base.Entity_Id(id)))==1,"entity %d is there once",id)}
    testing.expect(t,!row_has(&f.world.kept,ground),"the field took it back")
    shelf,patch:=section_entity(&f,id_in(1,1)),section_entity(&f,id_in(1,3))
    above,_=core.get(&f.world.parents,ground)
    testing.expect_value(t,above.entity,shelf)
    below,_:=core.get(&f.world.parents,patch)
    testing.expect_value(t,below.entity,ground)
    local,_=core.get(&f.world.transforms,ground)
    testing.expect_value(t,local.position,[3]f32{1,0,0})

    // Loaded and off, then dropped: the ground stays on, kept, never held.
    states:=[]Section_State{.Loaded,.Unloaded,.Loaded,.Active,.Loaded,.Unloaded}
    for state in states {
        section_stream(&f.requests,reference_entity,state)
        section_frame(&f)
        section_frame(&f)
        ground=section_entity(&f,id_in(1,2))
        // Loaded and off it hangs from the shelf, which its section holds; dropped, it is on.
        testing.expectf(t,core.alive(&f.world.entities,ground) && !row_has(&f.world.held,ground),"%v: the ground is not held",state)
        if state==.Unloaded {testing.expectf(t,!core.entity_off(&f.world.entities,ground),"%v: the ground is on",state)}
        testing.expectf(t,section_ids(&f,id_in(1,2))==1,"%v: once",state)
    }
}

// An entity of a section that is not loaded, copied from the scene of the
// section by its Id in the world: it and what hangs from it, a root without
// Ids, placed where it is asked; nothing else of the scene.
@(test)
a_member_of_a_section_is_copied_from_its_scene :: proc(t:^testing.T) {
    f:Section_Fixture
    if !section_fixture_open(t,&f,"member") {return}
    defer section_fixture_close(&f)
    section_level_write(t,&f)
    w:=section_ref(&f)
    if _,error:=load(w,&f.app,"root.scene");!testing.expect_value(t,error,Error.None) {return}
    before:=core.raw_count(core.raw(&f.world.lamps))
    // Read, as the queue of spawns reads it: the copy is placed in the call.
    if job,begun:=assets_warm_begin(&f.app,{SECTION_ROOM},true);testing.expect_value(t,begun,Error.None) {
        load_step(job,true)
        load_free(job)
    }
    at:=core.Transform{position={3,4,5},rotation=1,scale={1,1,1}}
    report,error:=spawn_member(core.commands_of(w),f.app.assets,SECTION_ROOM,1,id_in(1,11),at)
    if !testing.expect_value(t,error,Error.None) {return}
    core.world_settle(w)
    testing.expect_value(t,report.entities,2)
    chest:=report.root
    pose,_:=core.get(&f.world.transforms,chest)
    testing.expect_value(t,pose.position,[3]f32{3,4,5})
    testing.expect(t,!core.has(&f.world.parents,chest) && !core.has(&f.world.ids,chest) && !core.has(&f.world.members,chest),"a root without Ids")
    lamp,_:=core.get(&f.world.lamps,chest)
    testing.expect_value(t,lamp.range,2)
    testing.expect_value(t,core.raw_count(core.raw(&f.world.lamps)),before+2)
    _,error=spawn_member(core.commands_of(w),f.app.assets,SECTION_ROOM,1,id_in(1,99),at)
    testing.expect_value(t,error,Error.Not_Found)
}

// An allocator that serves `remaining` requests of its owner and refuses the rest.
@(private="file")
Memory_Limit :: struct {owner:runtime.Allocator,remaining:int}

@(private="file")
memory_limit_proc :: proc(data:rawptr,mode:runtime.Allocator_Mode,size,alignment:int,old_memory:rawptr,old_size:int,loc:=#caller_location) -> ([]byte,runtime.Allocator_Error) {
    limit:=(^Memory_Limit)(data)
    if mode==.Alloc || mode==.Alloc_Non_Zeroed || mode==.Resize || mode==.Resize_Non_Zeroed {
        if limit.remaining<=0 {return nil,.Out_Of_Memory}
        limit.remaining-=1
    }
    return limit.owner.procedure(limit.owner.data,mode,size,alignment,old_memory,old_size,loc)
}

// A record that has no memory to look at the tables, or to list what its
// section turns on, says so and waits: the look that finds memory takes it.
@(test)
a_record_without_memory_to_look_waits_for_the_next_look :: proc(t:^testing.T) {
    f:Section_Fixture
    if !section_fixture_open(t,&f,"memory") {return}
    defer section_fixture_close(&f)
    section_level_write(t,&f)
    w:=section_ref(&f)
    if _,error:=load(w,&f.app,"root.scene");!testing.expect_value(t,error,Error.None) {return}
    room:=section_entity(&f,1)
    section_stream(&f.requests,room,.Active)
    section_frame(&f)
    section_frame(&f)
    records:=core.world_storage_of(w,Section_Records)
    record:=records_find(records,room)
    if !testing.expect(t,record!=nil && records.looks==0) {return}
    limit:=Memory_Limit{owner=context.allocator}
    Step :: enum {Look,Hold}
    for step in Step {
        done,refused:=false,false
        for served in 0..<64 {
            error:Error
            switch step {
            case .Look:
                delete(record.seen)
                record.seen=nil
                if !record.look {record.look=true;records.looks+=1}
            case .Hold:
                if !testing.expect_value(t,section_hold(w,room,true),Error.None) {return}
                core.world_settle(w)
            }
            {
                limit.remaining=served
                context.allocator={memory_limit_proc,&limit}
                error=records_look(w) if step==.Look else section_hold(w,room,false)
            }
            core.world_settle(w)
            done=error==.None
            if !done {
                testing.expect_value(t,error,Error.Out_Of_Memory)
                testing.expect(t,record.look && records.looks==1,"it still waits for a look")
            }
            if done {break}
            refused=true
        }
        testing.expectf(t,done && refused,"%v: refused without memory, and with it it goes through",step)
        testing.expect_value(t,records_look(w),Error.None)
        testing.expect(t,!record.look && records.looks==0 && len(record.seen)==len(w.info.tables))
    }
}

@(private="file") SECTION_HOUSE :: base.Asset_Id{0x6a,7}
@(private="file") SECTION_YARD :: base.Asset_Id{0x6a,8}
@(private="file") SECTION_CELLAR :: base.Asset_Id{0x6a,9}

// A prefab spawns as a copy by its one root, which says the scene it is of,
// and hangs as a section in the same world; a scene hangs as a section and
// does not spawn, whatever its roots, and the problem says what to do with it. The sections a copy holds load
// with it under the Id its reference has in the world: two copies repeat no
// Id, and a copy without Ids brings its sections without them.
@(test)
a_prefab_spawns_by_its_one_root_and_a_level_hangs_as_a_section :: proc(t:^testing.T) {
    f:Section_Fixture
    if !section_fixture_open(t,&f,"both-ways") {return}
    defer section_fixture_close(&f)
    cellar:asset.Scene;asset.scene_init(&cellar,&f.types,SECTION_CELLAR)
    cellar.doc.kind=asset.KIND_PREFAB
    asset.scene_entity_add(&cellar,1,0,"Cellar")
    asset.scene_entity_add(&cellar,2,1,"Lamp")
    asset.scene_set(&cellar,2,"Section_Test_Lamp",&Section_Test_Lamp{3})
    section_save(t,&f,&cellar,"cellar.prefab")
    lower:asset.Scene;asset.scene_init(&lower,&f.types,SECTION_ROOM)
    asset.scene_entity_add(&lower,1,0,"Lower")
    asset.scene_entity_add(&lower,2,1,"Lamp")
    asset.scene_set(&lower,2,"Section_Test_Lamp",&Section_Test_Lamp{3})
    section_save(t,&f,&lower,"lower.scene")
    yard:asset.Scene;asset.scene_init(&yard,&f.types,SECTION_YARD)
    asset.scene_entity_add(&yard,1,0,"Tree")
    asset.scene_entity_add(&yard,2,0,"Well")
    section_save(t,&f,&yard,"yard.scene")
    house:asset.Scene;asset.scene_init(&house,&f.types,SECTION_HOUSE)
    house.doc.kind=asset.KIND_PREFAB
    asset.scene_entity_add(&house,1,0,"House")
    asset.scene_entity_add(&house,2,1,"Below")
    asset.scene_set(&house,2,"Scene_Reference",&Scene_Reference{scene=SECTION_ROOM})
    asset.scene_entity_add(&house,3,1,"Outside")
    asset.scene_set(&house,3,"Scene_Reference",&Scene_Reference{scene=SECTION_YARD,rule=.Manual})
    section_save(t,&f,&house,"house.prefab")
    empty:asset.Scene;asset.scene_init(&empty,&f.types,{0x6a,10})
    section_save(t,&f,&empty,"empty.scene")
    testing.expect(t,host.assets_scan(f.app.assets))
    for id in ([]base.Asset_Id{SECTION_CELLAR,SECTION_HOUSE}) {testing.expect(t,host.assets_scene(f.app.assets,id)!=nil)}
    w:=section_ref(&f)
    s:=Spawner{core.commands_of(w),f.app.assets,f.problems}

    _,wrong:=load(w,&f.app,"cellar.prefab")
    testing.expect_value(t,wrong,Error.Invalid)
    lone:=spawn(s,"cellar.prefab")
    testing.expect(t,lone!=core.NONE && f.problems.count==0)
    testing.expect_value(t,spawn(s,"yard.scene"),core.NONE)
    testing.expect_value(t,spawn(s,"empty.scene"),core.NONE)
    if testing.expect_value(t,f.problems.count,1) {
        said:=base.text_get(f.problems.entries[0].text[:])
        testing.expectf(t,strings.contains(said,"not a prefab") && strings.contains(said,"Scene_Reference"),"it says why and what to do: %s",said)
    }
    _,cycle:=spawn_prefab(s.commands,s.assets,{prefab=SECTION_YARD})
    testing.expect_value(t,cycle,Error.Not_A_Prefab)

    first:=spawn(s,"house.prefab")
    second:=spawn(s,SECTION_HOUSE)
    ghost:=spawn(s,SECTION_HOUSE,transient=true)
    testing.expect(t,first!=core.NONE && second!=core.NONE && ghost!=core.NONE)
    core.world_settle(w)
    // A copy and a lower section in each house. The yard waits to be asked.
    testing.expect_value(t,core.count(&f.world.lamps),4)
    testing.expect_value(t,f.world.entities.alive,2+3*(3+2)+2)
    seen:=make(map[base.Entity_Id]bool,context.temp_allocator)
    ids:=core.raw(&f.world.ids)
    for row in 0..<core.raw_count(ids) {
        id:=(^core.Id)(core.raw_value(ids,type_info_of(core.Id),row)).value
        testing.expect(t,id!=0 && !seen[id],"no Id twice")
        seen[id]=true
    }
    testing.expect_value(t,len(seen),2+2*(3+2))
    placed,of_scene:=prefab_instance(w,first)
    testing.expect(t,of_scene && placed.prefab==SECTION_HOUSE && placed.stamp==0)
    testing.expect_value(t,core.count(&f.world.placed),4)
    loaded,waiting:=0,0
    for row in 0..<core.count(&f.world.references) {
        reference:=core.at(&f.world.references,row)
        if reference.scene==SECTION_ROOM && reference.loaded==SECTION_ROOM {loaded+=1}
        if reference.scene==SECTION_YARD && reference.loaded=={} && reference.rule==.Manual {waiting+=1}
        // A copy without Ids has none to ask its yard by later: it came with it.
        if reference.scene==SECTION_YARD && reference.loaded==SECTION_YARD && reference.rule==.With_Document {loaded+=1}
    }
    testing.expect(t,loaded==4 && waiting==2,"the sections of each copy")
    // No document holds the root of a copy as an instance: nothing would bring it up to date.
    captured:asset.Scene
    _,error:=capture(w,&captured,&f.types,{id={0x6a,11}})
    if testing.expect_value(t,error,Error.None) {
        testing.expect_value(t,len(asset.scene_instance_roots(&captured)),0)
        asset.scene_destroy(&captured)
    }
}

@(test)
a_section_hold_follows_the_corrected_body_in_the_fixed_loop :: proc(t:^testing.T) {
    f:Section_Fixture
    if !section_fixture_open(t,&f,"correction") {return}
    defer section_fixture_close(&f)
    w:=f.world
    room,body,seat,dormant:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    core.add(&w.references,room,{scene=SECTION_ROOM,extents={2,2,2},rule=.Manual})
    core.add(&w.worlds,room,core.World_Transform{transform={rotation=1,scale=1}})
    core.add(&w.worlds,body,core.World_Transform{transform={rotation=1,scale=1}})
    core.add(&w.transforms,body,core.TRANSFORM_IDENTITY)
    core.add(&w.seats,seat,{body=body})
    core.add(&w.disabled,dormant,{})
    core.add(&w.held,dormant,{})
    core.world_settle(section_ref(&f))
    opening :: proc(w:^Section_World) -> bool {
        w.frame={awaiting_view=true}
        scene_opening(&w.frame,core.read(&w.seats),core.read(&w.remotes),{},{},core.read(&w.references),core.read(&w.worlds))
        return w.frame.preparing
    }
    testing.expect(t,opening(w),"a frame without ticks still waits for the opening view")
    fixed:=f.info.loops[.Game][.Fixed]
    if !testing.expect(t,fixed!=nil,"a correction runs only the fixed loop") {return}
    w.time={playing=true,resimulating=true,tick=10}
    for x in ([3]f32{0,5,0}) {
        core.edit(&w.transforms,body).position.x=x
        fixed(w,nil,nil,&f.app)
        testing.expect(t,core.has(&w.held,body)==(x==0),"a corrected position applies before drawing")
        testing.expect(t,!core.entity_off(&w.entities,body))
        testing.expect(t,core.raw_row(core.raw(&w.held),dormant)>=0)
        testing.expect_value(t,w.timing.fence,core.Prediction_Fence{})
        core.time_advance(&w.time)
    }
    core.edit(&w.references,room).loaded=SECTION_ROOM
    testing.expect(t,!opening(w),"a section joining between ticks releases the opening view")
}

@(test)
a_pending_section_changes_readiness_without_joining :: proc(t:^testing.T) {
    f:Section_Fixture
    if !section_fixture_open(t,&f,"pending") {return}
    defer section_fixture_close(&f)
    w:=f.world
    room:=core.create(&w.entities)
    core.add(&w.references,room,{scene=SECTION_ROOM,rule=.Spatial,streamed=.Unloaded})
    core.world_settle(section_ref(&f))
    for state,i in ([3]Section_State{.Active,.Loaded,.Unloaded}) {
        w.time.tick=u64(10+i)
        section_stream(&f.requests,room,state)
        scene_sections(section_ref(&f),&f.app,&w.references,&f.requests,{},core.read(&w.worlds),core.read(&w.ids),nil,nil,{},{},nil,nil,f.problems)
        testing.expect_value(t,w.timing.fence.oldest,i==2?u64(12):u64(10))
    }
}

@(test)
a_target_can_resolve_between_ticks_without_a_section_join :: proc(t:^testing.T) {
    f:Section_Fixture
    if !section_fixture_open(t,&f,"resolve") {return}
    defer section_fixture_close(&f)
    w:=f.world
    seat,body:=core.create(&w.entities),core.create(&w.entities)
    core.add(&w.links,seat,{})
    append(&w.unresolved.items,Unresolved_Reference{seat,base.name_hash("Section_Test_Link"),0,40})
    core.add(&w.ids,body,{40})
    core.world_settle(section_ref(&f))
    w.time.tick=12
    section_frame(&f)
    testing.expect_value(t,core.at(&w.links,0).target,body)
    testing.expect_value(t,w.timing.fence.oldest,u64(12))
    w.time.tick=13
    section_frame(&f)
    testing.expect_value(t,w.timing.fence.oldest,u64(12))
}
