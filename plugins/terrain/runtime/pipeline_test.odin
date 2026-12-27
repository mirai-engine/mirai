package terrain

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:testing"
import "core:time"
import "mirai:asset"
import "mirai:core"
import phys "plugins:physics/runtime"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/jobs"
import mm "mirai:std/math"

// One call of terrain_update in a phase, and the physics that follows it.
@(private="file")
pipeline_tick :: proc(w:^Terrain_Test_World,resident:^Terrain_Resident,app:^host.App,settings:=Terrain_Settings{},view:=core.View{},phase:=core.Phase.Fixed,playing:=false,tick:=u64(0)) {
    if w.settings=={} {w.settings={bodies=256,shapes=256,contacts=64,joints=1,characters=1,hulls=1,meshes=256,heightfields=256}}
    if view.size.x>0 && view.size.y>0 {source_place(w,view.position)}
    test_step(&w.terrain,core.commands_of(test_world_ref(&w.w)),resident,app,&w.problems,settings,{playing=playing,dt=playing?1.0/60:0,tick=tick},{phase=phase},view,meshes=&w.collision_meshes)
    test_world_settle(&w.w)
    terrain_test_physics(w,app)
    test_world_settle(&w.w)
}

// Ticks, each once the jobs of the one before ended, until what the terrain
// wants is built: the first shows its roots and the ground near bodies, the
// others what comes from the jobs.
@(private="file")
pipeline_settle :: proc(w:^Terrain_Test_World,resident:^Terrain_Resident,app:^host.App,settings:=Terrain_Settings{},view:=core.View{},ticks:=192) {
    for _ in 0..<ticks {
        work_wait(&w.data)
        pipeline_tick(w,resident,app,settings,view)
        idle:=!work_busy(&w.data)
        for &source in resident.sources {if len(source.pending)>0 || len(source.staged)>0 {idle=false}}
        if idle {break}
    }
}

// Ticks, each once the jobs of the one before ended, until what the terrain
// wants is built and shows, and collides: a tick that asks for the tree of a
// mesh makes its body in the next, and one that takes the last job of the ground
// starts the next ones a tick later, so two in a row have nothing left.
@(private="file")
pipeline_built :: proc(w:^Terrain_Test_World,resident:^Terrain_Resident,app:^host.App,settings:Terrain_Settings,ticks:=192) {
    still:=0
    for _ in 0..<ticks {
        work_wait(&w.data)
        trees:=w.collision_meshes.built
        pipeline_tick(w,resident,app,settings)
        idle:=!work_busy(&w.data) && w.collision_meshes.built==trees
        for &source in resident.sources {if len(source.pending)>0 || len(source.staged)>0 {idle=false}}
        still=idle?still+1:0
        if still==2 {break}
    }
}

@(private="file")
pipeline_source :: proc(t:^testing.T,root:string,kind:Source_Kind,samples:[3]int,cells:int,id:base.Asset_Id,bumpy:=false) -> string {
    source:Source;testing.expect(t,source_make(&source,kind,samples,1,cells));defer source_destroy(&source)
    if bumpy {for z in 0..<samples.z {for x in 0..<samples.x {testing.expect(t,source_set(&source,{x,0,z},pipeline_bump(x,z)))}}}
    source.revision=1
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    path:=fmt.tprintf("%s/source.terrain",root)
    testing.expect_value(t,source_save(&source,path,id,&types),asset.Error.None)
    return path
}

@(private="file")
pipeline_owner :: proc(w:^Terrain_Test_World,id:base.Asset_Id,solid:=true) -> core.Entity {
    owner:=core.create(&w.entities)
    core.add(&w.transforms,owner,core.TRANSFORM_IDENTITY)
    core.add(&w.terrains,owner,Terrain{source=id,solid=solid})
    test_world_settle(&w.w)
    return owner
}

@(private="file")
pipeline_meshes :: proc(resident:^Terrain_Resident,out:[]base.Asset_Id) {
    for chunk,i in test_rows(&resident.sources[0].chunks)[:resident.sources[0].quad.first[1]] {if i<len(out) {out[i]=chunk.mesh}}
}

// The ground of a Heightfield takes an edit in the tick of the edit, whatever
// the threads: the call reads its samples again. What shows it comes from a
// job no tick waits for.
@(test)
an_edit_collides_in_its_tick_whatever_the_threads_and_shows_once_rebuilt_and_stale_results_are_let_go :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{301,302}
    pipeline_source(t,root,.Heightfield,{33,1,33},8,id)
    for threads in ([2]int{0,3}) {
        counter:=Terrain_Test_Allocator{owner=runtime.heap_allocator()}
        context.allocator={terrain_test_allocator,&counter}
        assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=256}));defer host.assets_destroy(&assets)
        app:=host.App{assets=&assets,allocator=context.allocator}
        if threads>0 {testing.expect(t,jobs.system_init(&app.jobs,{threads=threads,allocator=runtime.heap_allocator()}))}
        defer if threads>0 {jobs.system_destroy(&app.jobs)}
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        resident:Terrain_Resident;defer terrain_resident_free(&resident)
        owner:=pipeline_owner(&w,id)
        pipeline_settle(&w,&resident,&app)
        testing.expect_value(t,len(w.chunks.values),16)
        testing.expect_value(t,len(w.colliders.values),16)
        // Each streams in once, with its levels: no call waits for what nothing showed.
        testing.expect_value(t,resident.stats.built,u64(16))
        before:[16]base.Asset_Id;pipeline_meshes(&resident,before[:])
        dig(&w.terrain_requests,{kind=.Raise,center={-12,0,-12},radius=0.4,amount=1},owner)
        pipeline_tick(&w,&resident,&app)
        now:[16]base.Asset_Id;pipeline_meshes(&resident,now[:])
        testing.expect(t,now==before,"the tick of the edit keeps what every chunk showed")
        hit,ok:=phys.raycast({&w.state},{-12,20,-12},{0,-1,0})
        testing.expectf(t,ok && abs(hit.point.y-1)<1e-4,"the ground has the edit in its tick (%d threads): %v",threads,hit.point)
        // The frame phase does not advance the editor simulation.
        work_wait(&w.data)
        pipeline_tick(&w,&resident,&app,phase=.Frame)
        queued:=0
        for slot in w.data.work {
            if slot.kind==.Build && slot.patient && !slot.reads {queued+=1}
        }
        testing.expect_value(t,queued,0)
        pipeline_meshes(&resident,now[:])
        testing.expect_value(t,now,before)
        changed:=0
        for _ in 0..<4 {
            work_wait(&w.data)
            pipeline_tick(&w,&resident,&app)
            pipeline_meshes(&resident,now[:])
            changed=0
            for mesh,i in now {if mesh!=before[i] {changed+=1}}
            if changed>0 {break}
        }
        testing.expectf(t,changed==1,"a tick after its jobs ended shows the rebuilt chunk (%d threads)",threads)
        hit,ok=phys.raycast({&w.state},{-12,20,-12},{0,-1,0})
        testing.expect(t,ok && abs(hit.point.y-1)<1e-4)
        pipeline_settle(&w,&resident,&app)
        // The editor brush changes the source between two updates.
        stale:=resident.stats.stale
        dig(&w.terrain_requests,{kind=.Raise,center={-12,0,-12},radius=0.4,amount=1},owner)
        pipeline_tick(&w,&resident,&app,playing=false)
        testing.expect(t,data_edit(&w.data,&w.data.entries[0],{kind=.Raise,center={-12,0,-12},radius=0.4,amount=1}).changed)
        pipeline_tick(&w,&resident,&app,phase=.Frame,playing=false)
        pipeline_tick(&w,&resident,&app,playing=false)
        testing.expect_value(t,resident.stats.stale,stale+1)
        // Out of Play no call waits for a build: it is taken once its job ended.
        for _ in 0..<2 {work_wait(&w.data);pipeline_tick(&w,&resident,&app,playing=false)}
        hit,ok=phys.raycast({&w.state},{-12,20,-12},{0,-1,0})
        testing.expect(t,ok && abs(hit.point.y-3)<1e-4,"the chunk shows both edits once its stale build is done again")
        calls,built,version:=counter.requests,resident.stats.built,w.statics.version
        for _ in 0..<10 {pipeline_tick(&w,&resident,&app)}
        testing.expect_value(t,counter.requests,calls)
        testing.expect_value(t,resident.stats.built,built)
        testing.expect_value(t,w.statics.version,version)
        testing.expect_value(t,w.problems.count,0)
    }
}

