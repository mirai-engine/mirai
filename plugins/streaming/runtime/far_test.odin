package streaming

import "core:fmt"
import "core:log"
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

// The far forms as every frame made them before streaming_far followed what
// changed: each frame goes through every reference and every proxy and, for
// each, through every scene. Kept as what streaming_far is compared with on
// the same worlds, and to count what it looked at (visits).
@(private="file")
Far_Scan :: struct {
    scenes:[dynamic]Far_Scan_Mesh,
    revision:u64,
    shown:map[core.Entity]core.Entity,
    visits:int, // rows and scenes looked at
}

@(private="file")
Far_Scan_Mesh :: struct {
    warm:^scene.Load_Job,
    scene,mesh:base.Asset_Id,
    key:u64,
    missing:bool,
}

@(private="file")
far_scan_free :: proc(scan:^Far_Scan) {
    for s in scan.scenes {scene.load_free(s.warm)}
    delete(scan.scenes)
    delete(scan.shown)
    scan^={}
}

@(private="file")
far_scan_mesh :: proc(scan:^Far_Scan,a:^host.Assets,id:base.Asset_Id) -> base.Asset_Id {
    for s in scan.scenes {
        scan.visits+=1
        if s.scene==id && s.warm==nil && s.mesh!={} && host.assets_loaded(a,s.mesh) {return s.mesh}
    }
    return {}
}

@(private="file")
far_scan :: proc(
    world:core.World_Ref,app:^host.App,references:^core.Table(scene.Scene_Reference,.Read),views:core.Ref(scene.Section_Views),
    transforms:^core.Table(core.Transform),parents:^core.Table(core.Parent,.Read),proxies:^core.Table(scene.Section_Proxy,.Read),renderers:^core.Table(render.Mesh_Renderer,.Read),
    scan:^Far_Scan,stays:^scene.Section_Stays,
) {
    a:=app.assets
    added:=false
    for row in 0..<core.count(references) {
        id:=core.at(references,row).scene
        known:=id=={}
        for s in scan.scenes {
            scan.visits+=1
            known||=s.scene==id
        }
        if !known {
            append(&scan.scenes,Far_Scan_Mesh{scene=id})
            added=true
        }
    }
    if added || a.registry.revision!=scan.revision {
        scan.revision=a.registry.revision
        for &s in scan.scenes {
            id:=asset.far_mesh_id(s.scene)
            if !a.indexed {
                s.key=asset.far_key(&a.registry,s.scene)
                id=asset.far_cache_id(s.key)
            }
            if _,found:=asset.registry_find(&a.registry,id);found {s.mesh,s.missing=id,false}
        }
    }
    warming:=0
    for &s in scan.scenes {
        scan.visits+=1
        if s.warm==nil {continue}
        if !scene.load_step(s.warm) {
            warming+=1
            continue
        }
        scene.load_free(s.warm)
        s.warm=nil
        s.missing=!host.assets_loaded(a,s.mesh)
    }
    for pass in 0..<2 {
        for row in 0..<core.count(references) {
            reference:=core.at(references,row)
            if (reference.loaded!={})!=(pass==0) {continue}
            for &s in scan.scenes {
                scan.visits+=1
                if s.scene!=reference.scene || s.mesh=={} || s.missing || s.warm==nil && host.assets_loaded(a,s.mesh) {continue}
                if pass==0 {scene.section_stay(stays,core.entity_at(references,row))}
                if s.warm!=nil || warming>=FAR_WARMS {break}
                job,error:=scene.assets_warm_begin(app,{s.mesh})
                s.warm,s.missing=job,error!=.None
                if job!=nil {warming+=1}
                break
            }
        }
    }
    clear(&scan.shown)
    for row in 0..<core.count(proxies) {
        e:=core.entity_at(proxies,row)
        r:=core.at(proxies,row).reference
        reference,found:=core.get(references,r)
        mesh:=far_scan_mesh(scan,a,reference.scene) if found else {}
        renderer,_:=core.get(renderers,e)
        above,_:=core.get(parents,r)
        below,_:=core.get(parents,e)
        if !found || renderer.mesh!=mesh && (mesh!={} || !host.assets_loaded(a,renderer.mesh)) || above.entity!=below.entity || r in scan.shown || !far_shows(views.ptr,r,reference) {
            core.destroy(core.world_entities(world),e)
            continue
        }
        scan.shown[r]=e
    }
    c:=core.commands_of(world)
    for row in 0..<core.count(references) {
        e:=core.entity_at(references,row)
        reference:=core.at(references,row)
        mesh:=far_scan_mesh(scan,a,reference.scene)
        pose,posed:=core.get(transforms,e)
        if !posed {pose=core.TRANSFORM_IDENTITY}
        if proxy,has:=scan.shown[e];has {
            if now:=core.edit(transforms,proxy);now!=nil {now^=pose}
            continue
        }
        if mesh=={} || !far_shows(views.ptr,e,reference) {continue}
        proxy:=core.commands_create(c)
        above,_:=core.get(parents,e)
        if above.entity!=core.NONE {core.commands_add(c,proxy,core.Parent{above.entity,above.order})}
        core.commands_add(c,proxy,pose)
        core.commands_add(c,proxy,render.Mesh_Renderer{mesh=mesh,shape=.None,shadows=true})
        core.commands_add(c,proxy,scene.Section_Proxy{e})
    }
}