// Builds that end together and only show, as when a streamed terrain without
// colliders takes many chunks at once, are published to the assets
// over the calls that follow, the nearest first within PUBLISH_VERTICES, in or
// out of Play: a chunk built again for its border keeps its maps, and no call
// waits for it. What a region showed stays until what replaces it shows, and
// no call shows chunks side by side built against other borders. Every build
// arrives, and then a call allocates nothing.
@(test)
builds_that_end_together_are_published_over_calls_nearest_first_within_the_bound :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{305,306}
    pipeline_source(t,root,.Heightfield,{513,1,513},128,id,bumpy=true)
    // From the chunks of the quarter near the viewer: every chunk, or the viewer at the other corner.
    coarse,fine:=Terrain_Settings{resident_distance=150},Terrain_Settings{resident_distance=10000}
    near,far:=[3]f32{-250,5,-250},[3]f32{250,5,250}
    cases:=[?]struct{threads:int,playing:bool,to:Terrain_Settings,moved:[3]f32}{
        {0,false,fine,near},{3,false,fine,near},{3,false,fine,far},{3,false,coarse,far},
    }
    for test_case in cases {
        counter:=Terrain_Test_Allocator{owner=runtime.heap_allocator()}
        context.allocator={terrain_test_allocator,&counter}
        assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=1024}));defer host.assets_destroy(&assets)
        app:=host.App{assets=&assets,allocator=context.allocator}
        if test_case.threads>0 {testing.expect(t,jobs.system_init(&app.jobs,{threads=test_case.threads,allocator=runtime.heap_allocator()}))}
        defer if test_case.threads>0 {jobs.system_destroy(&app.jobs)}
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        resident:Terrain_Resident;defer terrain_resident_free(&resident)
        pipeline_owner(&w,id,solid=false)
        view:=core.VIEW_DEFAULT
        view.position=near
        w.streaming.items[0],w.streaming.count={near,near,0},1
        w.streaming.revision+=1
        for _ in 0..<64 {
            work_wait(&w.data)
            pipeline_tick(&w,&resident,&app,coarse,view,playing=test_case.playing)
            if !work_busy(&w.data) && len(resident.sources[0].pending)==0 && len(resident.sources[0].staged)==0 {break}
        }
        source:=&resident.sources[0]
        chunks:=source.quad.first[1]
        testing.expect_value(t,chunks,16)
        maps:[16]Piece_Maps
        for chunk,i in test_rows(&source.chunks)[:chunks] {maps[i]=chunk.maps}
        testing.expectf(t,slot_at(&source.chunks,0).shown && !slot_at(&source.chunks,15).shown,"%v: the quarter near the viewer shows chunks, the rest nodes",test_case)
        shown,staged:[16]base.Asset_Id;pipeline_meshes(&resident,shown[:])
        calls:=0
        view.position=test_case.moved
        w.streaming.items[0]={test_case.moved,test_case.moved,0}
        w.streaming.revision+=1
        for tick in 1..<64 {
            work_wait(&w.data)
            ended:[WORK_SLOTS_MAX+GROUND_SLOTS]int
            for slot,s in w.data.work {ended[s]=slot.kind==.Build?slot.index:-1}
            pipeline_tick(&w,&resident,&app,test_case.to,view,playing=test_case.playing)
            vertices,pieces,farthest:=0,0,f32(0)
            holes,overlaps:=quad_coverage(&resident.owners[0])
            testing.expectf(t,holes==0 && overlaps==0,"%v, tick %d: %d holes, %d overlaps",test_case,tick,holes,overlaps)
            for chunk,i in test_rows(&source.chunks)[:chunks] {
                published:=base.Asset_Id{}
                if chunk.next.ready && chunk.next.mesh!=staged[i] {published=chunk.next.mesh}
                if chunk.mesh!=shown[i] {
                    if chunk.mesh!=staged[i] {published=chunk.mesh}
                    shown[i]=chunk.mesh
                }
                if published=={} {continue}
                staged[i]=published
                vertices+=int(host.assets_mesh(&assets,published).vertex_count)
                pieces+=1
                farthest=max(farthest,chunk.distance)
            }
            if pieces>0 {calls+=1}
            testing.expectf(t,vertices<=PUBLISH_VERTICES || pieces==1,"%v, tick %d: %d pieces of %d vertices published in one call",test_case,tick,pieces,vertices)
            for index,s in ended[:len(w.data.work)] {
                slot:=w.data.work[s]
                if index<0 || slot.kind!=.Build || slot.index!=index {continue}
                testing.expectf(t,slot_at(&source.chunks,index).distance>=farthest,"%v, tick %d: a nearer build waits behind a farther one",test_case,tick)
            }
            testing.expectf(t,pipeline_cracks(&resident)==0,"%v, tick %d: chunks side by side show other levels along their edge",test_case,tick)
            done:=!work_busy(&w.data) && len(source.staged)==0
            for chunk in test_rows(&source.chunks)[:chunks] {done&&=chunk.built==chunk.wanted}
            if done {break}
        }
        for chunk,i in test_rows(&source.chunks)[:chunks] {
            if !chunk.resident {continue}
            testing.expectf(t,chunk.shown && chunk.built==chunk.wanted,"%v: chunk %d shows what is wanted",test_case,i)
            // Its maps hold every sample: a new border keeps them.
            if maps[i]!={} {testing.expectf(t,chunk.maps==maps[i] && chunk.maps.control!={},"%v: chunk %d keeps its maps",test_case,i)}
        }
        testing.expectf(t,calls>1,"%v: the builds were published over %d calls",test_case,calls)
        requests,built:=counter.requests,resident.stats.built
        for _ in 0..<5 {pipeline_tick(&w,&resident,&app,test_case.to,view,playing=test_case.playing)}
        testing.expect_value(t,counter.requests,requests)
        testing.expect_value(t,resident.stats.built,built)
        testing.expect_value(t,w.problems.count,0)
    }
}

// The pairs of chunks shown side by side whose builds take other levels for
// the side or the corners they share.
@(private="file")
pipeline_cracks :: proc(resident:^Terrain_Resident) -> (cracks:int) {
    source:=&resident.sources[0]
    nodes:=test_rows(&resident.owners[0].nodes)
    n:=source.quad.counts[0]
    for z in 0..<n.y {for x in 0..<n.x {
        i:=x+n.x*z
        if !nodes[i].visible {continue}
        a:=slot_at(&source.chunks,i).built.lod
        if x+1<n.x && nodes[i+1].visible {
            b:=slot_at(&source.chunks,i+1).built.lod
            if a.sides[1]!=b.sides[0] || a.corners[1]!=b.corners[0] || a.corners[3]!=b.corners[2] {cracks+=1}
        }
        if z+1<n.y && nodes[i+n.x].visible {
            b:=slot_at(&source.chunks,i+n.x).built.lod
            if a.sides[3]!=b.sides[2] || a.corners[2]!=b.corners[0] || a.corners[3]!=b.corners[1] {cracks+=1}
        }
    }}
    return
}

// The builds of a terrain that run in the background take at most the share
// WORK_BACKGROUND_SHARE of the workers: while many long builds go on, as many
// jobs of a frame as the other workers all run at once, without waiting for
// a build to end.
@(test)
frame_jobs_keep_the_other_workers_while_many_long_terrain_builds_run :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{315,316}
    pipeline_source(t,root,.Heightfield,{1021,1,1021},255,id,bumpy=true)
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=256}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    testing.expect(t,jobs.system_init(&app.jobs,{threads=7,allocator=runtime.heap_allocator()}))
    defer jobs.system_destroy(&app.jobs)
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    defer work_wait(&w.data)
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    pipeline_owner(&w,id)
    // The long part of a build: the job that makes the levels of its piece.
    building :: proc(data:^Terrain_Data) -> (count:int) {
        for slot in data.work {if slot.kind==.Build && !slot.reads && jobs.pending(&slot.counter) {count+=1}}
        return
    }
    // Its pages first, then builds of every chunk out of Play, as many as start, until they make their levels.
    for _ in 0..<64 {
        reading:=false
        for slot in w.data.work {reading||=slot.kind==.Page}
        pipeline_tick(&w,&resident,&app,playing=false)
        if !reading && building(&w.data)>0 {break}
        for slot in w.data.work {if slot.reads && jobs.pending(&slot.counter) {jobs.wait(&app.jobs,jobs.OWNER,&slot.counter)}}
    }
    testing.expect(t,building(&w.data)>0,"the chunks are being built")
    Meeting :: struct {arrived,needed:i32,met:bool,start:time.Tick}
    meet :: proc(m:^Meeting,worker:int) {
        intrinsics.atomic_add(&m.arrived,1)
        for intrinsics.atomic_load(&m.arrived)<m.needed {
            if time.tick_since(m.start)>10*time.Second {return}
            intrinsics.cpu_relax()
        }
        intrinsics.atomic_store(&m.met,true)
    }
    before:=building(&w.data)
    workers:=jobs.worker_count(&app.jobs)
    meeting:=Meeting{needed=i32(workers-max(workers/WORK_BACKGROUND_SHARE,1)),start=time.tick_now()}
    counter:jobs.Counter
    for _ in 0..<meeting.needed {jobs.run(&app.jobs,jobs.OWNER,.Frame,meet,&meeting,&counter)}
    jobs.wait(&app.jobs,jobs.OWNER,&counter)
    testing.expectf(t,meeting.met && building(&w.data)==before,"%d jobs of a frame met before any of the %d builds that ran ended: %v, after %v",meeting.needed,before,meeting.met,time.tick_since(meeting.start))
}

@(test)
chunks_without_a_slot_for_their_collider_still_show_their_ground_and_the_nearest_collide :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{303,304}
    pipeline_source(t,root,.Heightfield,{33,1,33},8,id)
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=256}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    w.settings={bodies=64,shapes=64,contacts=64,joints=1,characters=1,hulls=1,meshes=8,heightfields=6}
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    owner:=pipeline_owner(&w,id)
    view:=core.VIEW_DEFAULT
    view.position,view.size={-14,5,-14},{64,64}
    pipeline_settle(&w,&resident,&app,view=view)
    // Every chunk shows its ground; Physics_Settings has room for six colliders: the nearest take them.
    testing.expect_value(t,len(w.statics.values),16)
    testing.expect_value(t,len(w.colliders.values),6)
    s:=&w.data.entries[0].source
    farthest_with:=f32(0)
    nearest_without:=max(f32)
    for chunk,i in test_rows(&resident.sources[0].chunks)[:16] {
        low,high:=chunk_box(s,source_origin(s),i,{-1,1})
        distance:=scene_distance(low,high,view.position)
        e:=slot_at(&resident.owners[0].nodes,i).entity
        testing.expect(t,core.has(&w.statics,e),"no chunk waits for its collider to show its ground")
        if slot_at(&resident.sources[0].grounds,i).entity!=core.NONE {farthest_with=max(farthest_with,distance)} else {nearest_without=min(nearest_without,distance)}
        _=chunk
    }
    testing.expect(t,farthest_with>0 && farthest_with<=nearest_without,"the colliders go to the nearest chunks")
    testing.expect(t,core.problem_find(&w.problems,owner,"terrain.collider_budget")==nil,"without a collision distance, the nearest that fit collide")
    hit,ok:=phys.raycast({&w.state},{-14,20,-14},{0,-1,0})
    testing.expect(t,ok && abs(hit.point.y)<1e-4)
    // Another collider takes a slot: the farthest of them lets it go and keeps its ground.
    holder:=core.create(&w.entities)
    core.add(&w.transforms,holder,core.TRANSFORM_IDENTITY)
    core.add(&w.colliders,holder,phys.collider_heightfield())
    test_world_settle(&w.w)
    for _ in 0..<3 {pipeline_tick(&w,&resident,&app,view=view)}
    testing.expect_value(t,len(w.statics.values),16)
    testing.expect_value(t,len(w.colliders.values),6)
    // A terrain that does not collide shows all of it.
    core.remove(&w.colliders,holder);test_world_settle(&w.w)
    core.edit(&w.terrains,owner).solid=false
    for _ in 0..<2 {pipeline_tick(&w,&resident,&app,view=view)}
    testing.expect_value(t,len(w.statics.values),16)
    testing.expect_value(t,len(w.colliders.values),0)

    // A collision distance past what the slots admit takes no more: the nearest still collide.
    core.edit(&w.terrains,owner).solid=true
    problems:=w.problems.count
    for _ in 0..<4 {pipeline_tick(&w,&resident,&app,Terrain_Settings{collision_distance=1000},view)}
    testing.expect_value(t,len(w.statics.values),16)
    testing.expect_value(t,len(w.colliders.values),6)
    testing.expect_value(t,w.problems.count,problems)
    hit,ok=phys.raycast({&w.state},{-14,20,-14},{0,-1,0})
    testing.expect(t,ok && abs(hit.point.y)<1e-4)
    // A shorter one keeps only those within it.
    for _ in 0..<4 {pipeline_tick(&w,&resident,&app,Terrain_Settings{collision_distance=6},view)}
    testing.expect(t,len(w.colliders.values)>0 && len(w.colliders.values)<6)
}

@(private="file")
scene_distance :: proc(low,high,p:[3]f32) -> f32 {
    d:=[3]f32{max(low.x-p.x,0,p.x-high.x),0,max(low.z-p.z,0,p.z-high.z)}
    return d.x*d.x+d.z*d.z
}

// The one streaming source of the world, as scene_sources leaves it.
@(private)
source_place :: proc(w:^Terrain_Test_World,position:[3]f32) {
    if w.streaming.count==1 && w.streaming.items[0].position==position {return}
    w.streaming.items[0]={position,position,0}
    w.streaming.count=1
    w.streaming.revision+=1
    // A body stands there: the simulation needs its ground.
    w.simulation.items[0],w.simulation.count=w.streaming.items[0],1
}

@(test)
letting_go_of_an_excavated_zone_and_reading_it_again_keeps_its_edits :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{307,308}
    path:=pipeline_source(t,root,.Heightfield,{257,1,257},32,id,bumpy=true)
    bump:=pipeline_bump(28,28)
    for threads in ([2]int{0,2}) {
        assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=512}));defer host.assets_destroy(&assets)
        app:=host.App{assets=&assets,allocator=context.allocator}
        if threads>0 {testing.expect(t,jobs.system_init(&app.jobs,{threads=threads}))}
        defer if threads>0 {jobs.system_destroy(&app.jobs)}
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        resident:Terrain_Resident;defer terrain_resident_free(&resident)
        owner:=pipeline_owner(&w,id)
        test_world_settle(&w.w)
        near:=[3]f32{-100,0,-100}
        source_place(&w,near)
        settings:=Terrain_Settings{resident_distance=100}
        // What it showed stays until the nodes that replace it are built.
        pipeline_built(&w,&resident,&app,settings)
        s:=&w.data.entries[0].source
        testing.expect(t,source_paged(s),"a Heightfield on disk is read by pages")
        resident_chunks:=0
        for node in test_rows(&resident.owners[0].nodes)[:64] {if node.resident {resident_chunks+=1}}
        testing.expect(t,resident_chunks>0 && resident_chunks<64,"only the chunks near the viewer are resident")
        testing.expect(t,grid_dense(&s.field)<len(s.field.pages)*PAGE*PAGE,"only the pages they read are in memory")
        testing.expect(t,w.data.stats.pages_read>0,"the chunks farther from the viewer read their pages in jobs")
        hit,ok:=phys.raycast({&w.state},near+{0,20,0},{0,-1,0})
        testing.expect(t,ok && abs(hit.point.y)<1e-4)
        hit,ok=phys.raycast({&w.state},{100,20,100},{0,-1,0})
        testing.expect(t,ok && piece_depth(&w,hit)>0,"far from the viewer the ground collides with its node")
        // Excavate near the viewer.
        dig(&w.terrain_requests,{kind=.Lower,center=near,radius=0.4,amount=2},owner)
        for _ in 0..<2 {pipeline_tick(&w,&resident,&app,settings)}
        hit,ok=phys.raycast({&w.state},near+{0,20,0},{0,-1,0})
        testing.expect(t,ok && abs(hit.point.y+2)<1e-4)
        height,known:=terrain_height({&w.data},id,near.x,near.z)
        testing.expect(t,known && abs(height+2)<1e-4)
        change:=terrain_change({&w.data},id)
        // A snapshot of the World copies what is in memory.
        snapshot:Terrain_Data;defer terrain_data_free(&snapshot)
        testing.expect(t,terrain_data_copy(&snapshot,&w.data))
        // The viewer leaves: the zone lets go of its chunks and pages, which
        // are past RESIDENT_KEEP times the reach of every chunk it reads them for.
        far:=[3]f32{120,0,120}
        source_place(&w,far)
        // What it showed stays until the nodes that replace it are built; what only shows is taken once its job ended.
        pipeline_built(&w,&resident,&app,settings)
        s=&w.data.entries[0].source
        hit,ok=phys.raycast({&w.state},near+{0,20,0},{0,-1,0})
        testing.expect(t,ok && piece_depth(&w,hit)>0,"the zone let go of its chunk colliders: its node collides")
        _,known=terrain_height({&w.data},id,near.x,near.z)
        testing.expect(t,!known,"and of its pages")
        testing.expect(t,w.data.stats.pages_left>0)
        page:=int(near.x+128)/PAGE+s.field.counts.x*(int(near.z+128)/PAGE)
        testing.expect(t,grid_absent(&s.field,page) && s.field.blocks[page].own!=nil,"its edits stay in a block of its own")
        testing.expect(t,snapshot.entries[0].source.field.pages[page].values!=nil,"a snapshot keeps the pages it holds")
        hit,ok=phys.raycast({&w.state},far+{0,20,0},{0,-1,0})
        testing.expect(t,ok && abs(hit.point.y)<1e-4)
        // The chunks of the zone keep their change: only those that read pages that came take one.
        zone:=chunk_index(s,{i32(int(near.x+128)/32),0,i32(int(near.z+128)/32)})
        testing.expect(t,w.data.entries[0].versions[zone]<=change,"letting go is not a change of the zone; the pages that come mark the chunks that read them")
        // The viewer comes back: the zone shows the excavation again.
        source_place(&w,near)
        // What it showed stays until the nodes that replace it are built.
        pipeline_built(&w,&resident,&app,settings)
        hit,ok=phys.raycast({&w.state},near+{0,20,0},{0,-1,0})
        testing.expectf(t,ok && abs(hit.point.y+2)<1e-4,"reading the zone again keeps its edits (%d threads): %v",threads,hit.point)
        height,known=terrain_height({&w.data},id,near.x,near.z)
        testing.expect(t,known && abs(height+2)<1e-4)
        // Saving writes every page, those in memory and those in blocks.
        request_save(&w.terrain_requests,owner,fmt.tprintf("%s/saved.terrain",root))
        pipeline_tick(&w,&resident,&app,settings)
        saved:Source;defer source_destroy(&saved)
        _,loaded:=source_load(&saved,fmt.tprintf("%s/saved.terrain",root),&assets.types)
        testing.expect(t,loaded && (source_value(&saved,{int(near.x)+128,0,int(near.z)+128}) or_else 0)==-2)
        testing.expect_value(t,w.problems.count,0)
        for &p in core.problems_list(&w.problems) {fmt.println(core.problem_text(&p))}
    }
    _=path
}

@(test)
a_volume_lets_go_of_the_blocks_far_from_its_viewers_and_reading_them_again_keeps_its_edits :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{311,312}
    pipeline_source(t,root,.Volume,{129,33,129},16,id)
    for threads in ([2]int{0,2}) {
        assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=512}));defer host.assets_destroy(&assets)
        app:=host.App{assets=&assets,allocator=context.allocator}
        if threads>0 {testing.expect(t,jobs.system_init(&app.jobs,{threads=threads}))}
        defer if threads>0 {jobs.system_destroy(&app.jobs)}
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        resident:Terrain_Resident;defer terrain_resident_free(&resident)
        owner:=pipeline_owner(&w,id)
        test_world_settle(&w.w)
        near:=[3]f32{-50,0,-50}
        source_place(&w,near)
        settings:=Terrain_Settings{resident_distance=30}
        pipeline_built(&w,&resident,&app,settings)
        s:=&w.data.entries[0].source
        testing.expect(t,source_paged(s),"a Volume on disk is read by blocks")
        resident_chunks:=0
        for row in 0..<core.count(&w.chunks) {if core.at(&w.chunks,row).depth==0 {resident_chunks+=1}}
        // At most the 4 by 2 by 4 chunks within reach of it, of 128.
        testing.expectf(t,resident_chunks>0 && resident_chunks<=32,"only the chunks near the viewer are resident: %d",resident_chunks)
        testing.expect(t,grid_dense(&s.field)<len(s.field.pages)*PAGE_VALUES/4,"only the blocks they read are in memory")
        testing.expect(t,w.data.stats.pages_read>0,"what collides reads its blocks in jobs")
        hit,ok:=phys.raycast({&w.state},near+{0,20,0},{0,-1,0})
        testing.expectf(t,ok && abs(hit.point.y)<1e-3,"the top of the box: %v",hit.point)
        hit,ok=phys.raycast({&w.state},{50,20,50},{0,-1,0})
        testing.expect(t,ok && piece_depth(&w,hit)>0,"far from the viewer a node collides, read by blocks that went")
        // Excavate near the viewer, once what it reads there came and is built.
        pipeline_built(&w,&resident,&app,settings)
        dig(&w.terrain_requests,{kind=.Carve,center=near,radius=2,amount=1},owner)
        pipeline_built(&w,&resident,&app,settings)
        hit,ok=phys.raycast({&w.state},near+{0,20,0},{0,-1,0})
        testing.expectf(t,ok && hit.point.y< -1.5,"the excavation: %v",hit.point)
        excavated:=hit.point.y
        at:=[3]int{14,16,14}
        dug:=source_value(s,at) or_else 0
        testing.expect(t,dug>0)
        // A snapshot of the World copies what is in memory.
        snapshot:Terrain_Data;defer terrain_data_free(&snapshot)
        testing.expect(t,terrain_data_copy(&snapshot,&w.data))
        // The viewer leaves: the zone lets go of its chunks and blocks.
        far:=[3]f32{50,0,50}
        source_place(&w,far)
        // The node over the zone is built from its blocks before they leave; a node is taken when its job ends.
        pipeline_built(&w,&resident,&app,settings)
        s=&w.data.entries[0].source
        hit,ok=phys.raycast({&w.state},near+{0,20,0},{0,-1,0})
        testing.expect(t,ok && piece_depth(&w,hit)>0,"the zone let go of its chunk colliders: its node collides")
        // What is far shows as a node of the octree: one mesh for the surface of its chunks, with the excavation.
        zone:=core.NONE
        for chunk,row in w.chunks.values[:core.count(&w.chunks)] {
            if chunk.depth>0 && chunk.coord=={0,0,0} && core.has(&w.statics,w.chunks.entities[row]) {zone=w.chunks.entities[row]}
            testing.expect(t,chunk.depth>0 || chunk.coord.x>=4 || chunk.coord.z>=4,"no chunk of the zone stays")
        }
        if testing.expect(t,zone!=core.NONE,"a node shows the zone the viewer left") {
            // A dig there, far from every viewer, shows on the node.
            before:=core.at(&w.statics,core.row_of(&w.statics,zone)).mesh
            dig(&w.terrain_requests,{kind=.Carve,center=near+{20,0,20},radius=3,amount=1},owner)
            pipeline_built(&w,&resident,&app,settings)
            shown,still:=core.get(&w.statics,zone)
            testing.expect(t,still && shown.mesh!={} && shown.mesh!=before,"the node is built again with what was dug under it")
            // Far from every viewer its block may be in the file: it is read to be looked at.
            testing.expect(t,source_region_read(s,{34,14,34},{34,14,34}))
            testing.expect(t,(source_value(s,{34,14,34}) or_else 0)>0)
        }
        testing.expect(t,w.data.stats.pages_left>0)
        block,_:=grid_page_at(&s.field,at)
        // An editor job can still hold the page. Reclaim it before
        // verifying that the eviction preserved the edit.
        work_wait(&w.data)
        if !grid_absent(&s.field,block) {
            slot,_:=grid_find(&s.field,at/s.field.side)
            testing.expect(t,grid_page_leave(&s.field,slot,s.allocator))
        }
        testing.expect(t,grid_absent(&s.field,block) && grid_block(&s.field,block).own!=nil,"its edits stay in a block of its own")
        testing.expect(t,grid_page(&snapshot.entries[0].source.field,block).values!=nil,"a snapshot keeps the blocks it holds")
        hit,ok=phys.raycast({&w.state},far+{0,20,0},{0,-1,0})
        testing.expect(t,ok && abs(hit.point.y)<1e-3)
        // The viewer comes back: the zone shows the excavation again.
        source_place(&w,near)
        pipeline_built(&w,&resident,&app,settings)
        hit,ok=phys.raycast({&w.state},near+{0,20,0},{0,-1,0})
        testing.expectf(t,ok && hit.point.y==excavated,"reading the zone again keeps its edits (%d threads): %v",threads,hit.point)
        testing.expect_value(t,source_value(&w.data.entries[0].source,at) or_else 0,dug)
        // Saving writes every block, those in memory and those in blocks of their own or in the file.
        request_save(&w.terrain_requests,owner,fmt.tprintf("%s/saved.terrain",root))
        pipeline_tick(&w,&resident,&app,settings)
        saved:Source;defer source_destroy(&saved)
        _,loaded:=source_load(&saved,fmt.tprintf("%s/saved.terrain",root),&assets.types)
        testing.expect(t,loaded && (source_value(&saved,at) or_else 0)==dug && (source_value(&saved,{110,10,110}) or_else 0)<0)
        testing.expect_value(t,w.problems.count,0)
        for &p in core.problems_list(&w.problems) {fmt.println(core.problem_text(&p))}
    }
}