// A world of sections and what makes their far forms: streaming_far, or far_scan.
@(private="file")
Far_Bed :: struct {
    assets:host.Assets,
    info:core.World_Info,
    app:host.App,
    w:^Far_World,
    world:core.World_Ref,
    views:scene.Section_Views,
    stays:scene.Section_Stays,
    problems:core.Problems,
    far:Streaming_Far,
    shown:Streaming_Far_Shown,
    scan:Far_Scan,
    scans:bool, // far_scan makes its far forms
    sections:[dynamic]core.Entity,
    holders:[2]core.Entity,
    reads:[dynamic]base.Asset_Id, // the scenes in the order their far meshes began to be read
}

// nil when it cannot be made.
@(private="file")
far_bed_make :: proc(t:^testing.T,folder:string,scans:bool) -> ^Far_Bed {
    bed:=new(Far_Bed)
    bed.scans=scans
    ok:=testing.expect(t,host.assets_init(&bed.assets,{root=folder,capacity=16}))
    if ok {
        if bed.info,ok=test_info(t,Far_World);!ok {host.assets_destroy(&bed.assets)}
    }
    if !ok {
        free(bed)
        return nil
    }
    bed.app=host.App{info=&bed.info,assets=&bed.assets,allocator=context.allocator}
    testing.expect(t,jobs.system_init(&bed.app.jobs,{threads=2}))
    bed.w=cast(^Far_World)host.app_world_create(&bed.app)
    bed.world=host.app_world_ref(&bed.app,bed.w)
    for &holder in bed.holders {holder=core.create(&bed.w.entities)}
    core.world_settle(bed.world)
    return bed
}

@(private="file")
far_bed_destroy :: proc(bed:^Far_Bed) {
    if bed==nil {return}
    streaming_far_free(&bed.far)
    streaming_far_shown_free(&bed.shown)
    far_scan_free(&bed.scan)
    host.app_world_free(&bed.app,bed.w)
    host.app_assets_releases_stop(&bed.app)
    jobs.system_destroy(&bed.app.jobs)
    delete(bed.app.worlds)
    host.assets_marks_free(&bed.app.asset_marks)
    host.app_content_destroy(&bed.app)
    test_info_destroy(&bed.info)
    host.assets_destroy(&bed.assets)
    delete(bed.views.items)
    delete(bed.stays.queue.items)
    delete(bed.sections)
    delete(bed.reads)
    free(bed)
}

// A frame of the far forms; the stays it asks for are those of this frame.
@(private="file")
far_bed_frame :: proc(bed:^Far_Bed) {
    w:=bed.w
    bed.app.stats.frames+=1
    clear(&bed.stays.queue.items)
    if bed.scans {
        far_scan(bed.world,&bed.app,core.read(&w.references),core.ref(&bed.views),&w.transforms,core.read(&w.parents),core.read(&w.proxies),core.read(&w.renderers),&bed.scan,&bed.stays)
    } else {
        streaming_far(bed.world,&bed.app,core.read(&w.references),core.ref(&bed.views),&w.transforms,core.read(&w.parents),core.read(&w.proxies),core.read(&w.renderers),&bed.far,&bed.shown,&bed.stays,&bed.problems)
    }
    core.world_settle(bed.world)
}