@(test)
reading_a_paged_source_again_keeps_the_pages_its_file_still_holds :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{309,310}
    pipeline_source(t,root,.Heightfield,{129,1,129},16,id,bumpy=true)
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=16}));defer host.assets_destroy(&assets)
    first,second:Source;defer source_destroy(&first);defer source_destroy(&second)
    testing.expect(t,terrain_read(&first,&assets,id,paged=true))
    testing.expect(t,source_paged(&first) && grid_dense(&first.field)==0)
    testing.expect(t,source_region_read(&first,{0,0,0},{70,0,70}))
    held:=grid_dense(&first.field)
    testing.expect(t,held==4*PAGE*PAGE)
    testing.expect(t,grid_put(&first.field,{2,0,2},5,first.allocator))
    testing.expect(t,terrain_read(&second,&assets,id,paged=true))
    change,ok:=source_compare(&second,&first)
    testing.expect(t,ok && change.changed && change.low.x==0 && change.high.x==PAGE-1 && change.high.z==PAGE-1,"only the edited page differs from the file")
    testing.expect_value(t,grid_dense(&second.field),held-PAGE*PAGE)
}

// The coarse data comes from the file without a page in memory, as measuring
// the samples gives it, and taking a layer away rewrites the pages in their
// blocks without keeping them.
@(test)
a_paged_heightfield_reads_its_coarse_data_and_loses_a_layer_without_holding_its_pages :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{313,314}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    {
        source:Source;defer source_destroy(&source)
        testing.expect(t,source_make(&source,.Heightfield,{129,1,97},1,16))
        testing.expect(t,source_layer_set(&source,1,LAYER_DEFAULT) && source_layer_set(&source,2,LAYER_DEFAULT))
        for z in 0..<97 {for x in 0..<129 {
            testing.expect(t,source_set(&source,{x,0,z},pipeline_bump(x,z)))
            a:=u8((x*7+z*3)%150)
            testing.expect(t,grid_put(&source.weights,{x,0,z},weights_quantize(Layer_Mix{0=f32(255-a-u8(z)),1=f32(a),2=f32(z)},3),source.allocator))
        }}
        testing.expect_value(t,source_save(&source,fmt.tprintf("%s/source.terrain",root),id,&types),asset.Error.None)
    }
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=16}));defer host.assets_destroy(&assets)
    paged,whole:Source;defer source_destroy(&paged);defer source_destroy(&whole)
    testing.expect(t,terrain_read(&paged,&assets,id,paged=true))
    testing.expect(t,coarse_ready(&paged) && grid_dense(&paged.field)==0 && grid_dense(&paged.weights)==0,"the coarse data reads no page")
    _,loaded:=source_load(&whole,fmt.tprintf("%s/source.terrain",root),&types)
    testing.expect(t,loaded && !coarse_ready(&whole) && source_coarse_build(&whole))
    same :: proc(t:^testing.T,a,b:^Source) {
        testing.expect(t,a.coarse.size==b.coarse.size && len(a.coarse.ranges)==len(b.coarse.ranges))
        for j in 0..<a.coarse.size.y {for i in 0..<a.coarse.size.x {
            testing.expect_value(t,grid_get(&a.coarse.heights,i,j),grid_get(&b.coarse.heights,i,j))
            testing.expect_value(t,grid_get(&a.coarse.weights,i,j),grid_get(&b.coarse.weights,i,j))
        }}
        for range,i in a.coarse.ranges {testing.expect(t,abs(range.x-b.coarse.ranges[i].x)<=HEIGHT_STEP && abs(range.y-b.coarse.ranges[i].y)<=HEIGHT_STEP)}
    }
    same(t,&paged,&whole)
    testing.expect(t,source_layer_remove(&paged,1) && source_layer_remove(&whole,1))
    testing.expect(t,grid_dense(&paged.weights)==0 && paged.layer_count==2,"the pages it rewrote are not in memory")
    testing.expect(t,source_region_read(&paged,{},{128,0,96}))
    for z in 0..<97 {for x in 0..<129 {testing.expect_value(t,grid_value(&paged.weights,{x,0,z}),grid_value(&whole.weights,{x,0,z}))}}
    testing.expect(t,source_coarse_build(&whole))
    same(t,&paged,&whole)
}

@(test)
a_streamed_volume_past_its_budget_shows_nodes_in_place_of_its_far_chunks :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{311,312}
    pipeline_source(t,root,.Volume,{33,9,33},8,id)
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=64}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    owner:=pipeline_owner(&w,id)
    view:=core.VIEW_DEFAULT
    view.position,view.size={-16,0,-16},{64,64}
    settings:=Terrain_Settings{chunks=8,resident_distance=1000}
    for _ in 0..<6 {pipeline_tick(&w,&resident,&app,settings,view)}
    o:=&resident.owners[0]
    chunks:=o.quad.first[1]
    visible,nodes:=0,0
    for node,i in test_rows(&o.nodes) {if node.visible {visible+=1;if i>=chunks {nodes+=1}}}
    testing.expectf(t,visible<=8 && nodes>0 && visible>nodes,"%d pieces, %d of them nodes",visible,nodes)
    corner:=chunk_index(&w.data.entries[0].source,{0,0,0})
    testing.expect(t,slot_at(&o.nodes,corner).visible,"the nearest chunk shows")
    testing.expect(t,slot_at(&o.nodes,chunks-1)==nil || !slot_at(&o.nodes,chunks-1).visible,"the farthest shows in a node")
    testing.expect(t,core.problem_find(&w.problems,owner,"terrain.chunks_full")==nil)
}

// The heights of a bumpy source: no page of it is uniform.
@(private="file")
pipeline_bump :: proc "contextless" (x,z:int) -> f32 {return f32((x*7+z*3)%5)*0.125}

// Between calls the storages of the terrain hold no view of lists they do not
// own, and none of what a job writes: the asset marks read them meanwhile.
@(test)
between_calls_the_terrain_holds_only_its_own_lists :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{311,312}
    pipeline_source(t,root,.Heightfield,{33,1,33},8,id)
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=256}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    pipeline_owner(&w,id)
    pipeline_settle(&w,&resident,&app)
    found,tracked:=host.lists_not_owned({w.data,resident})
    if !testing.expect(t,tracked,"runs under the memory tracker") || !testing.expect(t,len(w.data.work)>0) {return}
    testing.expectf(t,len(found)==0,"%v",found)
    material:=base.Asset_Id{313,314}
    append(&w.data.work[0].mesh.materials,material)
    info:=core.World_Info{storages=[]core.Storage_Info{{name="Terrain_Data",info=type_info_of(Terrain_Data),place=.World}}}
    ids:=make([dynamic]base.Asset_Id,context.temp_allocator)
    host.world_asset_ids(core.world_ref(&w.data,&info),&ids)
    testing.expect(t,!slice.contains(ids[:],material),"the marks read nothing a job writes")
}

// A terrain whose pages near the viewer do not fit Terrain_Settings.samples,
// in the editor: once nothing more fits, the pieces that wait for pages are
// not looked at again each call, and the levels are not chosen again while
// nothing comes or goes; the budget is a problem of the terrain. A page that
// goes frees room, and they are looked at again.
@(test)
pieces_that_wait_for_pages_that_do_not_fit_cost_nothing_while_nothing_changes :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{311,312}
    pipeline_source(t,root,.Heightfield,{513,1,513},128,id,bumpy=true)
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=1024}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    testing.expect(t,jobs.system_init(&app.jobs,{threads=3,allocator=runtime.heap_allocator()}))
    defer jobs.system_destroy(&app.jobs)
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    owner:=pipeline_owner(&w,id,solid=false)
    settings:=Terrain_Settings{resident_distance=10000,samples=12*PAGE_VALUES}
    view:=core.VIEW_DEFAULT
    view.position={0,5,0}
    w.streaming.items[0],w.streaming.count={view.position,view.position,0},1
    w.streaming.revision+=1
    // A frame of the editor: a tick in a frame of its own.
    tick :: proc(w:^Terrain_Test_World,resident:^Terrain_Resident,app:^host.App,settings:Terrain_Settings,view:core.View) {
        work_wait(&w.data)
        app.stats.frames+=1
        test_step(&w.terrain,core.commands_of(test_world_ref(&w.w)),resident,app,&w.problems,settings,{playing=false},{phase=.Fixed},view)
        test_world_settle(&w.w)
    }
    // Until no page comes.
    read:=u64(max(u64))
    for _ in 0..<256 {
        tick(&w,&resident,&app,settings,view)
        if !work_busy(&w.data) && w.data.stats.pages_read==read {break}
        read=w.data.stats.pages_read
    }
    if !testing.expect_value(t,len(resident.sources),1) {return}
    source:=&resident.sources[0]
    entry:=data_find(&w.data,id)
    if !testing.expect(t,entry!=nil && source_paged(&entry.source),"the source is read by pages") {return}
    testing.expectf(t,len(source.pending)>0,"pieces wait for pages that do not fit: %d samples of %d",w.data.samples,w.data.settings.samples)
    testing.expect(t,core.problem_find(&w.problems,owner,"terrain.budget")!=nil,"the budget is a problem of the terrain")
    stamp:=pages_stamp(&w.data,entry)
    waiting:=0
    for index in source.pending {if slot_at(&source.chunks,index).waits==stamp {waiting+=1}}
    testing.expectf(t,waiting>0,"pieces of %d pending wait for a page to come or go",len(source.pending))
    // Nothing comes or goes: the levels are not chosen again, and no piece is looked at.
    pass,read_before:=resident.lod_pass,w.data.stats.pages_read
    for _ in 0..<8 {tick(&w,&resident,&app,settings,view)}
    testing.expect_value(t,resident.lod_pass,pass)
    testing.expect_value(t,w.data.stats.pages_read,read_before)
    for index in source.pending {testing.expect(t,slot_at(&source.chunks,index).waits==0 || slot_at(&source.chunks,index).waits==pages_stamp(&w.data,entry))}
    // Pages that go change what the waiting pieces wait for.
    w.data.stats.pages_left+=1
    tick(&w,&resident,&app,settings,view)
    still:=0
    for index in source.pending {if slot_at(&source.chunks,index).waits==stamp {still+=1}}
    testing.expectf(t,still==0,"%d pieces were not looked at again once a page went",still)
}

// Jobs that can wait leave half of the slots free: while they are taken one
// of them finds no room (work_room) and no slot (work_slot); an urgent job
// leaves none.
@(test)
jobs_that_can_wait_find_room_while_half_of_the_slots_are_free :: proc(t:^testing.T) {
    slots:[4]Work_Slot
    held:[4]^Work_Slot
    for &slot,i in held {slot=&slots[i]}
    data:=Terrain_Data{work=held[:]}
    testing.expect(t,work_room(&data) && work_slot(&data,false,false)!=nil)
    slots[0].kind=.Build
    testing.expect(t,work_room(&data) && work_slot(&data,false,false)!=nil)
    slots[1].kind=.Page
    testing.expect(t,!work_room(&data) && work_slot(&data,false,false)==nil)
    slots[1].covers=true
    testing.expect(t,work_room(&data) && work_slot(&data,false,false)!=nil)

    // Only one background build fits. A read may end during scheduling, before
    // work_due starts its levels. Only the finished levels free that place.
    js:jobs.Job_System
    if !testing.expect(t,jobs.system_init(&js,{threads=1,allocator=runtime.heap_allocator()})) {return}
    defer jobs.system_destroy(&js)
    data.jobs=&js
    slots[0].background,slots[0].patient,slots[0].reads=true,true,true
    slots[0].ok=true
    testing.expect(t,work_slot(&data,false,true)==nil)
    testing.expect(t,work_slot(&data,false,false)!=nil)
    slots[0].reads=false
    testing.expect(t,work_slot(&data,false,true)!=nil)
}

// A body that moves over a streamed Volume stands on its chunks in the call
// that finds it there, whatever shows: that call builds what collides within
// GROUND_REACH of it and waits for those jobs alone. No piece that shows is
// built in it, and what collides under the body is the same entity once the
// pieces that show there come.
@(test)
a_body_moving_over_a_streamed_volume_stands_on_its_chunks_at_once_whatever_shows_there :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{321,322}
    pipeline_source(t,root,.Volume,{129,33,129},16,id)
    for threads in ([2]int{0,2}) {
        assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=512}));defer host.assets_destroy(&assets)
        app:=host.App{assets=&assets,allocator=context.allocator}
        if threads>0 {testing.expect(t,jobs.system_init(&app.jobs,{threads=threads}))}
        defer if threads>0 {jobs.system_destroy(&app.jobs)}
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        defer work_wait(&w.data)
        resident:Terrain_Resident;defer terrain_resident_free(&resident)
        pipeline_owner(&w,id)
        settings:=Terrain_Settings{resident_distance=30}
        near,far:=[3]f32{-50,0,-50},[3]f32{50,0,50}
        source_place(&w,near)
        visual:Terrain_Visual;defer terrain_visual_free(&visual)
        for tick in 0..<32 {
            pipeline_tick(&w,&resident,&app,settings,playing=true,tick=u64(tick))
            test_visual(&visual,&w,&app,settings)
        }
        hit,ok:=phys.raycast({&w.state},far+{0,20,0},{0,-1,0})
        if !testing.expectf(t,ok && piece_depth(&w,hit)>0,"far from the body a node collides (%d threads)",threads) {return}
        built:=visual.resident.stats.built
        // The body goes where only a node shows: no piece there is urgent, and no job that shows is waited for.
        source_place(&w,far)
        pipeline_tick(&w,&resident,&app,settings,playing=true,tick=32)
        for slot in w.data.work {testing.expectf(t,slot.kind==.None || !slot.urgent,"%d threads: a %v job the next call would wait for",threads,slot.kind)}
        for chunk in test_rows(&resident.sources[0].chunks) {testing.expect(t,!chunk.urgent,"no piece is built in the call that wants it")}
        testing.expect_value(t,visual.resident.stats.built,built)
        hit,ok=phys.raycast({&w.state},far+{0,20,0},{0,-1,0})
        testing.expectf(t,ok && piece_depth(&w,hit)==0 && abs(hit.point.y)<1e-3,"the chunk under the body collides in the call that finds it there (%d threads): %v",threads,hit.point)
        under:=hit.entity
        // What the jobs build shows in the calls after, and changes nothing under the body.
        for _ in 0..<32 {work_wait(&visual.data);test_visual(&visual,&w,&app,settings)}
        testing.expect(t,visual.resident.stats.built>built && resident.stats.built==0,"the pieces near the body come from jobs")
        hit,ok=phys.raycast({&w.state},far+{0,20,0},{0,-1,0})
        testing.expectf(t,ok && hit.entity==under && abs(hit.point.y)<1e-3,"the same chunk collides under the body once what shows there is built (%d threads): %v",threads,hit.point)
        testing.expect_value(t,w.problems.count,0)
    }
}

// A body over a Heightfield that opens: the call that finds it takes every
// sample of the chunks within GROUND_REACH of it for what they collide with,
// and the coarse grid for the rest, so the ground under the body is the one
// of its samples from that call on, whatever the threads. The view opens
// one branch to depth one. The chunks come from jobs.
@(test)
a_body_over_a_heightfield_stands_on_every_sample_at_once_and_makes_no_piece_urgent :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{325,326}
    pipeline_source(t,root,.Heightfield,{129,1,129},16,id,bumpy=true)
    for threads in ([2]int{0,2}) {
        assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=512}));defer host.assets_destroy(&assets)
        app:=host.App{assets=&assets,allocator=context.allocator}
        if threads>0 {testing.expect(t,jobs.system_init(&app.jobs,{threads=threads,allocator=runtime.heap_allocator()}))}
        defer if threads>0 {jobs.system_destroy(&app.jobs)}
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        defer work_wait(&w.data)
        resident:Terrain_Resident;defer terrain_resident_free(&resident)
        pipeline_owner(&w,id)
        body:=[3]f32{-50,0,-50}
        settings:=Terrain_Settings{resident_distance=10000}
        view:=core.VIEW_DEFAULT
        view.position,view.size=body,{64,64}
        pipeline_tick(&w,&resident,&app,settings,view,playing=true)
        if !testing.expect_value(t,len(resident.sources),1) || !testing.expect_value(t,len(resident.owners),1) {return}
        visual:Terrain_Visual;defer terrain_visual_free(&visual)
        if !testing.expect(t,test_visual(&visual,&w,&app,settings,view)) {return}
        source,owner:=&resident.sources[0],&visual.resident.owners[0]
        shown:=&visual.resident.sources[0]
        q:=&source.quad
        chunks,roots:=q.first[1],q.first[q.depth]
        testing.expect_value(t,chunks,64)
        entry:=data_find(&w.data,id)
        s:=&entry.source
        under:=-1
        for i in 0..<chunks {
            low,high:=chunk_box(s,source_origin(s),i,{})
            if body.x>=low.x && body.x<high.x && body.z>=low.z && body.z<high.z {under=i}
        }
        if !testing.expect(t,under>=0,"the body is over a chunk") {return}
        near,exact,covered:=0,0,0
        for ground,i in test_rows(&source.grounds)[:chunks] {
            if .Near in ground.marks {
                near+=1
                testing.expectf(t,ground.exact,"%d threads: chunk %d near the body collides without every sample",threads,i)
            }
            if ground.exact {exact+=1}
            if ground.entity!=core.NONE {covered+=1}
        }
        // And of the others the nearest to the simulation, in the tick of its turn.
        testing.expectf(t,near>0 && near<chunks/2 && exact==near+1 && covered==chunks,"%d threads: %d chunks near, %d with every sample, %d that collide",threads,near,exact,covered)
        support:=quad_parent(q,under)
        testing.expect(t,slot_at(&owner.nodes,support).visible && slot_at(&shown.chunks,support).built.tiles!=0)
        for chunk in test_rows(&shown.chunks)[:chunks] {testing.expect(t,!chunk.shown)}
        testing.expect_value(t,visual.resident.stats.built,7) // Four children and the three siblings of their parent.
        testing.expect_value(t,resident.stats.fixed.exact,u64(near+1))
        // Where the body is, the samples: not the coarse grid, which is off there by more.
        probe:=body+{3,0,2}
        height:=source_height(s,probe.x,probe.z)
        hit,ok:=phys.raycast({&w.state},probe+{0,20,0},{0,-1,0})
        testing.expectf(t,ok && piece_depth(&w,hit)==0 && abs(hit.point.y-height)<1e-3,"%d threads: the ground under the body in the first call: %v, its samples %v",threads,hit.point.y,height)
        // One more every GROUND_TURN ticks, whatever the jobs that read ahead did by then.
        for tick in 1..=3*GROUND_TURN {
            pipeline_tick(&w,&resident,&app,settings,view,playing=true,tick=u64(tick))
            exact=0
            for ground in test_rows(&source.grounds)[:chunks] {if ground.exact {exact+=1}}
            if !testing.expectf(t,exact==near+1+tick/GROUND_TURN,"%d threads, tick %d: %d chunks with every sample, %d near",threads,tick,exact,near) {break}
        }
        // The simulation never keeps jobs between turns. Visual jobs may
        // remain pending while the next turn promotes its exact ground.
        for tick in 0..<256 {
            work_wait(&visual.data)
            pipeline_tick(&w,&resident,&app,settings,view,playing=true,tick=u64(tick))
            test_visual(&visual,&w,&app,settings,view)
            for chunk,i in test_rows(&shown.chunks)[:roots] {testing.expectf(t,!chunk.urgent,"piece %d waits for a visual job",i)}
            for slot in w.data.work {testing.expect(t,slot.kind==.None,"a fixed job survived its tick")}
        }
        testing.expect(t,slot_at(&owner.nodes,under).visible,"the chunk shows once the jobs built it")
        for ground,i in test_rows(&source.grounds)[:chunks] {testing.expectf(t,ground.exact,"chunk %d never took every sample",i)}
        hit,ok=phys.raycast({&w.state},probe+{0,20,0},{0,-1,0})
        testing.expect(t,ok && piece_depth(&w,hit)==0 && abs(hit.point.y-height)<1e-3)
        testing.expect_value(t,w.problems.count,0)
    }
}