// Notes the far meshes being read and, with wait, lets their jobs end; whether any is.
@(private="file")
far_bed_reads :: proc(bed:^Far_Bed,wait:bool) -> (busy:bool) {
    note :: proc(bed:^Far_Bed,id:base.Asset_Id,warm:^scene.Load_Job,wait:bool) -> bool {
        if warm==nil {return false}
        if !slice.contains(bed.reads[:],id) {append(&bed.reads,id)}
        if wait {jobs.wait(&bed.app.jobs,jobs.OWNER,&warm.counter)}
        return true
    }
    if bed.scans {
        for s in bed.scan.scenes {busy|=note(bed,s.scene,s.warm,wait)}
    } else {
        for s in bed.far.scenes {busy|=note(bed,s.scene,s.warm,wait)}
    }
    return
}

// Frames until no far mesh is being read, their jobs ending between frames.
@(private="file")
far_bed_drain :: proc(t:^testing.T,bed:^Far_Bed) {
    idle:=0
    for _ in 0..<64 {
        busy:=far_bed_reads(bed,true)
        far_bed_frame(bed)
        idle=busy || far_bed_reads(bed,false)?0:idle+1
        if idle>=2 {return}
    }
    testing.expect(t,false,"the far meshes never ended being read")
}

FAR_BED_SECTIONS :: 8

// What a section shows of its far form after a frame.
@(private="file")
Far_State :: struct {
    proxies:int,
    mesh:base.Asset_Id,
    pose:core.Transform,
    holder:core.Entity,
    stays:bool,
}

@(private="file")
far_bed_state :: proc(bed:^Far_Bed) -> (states:[FAR_BED_SECTIONS]Far_State,orphans:int) {
    w:=bed.w
    for row in 0..<core.count(&w.proxies) {
        e:=core.entity_at(&w.proxies,row)
        at,found:=slice.linear_search(bed.sections[:],core.at(&w.proxies,row).reference)
        if !found {
            orphans+=1
            continue
        }
        renderer,_:=core.get(&w.renderers,e)
        pose,_:=core.get(&w.transforms,e)
        parent,_:=core.get(&w.parents,e)
        states[at].proxies+=1
        states[at].mesh,states[at].pose,states[at].holder=renderer.mesh,pose,parent.entity
    }
    for e in bed.stays.queue.items {
        if at,found:=slice.linear_search(bed.sections[:],e);found {states[at].stays=true}
    }
    return
}

@(private="file")
Far_Op :: enum {Frame,Add,Remove,Scene,State,Move,Hang,View,Unview,Off,On,Take,Twin,Collect}

@(private="file")
Far_Step :: struct {
    op:Far_Op,
    section:int, // which of the sections added, in the order they were
    id:int,      // Add, Scene: which of FAR_SCENES; Hang: which holder, -1 for none
    loaded:bool, // Add, State: what hangs from it is there
    state:scene.Section_State, // Add, State, View
    x:f32,       // Add, Move
    more:bool,   // the next step comes before the frame
}

FAR_MESHED :: 6
// Scenes for the sections; the last has no far mesh.
FAR_SCENES :: [FAR_MESHED+1]base.Asset_Id{{0xfa,1},{0xfa,2},{0xfa,3},{0xfa,4},{0xfa,5},{0xfa,6},{0xfa,7}}