// What a call counts and the zones it opens, by its phase. The fixed call
// that finds a body builds its root and reads the ground near it before it
// ends (urgent builds in rounds, the jobs it stood waiting for, the meshes it
// published, the colliders it gave and the heights they took); the frame call
// of the same frame does
// none of it again. The main thread opens one zone for the call and one for
// each of its parts, however many pieces show; the jobs name theirs on the
// ring of the thread that ran them, and the sum of what they ran is not the
// time the call waited.
@(test)
a_call_counts_and_names_its_parts_by_phase_and_never_by_piece :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{327,328}
    pipeline_source(t,root,.Heightfield,{129,1,129},16,id)
    for threads in ([2]int{0,2}) {
        assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=512}));defer host.assets_destroy(&assets)
        app:=host.App{assets=&assets,allocator=context.allocator}
        // After the job system stopped: no worker records any more.
        defer if app.profiler.rings_ready {base.profile_destroy(&app.profiler.profile)}
        if threads>0 {testing.expect(t,jobs.system_init(&app.jobs,{threads=threads,allocator=runtime.heap_allocator()}))}
        defer if threads>0 {jobs.system_destroy(&app.jobs)}
        if !testing.expect(t,host.profile_request(&app)) {return}
        base.profile_set_enabled(&app.profiler.profile,true)
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        defer work_wait(&w.data)
        resident:Terrain_Resident;defer terrain_resident_free(&resident)
        pipeline_owner(&w,id)
        settings:=Terrain_Settings{resident_distance=10000}
        view:=core.VIEW_DEFAULT
        view.position,view.size={-50,0,-50},{64,64}
        zones:[512]base.Profile_Zone
        // The zones of the main thread since the cursor: how many carry each name of a part, and those that are none.
        // builds: what the main thread ran of the jobs it waited for. The zones of the job system are no part of the call.
        Parts :: struct {whole,take,sources,edits,choose,colliders,schedule,urgent,show,ground,commit,builds,other:int}
        parts :: proc(app:^host.App,cursor:^u64,zones:[]base.Profile_Zone,whole:string) -> (found:Parts) {
            count,next,_:=host.profile_read(app,host.PROFILE_MAIN,cursor^,zones)
            cursor^=next
            for zone in zones[:count] {
                switch zone.name {
                case whole:found.whole+=1
                case "terrain take":found.take+=1
                case "terrain sources":found.sources+=1
                case "terrain edits":found.edits+=1
                case "terrain choose":found.choose+=1
                case "terrain colliders":found.colliders+=1
                case "terrain schedule":found.schedule+=1
                case "terrain urgent":found.urgent+=1
                case "terrain show":found.show+=1
                case "terrain ground":found.ground+=1
                case "terrain commit":found.commit+=1
                case "terrain chunk build","terrain node build","terrain ground build","terrain render geometry","terrain page","terrain levels","terrain source read","terrain source pieces":found.builds+=1
                // Of the terrain, with a name that is none of its parts: what else ran on the main thread is not its own.
                case:if len(zone.name)>8 && zone.name[:8]=="terrain " {found.other+=1}
                }
            }
            return
        }
        cursor:u64
        pipeline_tick(&w,&resident,&app,settings,view)
        if !testing.expect_value(t,len(resident.sources),1) {return}
        fixed,visual:=resident.stats.fixed,resident.stats.visual
        testing.expect_value(t,fixed.calls,1)
        if threads>0 {testing.expect_value(t,w.data.work[0].mesh.heights.allocator.procedure,runtime.heap_allocator().procedure)}
        testing.expect_value(t,visual,Terrain_Phase_Stats{})
        testing.expectf(t,fixed.urgent>0 && fixed.rounds>0 && fixed.rounds<=fixed.urgent,"%d threads: %d urgent builds in %d rounds",threads,fixed.urgent,fixed.rounds)
        testing.expect_value(t,fixed.meshes,resident.stats.built)
        testing.expect_value(t,fixed.urgent,resident.stats.built)
        testing.expect(t,fixed.vertices>0 && fixed.indices>0)
        testing.expect_value(t,fixed.colliders,u64(len(w.colliders.values)))
        testing.expectf(t,fixed.exact>0 && fixed.coarse>0 && fixed.exact+fixed.coarse==fixed.colliders,"%d threads: %d colliders took every sample and %d the coarse grid, of %d",threads,fixed.exact,fixed.coarse,fixed.colliders)
        testing.expect_value(t,resident.stats.grounds.count,fixed.exact)
        testing.expect_value(t,fixed.taken+fixed.left,0)
        // With workers the call stood waiting; alone it ran every build where it asked for it.
        testing.expectf(t,(fixed.waited>0)==(threads>0) && (fixed.wait_ns>0)==(threads>0),"%d threads: waited %d jobs, %d ns",threads,fixed.waited,fixed.wait_ns)
        builds:=resident.stats.builds
        testing.expect_value(t,builds.count,fixed.urgent)
        testing.expect(t,builds.ran_ns>0 && builds.longest_ns<=builds.ran_ns && builds.longest_ns>0)
        found:=parts(&app,&cursor,zones[:],"terrain fixed")
        testing.expect_value(t,found.other,0)
        testing.expect_value(t,[10]int{found.whole,found.take,found.sources,found.edits,found.choose,found.colliders,found.show,found.ground,found.commit,found.urgent},[10]int{1,1,1,1,1,1,1,1,1,int(fixed.rounds)})
        testing.expect_value(t,found.schedule,int(fixed.rounds)+1)
        if threads>0 {
            // Every build is a zone on the ring of the thread that ran it, the main one included; those no call waits for run meanwhile.
            named:=0
            for thread in 0..<host.profile_threads(&app) {
                since:u64
                count,_,_:=host.profile_read(&app,thread,since,zones[:])
                for zone in zones[:count] {if zone.name=="terrain chunk build" || zone.name=="terrain node build" || zone.name=="terrain ground build" {named+=1}}
            }
            testing.expectf(t,named>=int(builds.count+resident.stats.grounds.count) && found.builds>0,"%d builds named on the rings of %d taken, %d zones of them on the main thread",named,builds.count,found.builds)
        }
        // The frame call of the same frame: nothing chosen, built, waited for or given again.
        pipeline_tick(&w,&resident,&app,settings,view,phase=.Frame)
        testing.expect_value(t,resident.stats.fixed,fixed)
        visual=resident.stats.visual
        testing.expect_value(t,visual,Terrain_Phase_Stats{})
        found=parts(&app,&cursor,zones[:],"terrain visual")
        testing.expect_value(t,found,Parts{})
        // Until it settles: what the jobs made is taken by the calls after, never waited for.
        waited:=resident.stats.fixed.waited
        for _ in 0..<256 {
            // Between calls: no call counts it.
            work_wait(&w.data)
            pipeline_tick(&w,&resident,&app,settings,view)
            idle:=!work_busy(&w.data)
            for &source in resident.sources {if len(source.pending)>0 || len(source.staged)>0 {idle=false}}
            if idle {break}
        }
        fixed=resident.stats.fixed
        testing.expectf(t,fixed.waited==waited,"%d threads: later calls waited for %d jobs",threads,fixed.waited-waited)
        testing.expect_value(t,fixed.meshes,resident.stats.built)
        testing.expect_value(t,fixed.colliders>=64,true)
        testing.expect_value(t,resident.stats.pending,Terrain_Pending{slots=resident.stats.pending.slots})
        found=parts(&app,&cursor,zones[:],"terrain fixed")
        testing.expect_value(t,found.other,0)
        testing.expect_value(t,w.problems.count,0)
    }
}

// Two 64-cell roots share their halo. The larger spans five blocks and the last sample.
// Each job reads the blocks of its own: both run at once when what they read fits
// together in the budget, else in turn, and the source they show holds none.
@(test)
volume_roots_build_together_when_they_fit_and_finish_at_a_cut :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{323,325}
    pipeline_source(t,root,.Volume,{129,9,9},16,id)
    ONE :: (5*BLOCK+1)*9*9
    BOTH :: 2*ONE // each reads the block they share
    Case :: struct {samples:u32,jump,near:bool}
    for c in ([]Case{{BOTH,false,false},{ONE,false,false},{BOTH,true,false},{ONE,true,false},{BOTH,false,true}}) {
        counter:=Terrain_Test_Allocator{owner=runtime.heap_allocator()}
        context.allocator={terrain_test_allocator,&counter}
        assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=128}));defer host.assets_destroy(&assets)
        app:=host.App{assets=&assets,allocator=context.allocator}
        if !testing.expect(t,jobs.system_init(&app.jobs,{threads=2,allocator=runtime.heap_allocator()})) {return}
        defer jobs.system_destroy(&app.jobs)
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        fixed:Terrain_Resident;defer terrain_resident_free(&fixed)
        v:Terrain_Visual;defer terrain_visual_free(&v)
        settings:=Terrain_Settings{resident_distance=30,samples=c.samples}
        view:=core.VIEW_DEFAULT
        view.position,view.size={-300,20,0},{1280,720}
        if c.near {view.position={-55,3,0}}
        source_place(&w,view.position)
        pipeline_owner(&w,id,solid=false)
        terrain_test_tick(&w,&fixed,&app,{playing=true,dt=1.0/60},view,settings)
        // Near the surface the first view waits for near chunks and finishes distant roots across frames.
        if c.near {
            for call in 0..<16 {
                work_wait(&v.data)
                if !testing.expect(t,test_visual(&v,&w,&app,settings,view)) {return}
                // The call that opens the view waits for what is near, not for the distant root.
                building:=0
                for slot in v.data.work {if slot.kind==.Build && !slot.urgent {building+=1}}
                if call==0 {testing.expectf(t,building>0,"the first call waited for every root")}
                if !work_busy(&v.data) && len(v.resident.sources)>0 && len(v.resident.sources[0].pending)==0 {break}
            }
            testing.expect_value(t,w.problems.count,0)
            testing.expect_value(t,v.data.stats.pages_read,0)
            continue
        }
        // This source arrives while the camera is already moving.
        if !testing.expect(t,resident_sync(&v.resident,&w.data,&assets,app.allocator,&w.problems)) {return}
        v.resident.looked=true
        if !testing.expect(t,test_visual(&v,&w,&app,settings,view)) {return}
        if !testing.expect_value(t,len(v.resident.sources),1) {return}
        source:=&v.resident.sources[0]
        roots:=test_rows(&source.chunks)[source.quad.first[source.quad.depth]:]
        if !testing.expect_value(t,len(roots),2) {return}
        for chunk in roots {testing.expect(t,chunk.reach>URGENT_REACH && chunk.urgent)}
        testing.expect(t,roots[0].working)
        testing.expect_value(t,roots[1].working,c.samples!=ONE)
        view.cut=c.jump
        for call in 0..<16 {
            for slot in v.data.work {work_await(&v.data,&app.jobs,&slot.counter)}
            test_visual(&v,&w,&app,settings,view)
            read:=0
            for slot in v.data.work {read+=slot.samples}
            testing.expectf(t,read<=int(c.samples) && source_cost(&v.data.entries[0].source)==0,"call %d: the jobs read %d samples of %d",call,read,c.samples)
            view.cut=false
            if !work_busy(&v.data) && len(source.pending)==0 {break}
        }
        for chunk in roots {testing.expect(t,chunk.shown && chunk.mesh!={})}
        testing.expect_value(t,len(source.pending),0)
        testing.expect_value(t,w.problems.count,0)
        calls:=counter.requests
        for _ in 0..<4 {test_visual(&v,&w,&app,settings,view)}
        testing.expect_value(t,counter.requests,calls)
    }
}