@(private="file")
far_bed_apply :: proc(bed:^Far_Bed,step:Far_Step) {
    w:=bed.w
    scenes:=FAR_SCENES
    e:=step.section<len(bed.sections)?bed.sections[step.section]:core.NONE
    switch step.op {
    case .Frame:
    case .Add:
        e=core.create(&w.entities)
        id:=scenes[step.id]
        core.add(&w.references,e,scene.Scene_Reference{scene=id,rule=.Manual,state=step.state,loaded=step.loaded?id:{}})
        core.add(&w.transforms,e,core.Transform{{step.x,0,0},1,{1,1,1}})
        append(&bed.sections,e)
    case .Remove:
        core.destroy(&w.entities,e)
    case .Scene:
        core.edit(&w.references,e).scene=scenes[step.id]
    case .State:
        r:=core.edit(&w.references,e)
        r.state=step.state
        r.loaded=step.loaded?r.scene:{}
    case .Move:
        core.edit(&w.transforms,e).position={step.x,0,0}
    case .Hang:
        if step.id<0 {core.remove(&w.parents,e)} else {core.add(&w.parents,e,core.Parent{bed.holders[step.id],0})}
    case .View:
        scene.section_view(&bed.views,e,step.state)
    case .Unview:
        scene.section_view(&bed.views,e,{},false)
    case .Off:
        core.disable(&w.references,e)
    case .On:
        core.enable(&w.references,e)
    case .Take,.Twin:
        // Its proxy goes, or gets a twin, by another hand than the one that made it.
        for row in 0..<core.count(&w.proxies) {
            if core.at(&w.proxies,row).reference!=e {continue}
            proxy:=core.entity_at(&w.proxies,row)
            if step.op==.Take {
                core.destroy(&w.entities,proxy)
                break
            }
            twin:=core.create(&w.entities)
            renderer,_:=core.get(&w.renderers,proxy)
            core.add(&w.proxies,twin,scene.Section_Proxy{e})
            core.add(&w.renderers,twin,renderer)
            core.add(&w.transforms,twin,core.TRANSFORM_IDENTITY)
            break
        }
    case .Collect:
        host.assets_collect(&bed.assets)
    }
    core.world_settle(bed.world)
}

// The far meshes of the first FAR_MESHED of FAR_SCENES, as the editor part
// makes them into the cache of a project that is not cooked.
@(private="file")
far_meshes_write :: proc(t:^testing.T,folder:string) -> bool {
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=folder,capacity=4})) {return false}
    defer host.assets_destroy(&assets)
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    scenes:=FAR_SCENES
    for id in scenes[:FAR_MESHED] {
        mesh:=asset.far_cache_id(asset.far_key(&assets.registry,id))
        vertices:=[3]asset.Vertex{{position={0,0,0}},{position={1,0,0}},{position={0,1,0}}}
        for &v in vertices {v.normal=mm.normal_pack({0,0,1})}
        indices:=[3]u32{0,1,2}
        desc:=asset.Mesh_Desc{id=mesh}
        if !testing.expect(t,asset.mesh_chains_make({vertices=vertices[:]},indices[:],false,&desc.geometry,context.temp_allocator)) {return false}
        if !testing.expect_value(t,asset.mesh_save(fmt.tprintf("%s/%x-%x.mesh",folder,mesh[0],mesh[1]),&types,desc),asset.Error.None) {return false}
    }
    return true
}