// A streamed Volume with multiple roots whose whole file exceeds
// Terrain_Settings.samples still builds every root without a terrain.budget
// problem. Completed roots release their blocks for the next batch.
@(test)
streamed_volume_roots_reuse_blocks_without_exceeding_sample_budget :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{323,324}
    pipeline_source(t,root,.Volume,{257,33,257},16,id)
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=512}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    testing.expect(t,jobs.system_init(&app.jobs,{threads=2,allocator=runtime.heap_allocator()}))
    defer jobs.system_destroy(&app.jobs)
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    defer work_wait(&w.data)
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    owner:=pipeline_owner(&w,id,solid=false)
    // A 257x33x257 Volume has 16 roots whose combined surface blocks exceed
    // 256 pages, while chunks within 30 m plus one root fit easily.
    settings:=Terrain_Settings{resident_distance=30,samples=256*PAGE_VALUES}
    view:=core.VIEW_DEFAULT
    view.position={0,20,0}
    source_place(&w,view.position)
    for _ in 0..<512 {
        work_wait(&w.data)
        app.stats.frames+=1
        test_step(&w.terrain,core.commands_of(test_world_ref(&w.w)),&resident,&app,&w.problems,settings,{playing=false},{phase=.Fixed},view)
        test_world_settle(&w.w)
        if !work_busy(&w.data) && len(resident.sources)>0 && len(resident.sources[0].pending)==0 {break}
    }
    if !testing.expect_value(t,len(resident.sources),1) {return}
    source:=&resident.sources[0]
    testing.expect_value(t,len(source.pending),0)
    testing.expect(t,core.problem_find(&w.problems,owner,"terrain.budget")==nil,"roots should reuse the sample budget")
    testing.expect_value(t,w.problems.count,0)
    testing.expectf(t,int(w.data.samples)<int(settings.samples),"samples settled well below budget: %d of %d",w.data.samples,settings.samples)
    // Nothing collides: the ground of the editor is asked of the blocks the chunks about the viewer read.
    s:=&w.data.entries[0].source
    point,_,met:=source_ray(s,{3,20,3},{0,-1,0})
    testing.expectf(t,met && abs(point.y)<1e-3 && int(w.data.samples)==source_cost(s),"the ground under the viewer: %v, %v, %d samples of %d",met,point,w.data.samples,source_cost(s))
}

// With no workers in Edit every build finishes before the next is queued.
// It still holds its slot until taken, including when a floor needs one.
@(test)
completed_volume_builds_leave_slots_for_the_ground_under_bodies :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{342,343}
    pipeline_source(t,root,.Volume,{257,17,129},16,id)
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=512}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    pipeline_owner(&w,id)
    peak:=0
    for tick in 0..<16 {
        pipeline_tick(&w,&resident,&app,playing=false,tick=u64(tick))
        held:=0
        for slot in w.data.work {
            if slot.kind==.Solid {held+=1;testing.expect(t,!jobs.pending(&slot.counter))}
        }
        peak=max(peak,held)
    }
    testing.expectf(t,peak>0 && peak<=VOLUME_AHEAD_JOBS,"completed builds took %d of %d ground slots",peak,GROUND_SLOTS)
    testing.expect_value(t,w.problems.count,0)
}

// A dense Volume: solid under a bumpy surface, so every block across it holds values.
@(private="file")
pipeline_hills :: proc(t:^testing.T,root,name:string,samples:[3]int,cells:int,id:base.Asset_Id) {
    source:Source;testing.expect(t,source_make(&source,.Volume,samples,1,cells));defer source_destroy(&source)
    for z in 0..<samples.z {for x in 0..<samples.x {
        for y in 0..<samples.y {source_set(&source,{x,y,z},clamp(f32(y-samples.y/2)-pipeline_bump(x,z),-3,3))}
    }}
    source.revision=1
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    testing.expect_value(t,source_save(&source,fmt.tprintf("%s/%s.terrain",root,name),id,&types),asset.Error.None)
}

// A viewer goes from one Volume to another. What is around it shows in a few
// calls whichever source was listed first and however many roots of the
// others still wait, in Play as out of it. With a budget that the pages
// around one Volume alone almost fill, those of the Volumes left behind make
// room, each shows in turn, nothing exceeds the budget, and once it is still
// a call allocates nothing.
@(test)
the_volume_around_the_viewer_shows_first_and_takes_the_room_of_those_left_behind :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    big,near:=base.Asset_Id{351,1},base.Asset_Id{351,2}
    pipeline_hills(t,root,"big",{513,17,513},8,big)
    pipeline_hills(t,root,"near",{65,17,65},8,near)
    crowd:[4]base.Asset_Id
    for &id,i in crowd {id={352,u64(i+1)};pipeline_hills(t,root,fmt.tprintf("crowd%d",i),{65,17,65},8,id)}
    Case :: struct {name:string,playing:bool,sources:[]base.Asset_Id,apart,reach:f32,samples:u32,stops:[]int,covers,calls:int}
    cases:=[]Case{
        {"far roots first, out of Play",false,{big,near},2000,40,0,{1},8,192},
        {"far roots first, in Play",true,{big,near},2000,40,0,{1},8,192},
        {"budget, out of Play",false,crowd[:],90,300,170_000,{0,1,2,3,0},24,192},
        {"budget, in Play",true,crowd[:],90,300,170_000,{0,1,2,3,0},24,192},
    }
    for c in cases {
        counter:=Terrain_Test_Allocator{owner=runtime.heap_allocator()}
        context.allocator={terrain_test_allocator,&counter}
        assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=4096}));defer host.assets_destroy(&assets)
        app:=host.App{assets=&assets,allocator=context.allocator}
        if !testing.expect(t,jobs.system_init(&app.jobs,{threads=3,allocator=runtime.heap_allocator()})) {return}
        defer jobs.system_destroy(&app.jobs)
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        defer work_wait(&w.data)
        fixed:Terrain_Resident;defer terrain_resident_free(&fixed)
        v:Terrain_Visual;defer terrain_visual_free(&v)
        settings:=Terrain_Settings{resident_distance=c.reach,samples=c.samples,chunks=65536}
        view:=core.VIEW_DEFAULT
        view.size={1280,720}
        for id,i in c.sources {
            place:=core.World_Transform{transform=mm.TRANSFORM_IDENTITY}
            place.position.x=f32(i)*c.apart
            core.add(&w.worlds,pipeline_owner(&w,id,solid=false),place)
        }
        test_world_settle(&w.w)
        data,resident:=&w.data,&fixed
        if c.playing {data,resident=&v.data,&v.resident}
        call :: proc(t:^testing.T,c:^Case,w:^Terrain_Test_World,fixed:^Terrain_Resident,v:^Terrain_Visual,app:^host.App,settings:Terrain_Settings,view:core.View) {
            work_wait(c.playing?&v.data:&w.data)
            app.stats.frames+=1
            app.building=0
            terrain_test_tick(w,fixed,app,{playing=c.playing},view,settings)
            if c.playing {test_visual(v,w,app,settings,view)}
        }
        c:=c
        if c.playing {
            // The game already runs: no call waits for what it shows.
            terrain_test_tick(&w,&fixed,&app,{playing=true,dt=1.0/60},view,settings)
            if !testing.expect(t,resident_sync(resident,&w.data,&assets,app.allocator,&w.problems)) {return}
            resident.looked=true
        }
        for stop in c.stops {
            view.position={f32(stop)*c.apart,4,0}
            source_place(&w,view.position)
            covers,shows,waiting:=-1,-1,0
            for n in 1..=c.calls {
                call(t,&c,&w,&fixed,&v,&app,settings,view)
                testing.expectf(t,int(data.samples)<=int(data.settings.samples),"%s, at %d: %d samples of %d",c.name,stop,data.samples,data.settings.samples)
                if len(resident.owners)<=stop {continue}
                owner:=&resident.owners[stop]
                source:=resident_source_find(resident,owner.source,owner.entity)
                at:=chunk_index(&data_find(data,owner.source).source,{4,1,4})
                if covers<0 && slot_at(&owner.nodes,at).covered {
                    covers=n
                    waiting=len(resident_source_find(resident,resident.owners[0].source,resident.owners[0].entity).pending)
                }
                if slot_at(&owner.nodes,at).visible && slot_at(&source.chunks,at).shown {shows=n;break}
            }
            testing.expectf(t,covers>0 && covers<=c.covers,"%s: source %d covers the viewer in call %d, not in %d",c.name,stop,covers,c.covers)
            if c.samples==0 {testing.expectf(t,waiting>0,"%s: the far roots still wait",c.name)}
            testing.expectf(t,shows>0,"%s: the chunk under the viewer of source %d never shows in %d calls: %v",c.name,stop,c.calls,resident.stats.pending)
        }
        if c.samples==0 {
            testing.expectf(t,app.building>0,"%s: a capture waits for them",c.name)
            continue
        }
        for _ in 0..<512 {
            call(t,&c,&w,&fixed,&v,&app,settings,view)
            if !work_drawing(data) && resident.stats.pending=={} {break}
        }
        testing.expectf(t,resident.stats.pending=={},"%s: %v",c.name,resident.stats.pending)
        for &owner,o in resident.owners {for node,i in test_rows(&owner.nodes)[:owner.quad.first[1]] {testing.expectf(t,node.visible,"%s: chunk %d of source %d does not show",c.name,i,o)}}
        for &problem in core.problems_list(&w.problems) {testing.expectf(t,false,"%s: %s",c.name,core.problem_text(&problem))}
        call(t,&c,&w,&fixed,&v,&app,settings,view)
        requests:=counter.requests
        for _ in 0..<4 {call(t,&c,&w,&fixed,&v,&app,settings,view)}
        testing.expect_value(t,counter.requests,requests)
        testing.expect_value(t,app.building,0)
    }
}