// Whatever comes, goes or changes of the sections, streaming_far leaves what
// far_scan leaves on the same world, in the frame it changes and once the far
// meshes it asks for are read, and reads them in the same order: those of
// loaded sections first, each in the order of the table. A frame in which
// nothing changed looks at no section.
@(test)
the_far_forms_followed_by_change_are_those_every_frame_made :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"streaming-far-change")
    if folder=="" || !far_meshes_write(t,folder) {return}
    Case :: struct {
        name:string,
        steps:[]Far_Step,
        shows:[]bool,  // by section, whether its far form shows in the end
        reads:[]int,   // which of FAR_SCENES, in the order their far meshes are to be read; none: whatever far_scan read
    }
    U :: scene.Section_State.Unloaded
    cases:=[]Case{
        {"sections of scenes of their own",
            {{op=.Add,id=0,state=U},{op=.Add,id=1,state=U},{op=.Add,id=2,state=U},{op=.Add,id=3,state=U},{op=.Add,id=4,state=U}},
            {true,true,true,true,true},{}},
        {"sections of one scene",
            {{op=.Add,id=0,state=U,more=true},{op=.Add,id=0,state=U,x=1,more=true},{op=.Add,id=0,state=U,x=2},{op=.Add,id=1,state=U},{op=.Add,id=0,state=U,x=3},{op=.Remove,section=1}},
            {true,false,true,true,true},{}},
        {"a section that comes, goes and names another scene",
            {{op=.Add,id=0,state=U},{op=.Add,id=1,state=U},{op=.Add,id=6,state=U},{op=.Remove,section=1},{op=.Scene,section=0,id=3},{op=.Add,id=1,state=U},{op=.Scene,section=2,id=2},{op=.Scene,section=3,id=0}},
            {true,false,true,true},{}},
        {"a section that moves and hangs elsewhere",
            {{op=.Add,id=0,state=U},{op=.Add,id=0,state=U,x=1},{op=.Move,section=0,x=5},{op=.Hang,section=0,id=0},{op=.Hang,section=1,id=1,more=true},{op=.Move,section=1,x=-3},{op=.Hang,section=0,id=1},{op=.Hang,section=0,id=-1}},
            {true,true},{}},
        {"far meshes of loaded sections are read first",
            {{op=.Add,id=0,state=U,more=true},{op=.Add,id=1,state=U,more=true},{op=.Add,id=2,state=U,loaded=true,more=true},{op=.Add,id=3,state=U,more=true},{op=.Add,id=4,state=U,loaded=true,more=true},{op=.Add,id=2,state=U}},
            {true,true,true,true,true,true},{2,4,0,1,3}},
        {"a section that loads, is asked to go and goes",
            {{op=.Add,id=0,state=U},{op=.State,section=0,loaded=true,state=.Active},{op=.State,section=0,loaded=true,state=.Loaded},{op=.State,section=0,loaded=true,state=U},{op=.State,section=0,state=U}},
            {true},{}},
        {"what the editor shows of a section",
            {{op=.Add,id=0,state=.Active,loaded=true},{op=.View,section=0,state=.Loaded},{op=.Unview,section=0},{op=.Add,id=1,state=U},{op=.View,section=1,state=.Active,more=true},{op=.State,section=1,loaded=true,state=U},{op=.View,section=0,state=U}},
            {true,false},{}},
        {"a proxy taken or doubled by another hand",
            {{op=.Add,id=0,state=U},{op=.Add,id=1,state=U},{op=.Take,section=0},{op=.Twin,section=1},{op=.Twin,section=0,more=true},{op=.Move,section=0,x=2}},
            {true,true},{}},
        {"a reference turned off and on",
            {{op=.Add,id=0,state=U},{op=.Add,id=0,state=U,x=1},{op=.Off,section=0},{op=.Move,section=1,x=4},{op=.On,section=0}},
            {true,true},{}},
        {"far meshes that were unloaded are read again",
            {{op=.Add,id=0,state=U},{op=.Add,id=0,state=U,x=1},{op=.Add,id=1,state=U,loaded=true},{op=.Collect},{op=.Add,id=2,state=U,more=true},{op=.Collect}},
            {true,true,true,true},{}},
    }
    for c in cases {
        beds:=[2]^Far_Bed{far_bed_make(t,folder,false),far_bed_make(t,folder,true)}
        defer for bed in beds {far_bed_destroy(bed)}
        if beds[0]==nil || beds[1]==nil {return}
        agree :: proc(t:^testing.T,beds:[2]^Far_Bed,name:string,step:int,when_:string) {
            by_change,strays:=far_bed_state(beds[0])
            by_scan,strays_scan:=far_bed_state(beds[1])
            testing.expectf(t,strays==strays_scan,"%s, step %d, %s: %d proxies of no section, and far_scan leaves %d",name,step,when_,strays,strays_scan)
            for state,at in by_change {
                testing.expectf(t,state==by_scan[at],"%s, step %d, %s: section %d is %v, and far_scan leaves %v",name,step,when_,at,state,by_scan[at])
            }
        }
        for step,at in c.steps {
            for bed in beds {far_bed_apply(bed,step)}
            if step.more {continue}
            for bed in beds {
                far_bed_frame(bed)
                far_bed_reads(bed,false)
            }
            agree(t,beds,c.name,at,"in its frame")
            for bed in beds {far_bed_drain(t,bed)}
            agree(t,beds,c.name,at,"once read")
        }
        states,_:=far_bed_state(beds[0])
        for shows,at in c.shows {
            testing.expectf(t,states[at].proxies==(shows?1:0),"%s: section %d ends with %d proxies",c.name,at,states[at].proxies)
        }
        scenes:=FAR_SCENES
        testing.expectf(t,slice.equal(beds[0].reads[:],beds[1].reads[:]),"%s: far meshes read in the order %v, and far_scan reads %v",c.name,beds[0].reads,beds[1].reads)
        for id,at in c.reads {
            testing.expectf(t,at<len(beds[0].reads) && beds[0].reads[at]==scenes[id],"%s: far mesh %d read is not that of scene %d",c.name,at,id)
        }
        testing.expectf(t,beds[0].problems.count==0,"%s: %d problems",c.name,beds[0].problems.count)
        looked:=beds[0].shown.looked
        for _ in 0..<3 {far_bed_frame(beds[0])}
        testing.expectf(t,beds[0].shown.looked==looked,"%s: frames in which nothing changed looked at %d sections",c.name,beds[0].shown.looked-looked)
    }
}

// What changes of one section looks at that section, and a far mesh that is
// read at the references of its scene: never at the others.
@(test)
a_change_looks_only_at_the_sections_it_reaches :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"streaming-far-reach")
    if folder=="" || !far_meshes_write(t,folder) {return}
    bed:=far_bed_make(t,folder,false)
    if bed==nil {return}
    defer far_bed_destroy(bed)
    U :: scene.Section_State.Unloaded
    // Three sections of one scene among five of their own.
    for id,at in ([]int{1,0,2,0,3,0,4,5}) {far_bed_apply(bed,{op=.Add,id=id,state=U,x=f32(at)})}
    far_bed_drain(t,bed)
    looked :: proc(bed:^Far_Bed,step:Far_Step) -> int {
        far_bed_apply(bed,step)
        before:=bed.shown.looked
        far_bed_frame(bed)
        return bed.shown.looked-before
    }
    testing.expect_value(t,looked(bed,{op=.Frame}),0)
    testing.expect_value(t,looked(bed,{op=.Move,section=3,x=40}),1)
    states,_:=far_bed_state(bed)
    testing.expect_value(t,states[3].pose.position,[3]f32{40,0,0})
    // The proxy it moved is looked at once more, and then nothing.
    testing.expect(t,looked(bed,{op=.Frame})<=1)
    testing.expect_value(t,looked(bed,{op=.Frame}),0)
    testing.expect_value(t,looked(bed,{op=.Hang,section=6,id=0}),1)
    far_bed_drain(t,bed)
    testing.expect_value(t,looked(bed,{op=.State,section=0,loaded=true,state=.Active}),1)
    far_bed_drain(t,bed)
    // The far mesh of one scene is unloaded: its three sections are looked at, and the table
    // twice, loaded sections first, for the far mesh to read again.
    scenes:=FAR_SCENES
    host.assets_collect(&bed.assets)
    for id in scenes[1:FAR_MESHED] {host.assets_mesh(&bed.assets,asset.far_cache_id(asset.far_key(&bed.assets.registry,id)))}
    before:=bed.shown.looked
    far_bed_frame(bed)
    testing.expect_value(t,bed.shown.looked-before,3+2*8)
    states,_=far_bed_state(bed)
    testing.expect(t,states[1].proxies==0 && states[3].proxies==0 && states[5].proxies==0 && states[2].proxies==1,"the sections whose far mesh was unloaded show none, and the others theirs")
    far_bed_drain(t,bed)
    states,_=far_bed_state(bed)
    testing.expect(t,states[1].proxies==1 && states[3].proxies==1 && states[5].proxies==1,"read again, it shows")
    testing.expect_value(t,bed.problems.count,0)
}

// Only streaming reads a far mesh. One another hand read while it waited to
// be read (a Mesh_Renderer that names it, a load) is not read again: it shows
// in the frame streaming comes to it, with a problem that names the section.
@(test)
a_far_mesh_read_outside_streaming_shows_with_a_problem :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"streaming-far-hand")
    if folder=="" || !far_meshes_write(t,folder) {return}
    bed:=far_bed_make(t,folder,false)
    if bed==nil {return}
    defer far_bed_destroy(bed)
    scenes:=FAR_SCENES
    // Jobs read the far meshes of the first two, and the third waits for one of them to end.
    for id in 0..<3 {far_bed_apply(bed,{op=.Add,id=id,state=.Unloaded,x=f32(id),more=true})}
    far_bed_frame(bed)
    mesh:=asset.far_cache_id(asset.far_key(&bed.assets.registry,scenes[2]))
    testing.expect(t,bed.far.scenes[2].waiting && host.assets_mesh(&bed.assets,mesh)!=nil && host.assets_loaded(&bed.assets,mesh))
    far_bed_frame(bed)
    states,_:=far_bed_state(bed)
    testing.expect(t,states[2].proxies==1 && states[2].mesh==mesh,"it shows in that frame")
    testing.expect(t,bed.far.scenes[2].warm==nil,"no job reads what is loaded")
    testing.expect_value(t,bed.problems.count,1)
    far_bed_drain(t,bed)
    states,_=far_bed_state(bed)
    testing.expect(t,states[0].proxies==1 && states[1].proxies==1 && states[2].proxies==1 && bed.problems.count==1,"told once, and the others show as they are read")
}