// What a still view costs does not follow how much of the world waits to be
// built nor how far it reaches: while the roots of streamed Volumes
// build, the levels are not chosen again for each piece that comes,
// the directory of a piece that waits for a slot is looked at once, a Volume the
// simulation does not reach collides without being looked at, and of one it
// does only the chunks that may collide are. Once all is built a call
// allocates nothing.
@(test)
a_still_view_over_streamed_volumes_chooses_once_while_their_pieces_arrive :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{351,352}
    pipeline_source(t,root,.Volume,{257,33,257},16,id)
    counter:=Terrain_Test_Allocator{owner=runtime.heap_allocator()}
    context.allocator={terrain_test_allocator,&counter}
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=512}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    if !testing.expect(t,jobs.system_init(&app.jobs,{threads=2,allocator=runtime.heap_allocator()})) {return}
    defer jobs.system_destroy(&app.jobs)
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    fixed:Terrain_Resident;defer terrain_resident_free(&fixed)
    v:Terrain_Visual;defer terrain_visual_free(&v)
    settings:=Terrain_Settings{resident_distance=30,collision_distance=20}
    view:=core.VIEW_DEFAULT
    view.position,view.size={0,20,0},{1280,720}
    source_place(&w,view.position)
    w.simulation.items[0],w.simulation.count={view.position,view.position,0},1
    for x in ([2]f32{0,4000}) {
        core.add(&w.worlds,pipeline_owner(&w,id),core.World_Transform{transform={position={x,0,0},rotation=1,scale=1}})
    }
    test_world_settle(&w.w)
    for _ in 0..<8 {
        work_wait(&w.data)
        terrain_test_tick(&w,&fixed,&app,{playing=true,dt=1.0/60},view,settings)
    }
    if !testing.expect(t,test_visual(&v,&w,&app,settings,view)) {return}
    waited,directories:=0,0
    settled:=false
    chosen:=v.resident.stats.visual.chosen
    for _ in 0..<512 {
        work_wait(&v.data)
        if !testing.expect(t,test_visual(&v,&w,&app,settings,view)) {return}
        waited+=int(v.resident.stats.pending.slots)
        settled=!work_busy(&v.data)
        for &source in v.resident.sources {settled&&=len(source.pending)==0}
        if settled {break}
        for &source in v.resident.sources {for index in source.pending {
            chunk:=slot_at(&source.chunks,index)
            if chunk.surface!=0 && chunk.surface==data_version(data_find(&v.data,source.id),int(index)) {directories+=1}
        }}
    }
    testing.expect(t,settled && v.data.stats.pages_read==0 && v.resident.stats.built>16)
    testing.expectf(t,waited>0 && directories>0,"pieces wait for a slot with their directory known: %d, %d",waited,directories)
    testing.expectf(t,v.resident.stats.visual.chosen-chosen<=2,"%d evaluations of levels for %d pieces",v.resident.stats.visual.chosen-chosen,v.resident.stats.built)
    if !testing.expect_value(t,len(fixed.sources),2) {return}
    for &source in fixed.sources {
        world,_:=core.get(&w.worlds,source.owner)
        far:=world.position.x!=0
        testing.expect_value(t,source.collides,!far)
        looked:=0
        for ground in test_rows(&source.grounds) {looked+=int(ground.seen!=0)}
        testing.expectf(t,(looked==0)==far,"%d nodes of the Volume at %v looked at",looked,source.owner)
    }
    // What collides next is built ahead, and then nothing is asked for.
    for _ in 0..<256 {
        work_wait(&w.data)
        kept:=len(fixed.built)
        terrain_test_tick(&w,&fixed,&app,{playing=true,dt=1.0/60},view,settings)
        if !work_busy(&w.data) && len(fixed.built)==kept {break}
    }
    testing.expect(t,len(fixed.built)>0 && !work_busy(&w.data),"what comes within the collision distance next waits built")
    pass,calls:=v.resident.lod_pass,counter.requests
    for _ in 0..<4 {
        test_visual(&v,&w,&app,settings,view)
        terrain_test_tick(&w,&fixed,&app,{playing=true,dt=1.0/60},view,settings)
    }
    testing.expect_value(t,v.resident.lod_pass,pass)
    testing.expect_value(t,counter.requests,calls)
    for fixed.looks {terrain_test_tick(&w,&fixed,&app,{playing=true,dt=1.0/60},view,settings)}
    looked:=0
    for &source in fixed.sources {
        s:=&data_find(&w.data,source.id).source
        for ground,i in test_rows(&source.grounds)[:source.quad.first[1]] {
            if ground.seen!=fixed.pass {continue}
            looked+=1
            low,high:=node_box(s,&source.quad,s.coarse.ranges,i)
            for axis in 0..<3 {testing.expectf(t,max(low[axis]-view.position[axis],view.position[axis]-high[axis])<=settings.collision_distance*LOD_HYSTERESIS,"chunk %d, %v to %v, cannot collide",i,low,high)}
        }
    }
    testing.expect(t,looked>0)
    testing.expect_value(t,w.problems.count,0)
}

// The rows of what the terrains draw are made again only for the materials
// they show: a mesh that comes or goes and a material of something else, in
// most frames of a game, leave them.
@(test)
only_the_materials_of_a_terrain_make_its_draws_again :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=64}));defer host.assets_destroy(&assets)
    ground,made:=host.assets_material_generate(&assets,asset.MATERIAL_DEFAULTS)
    other,made_too:=host.assets_material_generate(&assets,asset.MATERIAL_DEFAULTS)
    // The table of its layers gives a terrain rows of its own.
    _,derived:=host.assets_material_derive(&assets,host.assets_material_values(&assets,0))
    if !testing.expect(t,made && made_too && derived) {return}
    id:=base.Asset_Id{353,354}
    v:Terrain_Visual
    v.resident.assets=&assets
    append(&v.data.entries,Data_Source{id=id})
    append(&v.resident.sources,Resident_Source{id=id})
    append(&v.resident.owners,Resident_Owner{source=id,drawing=true})
    defer {delete(v.data.entries);delete(v.resident.sources);delete(v.resident.owners)}
    s:=&v.data.entries[0].source
    if !testing.expect(t,source_make(s,.Volume,{9,9,9},1,8)) {return}
    defer source_destroy(s)
    layer:=LAYER_DEFAULT
    layer.material=ground
    testing.expect(t,source_layer_set(s,0,layer))
    testing.expect(t,visual_assets_changed(&v,&assets),"the first draw")
    testing.expect(t,!visual_assets_changed(&v,&assets),"nothing changed")
    info:=asset.MATERIAL_DEFAULTS
    info.roughness=0.25
    Case :: enum {Mesh,Other,Layer,All}
    for case_ in Case {
        before:=[2]u64{assets.revision,assets.structure}
        switch case_ {
        case .Mesh:
            mesh,ok:=host.assets_mesh_generate(&assets,{positions={{0,0,0},{1,0,0},{0,0,1}},indices={0,2,1}})
            testing.expect(t,ok && host.assets_mesh_release(&assets,mesh))
        case .Other: testing.expect(t,host.assets_material_regenerate(&assets,other,info) && host.assets_material_release(&assets,other))
        case .Layer: testing.expect(t,host.assets_material_regenerate(&assets,ground,info))
        case .All:   assets.structure+=1 // changes the log does not hold
        }
        if case_!=.Layer {testing.expectf(t,before!={assets.revision,assets.structure},"%v changes the assets",case_)}
        testing.expectf(t,visual_assets_changed(&v,&assets)==(case_>=.Layer),"%v",case_)
        testing.expectf(t,!visual_assets_changed(&v,&assets),"%v is taken once",case_)
    }
    resident_texture_release(&v.resident,v.resident.sources[0].table)
}

// A root that no budget of samples makes room for holds nothing back: a viewer comes to a Volume of which only
// the root showed, and its detail is built as without the other, in Play as out of it. While anything that fits is still to come a capture
// waits for it (App.building), and for nothing once only what does not fit is left, which the budget reports.
@(test)
a_root_that_never_fits_starves_no_detail_and_holds_no_capture :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    near,far:=base.Asset_Id{361,1},base.Asset_Id{361,2}
    pipeline_hills(t,root,"near",{33,17,33},8,near)
    pipeline_hills(t,root,"far",{65,17,65},8,far)
    NEAR :: 33*17*33
    FAR :: 65*17*65
    Case :: struct {name:string,samples:u32,apart:f32,reported:bool}
    for c in ([]Case{
        {"both fit",NEAR+FAR,300,false},
        {"the far root never fits",NEAR+NEAR/8,300,true},
        {"a near root never fits",NEAR+NEAR/8,60,true},
        {"the far root fits alone",FAR+FAR/64,300,false},
    }) {
        for playing in ([]bool{false,true}) {
            context.allocator=runtime.heap_allocator()
            assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=1024}));defer host.assets_destroy(&assets)
            app:=host.App{assets=&assets,allocator=context.allocator}
            if !testing.expect(t,jobs.system_init(&app.jobs,{threads=3,allocator=runtime.heap_allocator()})) {return}
            defer jobs.system_destroy(&app.jobs)
            w:Terrain_Test_World
            if !terrain_test_world_init(t,&w) {return}
            defer terrain_test_world_free(&w)
            defer work_wait(&w.data)
            fixed:Terrain_Resident;defer terrain_resident_free(&fixed)
            v:Terrain_Visual;defer terrain_visual_free(&v)
            settings:=Terrain_Settings{resident_distance=40,samples=c.samples,chunks=65536}
            view:=core.VIEW_DEFAULT
            view.size={1280,720}
            for id,i in ([]base.Asset_Id{near,far}) {
                place:=core.World_Transform{transform=mm.TRANSFORM_IDENTITY}
                place.position.x=f32(i)*c.apart
                core.add(&w.worlds,pipeline_owner(&w,id,solid=false),place)
            }
            test_world_settle(&w.w)
            data,resident:=&w.data,&fixed
            if playing {data,resident=&v.data,&v.resident}
            ended:=-1
            for x in ([]f32{-200,0}) {
                view.position={x,4,0}
                source_place(&w,view.position)
                ended=-1
                for call in 0..<256 {
                    work_wait(data)
                    app.stats.frames+=1
                    app.building=0
                    terrain_test_tick(&w,&fixed,&app,{playing=playing},view,settings)
                    if playing {test_visual(&v,&w,&app,settings,view)}
                    testing.expectf(t,int(data.samples)<=int(data.settings.samples),"%s: %d samples of %d",c.name,data.samples,data.settings.samples)
                    if len(resident.owners)==2 && app.building==0 {ended=call;break}
                }
                testing.expectf(t,ended>=0,"%s, playing %v, at %v: a capture waits forever: %v",c.name,playing,x,resident.stats.pending)
            }
            shown:=0
            owner:=&resident.owners[0]
            if owner.source!=near {owner=&resident.owners[1]}
            chunks:=test_rows(&owner.nodes)[:owner.quad.first[1]]
            for node in chunks {shown+=int(node.visible)}
            testing.expectf(t,shown==len(chunks),"%s, playing %v: %d of %d chunks of the near Volume show when a capture stops waiting, in call %d: %v",c.name,playing,shown,len(chunks),ended,resident.stats.pending)
            testing.expectf(t,(resident.stats.pending!={})==c.reported && (w.problems.count>0)==c.reported,"%s, playing %v: %v, %d problems",c.name,playing,resident.stats.pending,w.problems.count)
        }
    }
}