// The stays of a frame (scene.Section_Stays) are loaded sections whose far
// mesh is to read: never more than the loaded ones, which the streaming
// distances bound, and fewer as the far meshes are read, FAR_WARMS at a time.
// scene.scene_sections looks through them for each loaded section: what that
// costs among ten thousand sections, by how many are loaded and stay.
@(test)
the_stays_of_a_frame_are_loaded_sections_and_cost_little :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"streaming-far-stays")
    if folder=="" || !far_meshes_write(t,folder) {return}
    {
        bed:=far_bed_make(t,folder,false)
        if bed==nil {return}
        defer far_bed_destroy(bed)
        for id,at in ([]int{0,1,2,3,4,5,6,0}) {far_bed_apply(bed,{op=.Add,id=id,state=.Active,loaded=at%2==0,x=f32(at),more=true})}
        far_bed_frame(bed)
        states,_:=far_bed_state(bed)
        // The last scene has no far mesh: its section stays for none.
        for state,at in states {testing.expectf(t,state.stays==(at%2==0 && at!=6),"section %d: stays %v",at,state.stays)}
        far_bed_drain(t,bed)
        testing.expect_value(t,len(bed.stays.queue.items),0)
    }
    COUNT :: 10000
    ROUNDS :: 5
    for loaded in ([]int{0,16,100,1000}) {
        bed:=far_bed_make(t,folder,false)
        if bed==nil {return}
        defer far_bed_destroy(bed)
        w:=bed.w
        for at in 0..<COUNT {
            e:=core.create(&w.entities)
            id:=base.Asset_Id{0xbe,u64(at+1)}
            // Loaded and on, or not loaded with its far forms looked for.
            core.add(&w.references,e,scene.Scene_Reference{scene=id,rule=.Manual,state=at<loaded?.Active:.Unloaded,loaded=at<loaded?id:{},far=at<loaded?{}:id})
            append(&bed.sections,e)
        }
        core.world_settle(bed.world)
        loads:scene.Section_Loads
        defer scene.section_loads_free(&loads)
        requests:scene.Section_Requests
        loading:scene.Section_Loading
        best:[2]time.Duration
        for stay,which in ([]bool{false,true}) {
            for round in 0..<ROUNDS {
                if stay {for e in bed.sections[:loaded] {scene.section_stay(&bed.stays,e)}}
                start:=time.tick_now()
                scene.scene_sections(bed.world,&bed.app,&w.references,&requests,{},core.read(&w.worlds),core.read(&w.ids),&loads,&loading,{},{},nil,&bed.stays,&bed.problems)
                took:=time.tick_since(start)
                if round==0 || took<best[which] {best[which]=took}
                core.world_settle(bed.world)
            }
        }
        kept:=0
        for e in bed.sections[:loaded] {
            reference,_:=core.get(&w.references,e)
            kept+=int(reference.loaded!={})
        }
        testing.expect_value(t,kept,loaded)
        testing.expect_value(t,bed.problems.count,0)
        log.infof("scene_sections, %d sections of which %d loaded: %.1f us a frame with no stays, %.1f us with %d",
            COUNT,loaded,time.duration_microseconds(best[0]),time.duration_microseconds(best[1]),loaded)
        free_all(context.temp_allocator)
    }
}

// The memory ends at each request in turn while the sections are first
// followed: a section it could not follow shows no far form, with a problem,
// until it changes, and then it shows as the others.
@(test)
a_section_without_memory_to_follow_it_shows_once_it_changes :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"streaming-far-memory")
    if folder=="" || !far_meshes_write(t,folder) {return}
    owner:=context.allocator
    limit:=Memory_Limit{owner=owner}
    followed,refused:=false,false
    for served in 0..<32 {
        if followed {break}
        bed:=far_bed_make(t,folder,false)
        if bed==nil {return}
        defer far_bed_destroy(bed)
        for id,at in ([]int{0,1,0}) {far_bed_apply(bed,{op=.Add,id=id,state=.Unloaded,x=f32(at)})}
        limit.remaining=served
        context.allocator={memory_limit_proc,&limit}
        far_bed_frame(bed)
        context.allocator=owner
        followed=limit.remaining>0
        limit.remaining=max(int)
        refused||=bed.problems.count>0
        far_bed_drain(t,bed)
        for at in 0..<3 {far_bed_apply(bed,{op=.State,section=at,state=.Loaded,more=true})}
        far_bed_drain(t,bed)
        states,_:=far_bed_state(bed)
        for at in 0..<3 {testing.expectf(t,states[at].proxies==1,"with %d requests served, section %d ends with %d proxies",served,at,states[at].proxies)}
    }
    testing.expect(t,followed && refused,"left with a problem without memory, and followed with it")
}

// Measurements of the scan every frame made: mirai test <package> far_test.odin -define:MIRAI_BENCH=true
FAR_BENCH :: #config(MIRAI_BENCH,false)

// What a frame costs with many sections, of one scene and of scenes of their
// own, when nothing changed and when one section did: far_scan goes through
// every reference and, for each, every scene, and streaming_far looks at
// what changed. The scan of ten thousand scenes takes seconds: only measured
// with MIRAI_BENCH.
@(test)
the_far_forms_of_many_sections_cost_what_changed :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"streaming-far-many")
    if folder=="" {return}
    ROUNDS :: 3
    for count in ([]int{1000,10000}) {
        for unique in ([]bool{false,true}) {
            scenes:=unique?count:1
            visits,changed:[2]int
            best,best_changed:[2]time.Duration
            measured:[2]bool
            for scans,which in ([]bool{false,true}) {
                if scans && scenes>1000 && !FAR_BENCH {continue}
                measured[which]=true
                bed:=far_bed_make(t,folder,scans)
                if bed==nil {return}
                defer far_bed_destroy(bed)
                w:=bed.w
                for at in 0..<count {
                    e:=core.create(&w.entities)
                    core.add(&w.references,e,scene.Scene_Reference{scene={0xbe,u64(unique?at+1:1)},rule=.Manual,state=.Unloaded})
                    core.add(&w.transforms,e,core.Transform{{f32(at),0,0},1,{1,1,1}})
                    append(&bed.sections,e)
                }
                core.world_settle(bed.world)
                far_bed_frame(bed)
                far_bed_frame(bed)
                looked :: proc(bed:^Far_Bed) -> int {return bed.scans?bed.scan.visits:bed.shown.looked}
                for round in 0..<ROUNDS {
                    before,start:=looked(bed),time.tick_now()
                    far_bed_frame(bed)
                    took:=time.tick_since(start)
                    visits[which]=looked(bed)-before
                    if round==0 || took<best[which] {best[which]=took}
                    // One section is asked to load, and to go again.
                    asked:=core.edit(&w.references,bed.sections[count/2])
                    asked.state=asked.state==.Unloaded?.Active:.Unloaded
                    core.world_settle(bed.world)
                    before,start=looked(bed),time.tick_now()
                    far_bed_frame(bed)
                    took=time.tick_since(start)
                    changed[which]=looked(bed)-before
                    if round==0 || took<best_changed[which] {best_changed[which]=took}
                }
                testing.expect_value(t,bed.problems.count,0)
                free_all(context.temp_allocator)
            }
            us :: proc(d:time.Duration) -> f64 {return time.duration_microseconds(d)}
            testing.expectf(t,visits[0]==0 && changed[0]==1,"%d references of %d scenes: a frame in which nothing changed looks at %d sections, and one in which one changed at %d",count,scenes,visits[0],changed[0])
            if measured[1] {
                testing.expectf(t,visits[1]>=count*scenes,"%d references of %d scenes: far_scan looked at %d rows and scenes",count,scenes,visits[1])
                log.infof("far forms, %d references of %d scenes: every frame %d visits in %.1f us; by change %d visits in %.1f us, and %d in %.1f us when one section changed (%d in %.1f us before)",
                    count,scenes,visits[1],us(best[1]),visits[0],us(best[0]),changed[0],us(best_changed[0]),changed[1],us(best_changed[1]))
            } else {
                log.infof("far forms, %d references of %d scenes: by change %d visits in %.1f us, and %d in %.1f us when one section changed; every frame at least %d visits (measured with MIRAI_BENCH)",
                    count,scenes,visits[0],us(best[0]),changed[0],us(best_changed[0]),3*count*scenes)
            }
        }
    }
}
