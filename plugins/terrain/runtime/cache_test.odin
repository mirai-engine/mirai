package terrain

import "core:testing"
import "core:fmt"
import "mirai:asset"
import "mirai:core"
import scene "mirai:engine/scene"
import "mirai:host"
import "mirai:std/base"

// The pages in memory and what counts them come and go as jobs read them, so two runs of a tick may hold
// others: a check of the tick does not read them. An edit it does.
@(test)
loaded_pages_are_not_state_and_edits_are :: proc(t:^testing.T) {
    w:Terrain_Test_World
    if !testing.expect(t,terrain_test_world_init(t,&w)) {return}
    defer test_world_destroy(&w.w)
    info:=test_world_info(&w.w)
    data:=core.world_storage_of(test_world_ref(&w.w),Terrain_Data)
    if !testing.expect(t,data!=nil) {return}
    append(&data.entries,Data_Source{})
    defer {delete(data.entries);data.entries=nil}
    before:=core.world_state_hash(&w.w,info)
    append(&data.entries[0].source.field.blocks,Page_Block{size=9})
    defer delete(data.entries[0].source.field.blocks)
    data.pages_taken+=1
    data.samples+=1024
    data.stats.pages_read+=1
    testing.expect_value(t,core.world_state_hash(&w.w,info),before)
    data.entries[0].change+=1
    testing.expect(t,core.world_state_hash(&w.w,info)!=before)
}

@(test)
prediction_restores_both_sides_of_collision_publication :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=root,capacity=32})) {return}
    defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    source:Source
    if !testing.expect(t,source_make(&source,.Heightfield,{9,1,9},1,4)) {return}
    defer source_destroy(&source)
    source.revision=1
    id:=base.Asset_Id{71,72}
    defer host.app_content_destroy(&app)
    source_set(&source,{4,0,4},2)
    testing.expect_value(t,source_save(&source,fmt.tprintf("%s/source.terrain",root),id,&assets.types),asset.Error.None)
    testing.expect(t,host.assets_scan(&assets))
    w,stage:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    if !terrain_test_world_init(t,&stage) {return}
    defer terrain_test_world_free(&stage)
    resident:Terrain_Resident
    defer terrain_resident_free(&resident)
    owner:=core.create(&w.entities)
    core.add(&w.transforms,owner,core.TRANSFORM_IDENTITY)
    core.add(&w.terrains,owner,Terrain{source=id,solid=true})
    core.add(&w.worlds,owner,core.World_Transform{transform={rotation=1,scale=1}})
    w.streaming.items[0],w.streaming.count={{0,2,0},{0,2,0},0},1
    w.simulation.items[0],w.simulation.count=w.streaming.items[0],1
    w.settings={bodies=64,shapes=64,heightfields=64,volumes=64}
    test_world_settle(&w.w)
    ref:=test_world_ref(&w.w)
    history:core.Prediction_History
    if !testing.expect(t,core.prediction_init(&history,ref.info,5)) {return}
    defer core.prediction_destroy(&history)
    settings:=Terrain_Settings{resident_distance=5}
    visual:Terrain_Visual
    defer terrain_visual_free(&visual)
    view:=core.VIEW_DEFAULT
    view.position,view.size={0,5,0},{1280,720}
    hashes:[5]u64
    content:[5]u32
    first:=core.NONE
    for run in 0..<3 {
        start:=run==2?2:0
        if run>0 && !testing.expect(t,core.prediction_restore(&history,start,ref,&stage.w)) {return}
        for tick in start..<len(hashes) {
            if run==0 {
                host.app_content_adopt(&app)
                content[tick]=host.content_generation(&app)
                core.revisions_moved(w.storage_revisions[:])
                if !testing.expect(t,core.prediction_save(&history,tick,ref)) {return}
            } else {app.content.replay=content[tick]}
            if tick==2 {
                alias:=core.create(&w.entities)
                core.add(&w.terrains,alias,Terrain{source=id})
                core.add(&w.transforms,alias,core.TRANSFORM_IDENTITY)
                test_world_settle(&w.w)
            }
            if tick==0 || tick==3 {
                terrain_requests_serve(&w.terrain_requests,TERRAIN_SETTINGS_DEFAULT,&w.problems)
                testing.expect_value(t,dig(&w.terrain_requests,{kind=.Raise,center={0,0,0},radius=1,amount=1},owner),Edit_Error.None)
            }
            test_step(&w.terrain,core.commands_of(ref),&resident,&app,&w.problems,settings,
                {playing=true,dt=1.0/60,resimulating=run!=0,tick=u64(tick)},view=view,cold=true)
            test_world_settle(&w.w)
            testing.expect_value(t,core.count(&w.chunks)+core.count(&w.generated),0)
            testing.expect_value(t,resident.stats.built,0)
            if tick==0 {
                testing.expect(t,len(w.data.entries)==0 && core.count(&w.grounds)==0 && len(w.terrain_requests.edits.items)==1)
                testing.expect_value(t,w.terrain_requests.edits.changes,u64(1))
            } else {
                if !testing.expect(t,len(w.data.entries)==1 && core.count(&w.grounds)>0) {return}
                if first==core.NONE {first=w.grounds.entities[0]}
                testing.expect_value(t,w.grounds.entities[0],first)
                testing.expect(t,source_paged(&w.data.entries[0].source))
                for marker in w.terrains.values {testing.expect_value(t,marker.revision,tick>=3?u32(3):u32(2))}
            }
            hash:=core.world_state_hash(&w.w,ref.info)
            if run==0 {hashes[tick]=hash} else {testing.expectf(t,hash==hashes[tick],"run %d, tick %d",run,tick)}
            if run==0 && tick>0 {
                testing.expect(t,test_visual(&visual,&w,&app,settings,view))
                testing.expect_value(t,core.world_state_hash(&w.w,ref.info),hash)
            }
        }
        app.content.replay=nil
        if !testing.expect(t,len(visual.resident.sources)>0) {return}
        shown:=0
        for &source in visual.resident.sources {for chunk in test_rows(&source.chunks) {
            if chunk.mesh!={} {shown+=1;testing.expect(t,host.assets_mesh_generated(&assets,chunk.mesh))}
        }}
        testing.expect(t,shown>0,"the live cut survived a multi-tick correction")
    }
    for &problem in core.problems_list(&w.problems) {testing.expectf(t,false,"%s",core.problem_text(&problem))}
}

// A section begins to wait for a terrain, whose source a job reads, joins, or is no longer wanted, all
// between two ticks: a tick run again finds the loads of now, and leaves the World as it did the first
// time, whichever the load, and asks nothing of what waits.
@(test)
a_tick_run_again_does_not_follow_the_sections_that_load_now :: proc(t:^testing.T) {
    TICKS :: 6
    root:=base.test_folder(t,"terrain")
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=root,capacity=32})) {return}
    defer host.assets_destroy(&assets)
    id:=base.Asset_Id{73,74}
    source:Source
    if !testing.expect(t,source_make(&source,.Heightfield,{9,1,9},1,4)) {return}
    defer source_destroy(&source)
    source.revision=1
    testing.expect_value(t,source_save(&source,fmt.tprintf("%s/source.terrain",root),id,&assets.types),asset.Error.None)
    testing.expect(t,host.assets_scan(&assets))
    for joins in ([2]bool{true,false}) {
        app:=host.App{assets=&assets,allocator=context.allocator}
        defer host.app_content_destroy(&app)
        w,stage:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        if !terrain_test_world_init(t,&stage) {return}
        defer terrain_test_world_free(&stage)
        w.settings={bodies=64,shapes=64,heightfields=64,volumes=64}
        resident:Terrain_Resident
        defer terrain_resident_free(&resident)
        ref:=test_world_ref(&w.w)
        history:core.Prediction_History
        if !testing.expect(t,core.prediction_init(&history,ref.info,TICKS)) {return}
        defer core.prediction_destroy(&history)
        job:scene.Load_Job
        job.names=make([dynamic]base.Asset_Id,context.temp_allocator)
        append(&job.names,id)
        loads:scene.Section_Loads
        hashes:[TICKS]u64
        content:[TICKS]u32
        for tick in 0..<TICKS {
            // The frame between two ticks: the waits of the ticks before it are taken.
            waited:=len(core.take(&w.waits.assets))
            testing.expectf(t,waited==(tick==2?1:0),"before tick %d: %d waits",tick,waited)
            switch tick {
            case 1: job.phase,loads.items[0].job=.Waiting,&job
            case 2: host.app_content_adopt(&app)
            case 4:
                loads={}
                if joins {
                    owner:=core.create(&w.entities)
                    core.add(&w.transforms,owner,core.TRANSFORM_IDENTITY)
                    core.add(&w.terrains,owner,Terrain{source=id,solid=true})
                    core.add(&w.worlds,owner,core.World_Transform{transform={rotation=1,scale=1}})
                    test_world_settle(&w.w)
                }
            }
            content[tick]=host.content_generation(&app)
            core.revisions_moved(w.storage_revisions[:])
            if !testing.expect(t,core.prediction_save(&history,tick,ref)) {return}
            // The tick, and again from each tick since the last section change up to it.
            for again in 0..=tick+1 {
                from:=again==0?tick:again-1
                if joins && tick>=4 && from<4 {continue}
                if again>0 && !testing.expect(t,core.prediction_restore(&history,from,ref,&stage.w)) {return}
                for at in from..=tick {
                    if again>0 && app.content!=nil {app.content.replay=content[at]}
                    test_step(&w.terrain,core.commands_of(ref),&resident,&app,&w.problems,{},
                        {playing=true,dt=1.0/60,resimulating=again>0,tick=u64(at)},view=core.VIEW_DEFAULT,cold=true,
                        loads=core.ref(&loads),waits=&w.waits)
                    test_world_settle(&w.w)
                    hash:=core.world_state_hash(&w.w,ref.info)
                    if again==0 {hashes[at]=hash} else {testing.expectf(t,hash==hashes[at],"joins %v, at tick %d back to %d: tick %d differs",joins,tick,from,at)}
                }
                if app.content!=nil {app.content.replay=nil}
            }
        }
        testing.expect_value(t,len(w.data.entries),joins?1:0)
    }
}

@(test)
failed_coverage_keeps_the_previous_selection :: proc(t:^testing.T) {
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    id:=base.Asset_Id{3,4}
    e:=core.create(&w.entities)
    core.add(&w.terrains,e,Terrain{source=id})
    test_world_settle(&w.w)
    pieces:=[2]Ground_Piece{{empty=true},{entity=e,mesh={5,6}}}
    source:=Resident_Source{owner=e,id=id}
    testing.expect(t,slots_init(&source.grounds,2,context.allocator) && slots_hold(&source.grounds,0))
    defer slots_free(&source.grounds)
    copy(source.grounds.blocks[0][:],pieces[:])
    failure:=Failing_Allocator{owner=context.allocator,remaining=0}
    assets:=host.Assets{allocator={failing_allocator,&failure}}
    resident:=Terrain_Resident{assets=&assets}
    append(&resident.sources,source)
    defer delete(resident.sources)
    g:=&w.terrain_ground
    append(&g.cover,Ground_Record{node=9})
    defer coverage_collect(&resident,true)
    for room in 0..=1 {
        failure.remaining=room
        testing.expect(t,!coverage_keep(g,&resident,&w.terrains))
        testing.expect(t,len(g.cover)==1 && g.cover[0].node==9 && len(resident.geometry)==0)
    }
}

@(test)
a_section_fence_releases_unreferenced_terrain_files_but_not_snapshot_pages :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=root,capacity=32})) {return}
    defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator,content_policy=.Sync_Simulation}
    defer host.app_content_destroy(&app)
    source:Source
    if !testing.expect(t,source_make(&source,.Heightfield,{9,1,9},1,4)) {return}
    defer source_destroy(&source)
    ids:[8]base.Asset_Id
    for &id,i in ids {
        id={71,u64(i+1)}
        source_set(&source,{4,0,4},f32(i+1))
        path:=fmt.tprintf("%s/%d.terrain",root,i)
        saved:=source_save(&source,path,id,&assets.types)
        if !testing.expect_value(t,saved,asset.Error.None) {return}
    }
    if !testing.expect(t,host.assets_scan(&assets)) {return}
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    resident:Terrain_Resident
    defer terrain_resident_free(&resident)
    snapshot:Terrain_Data
    defer terrain_data_free(&snapshot)
    e:=core.create(&w.entities)
    core.add(&w.transforms,e,core.TRANSFORM_IDENTITY)
    core.add(&w.terrains,e,Terrain{source=ids[0]})
    test_world_settle(&w.w)
    commands:=core.commands_of(test_world_ref(&w.w))
    for id,i in ids {
        core.edit(&w.terrains,e).source=id
        frame:=core.Frame_Time{phase=.Fixed}
        if i>1 {frame.fence={u64(i),.Section}}
        test_step(&w.terrain,commands,&resident,&app,&w.problems,
                  time={playing=true,tick=u64(i)},frame=frame,cold=true)
        test_world_settle(&w.w)
        if !testing.expect(t,len(w.data.entries)==1 && w.data.entries[0].id==id) {return}
        if i==0 && !testing.expect(t,terrain_data_copy(&snapshot,&w.data)) {return}
        if i==1 {testing.expect(t,len(resident.loads)==2,"replay can still ask for both")}
    }
    testing.expect_value(t,len(resident.loads),1)
    // Each replacement invalidates replay of the earlier generation.
    for revision in 1..=4 {
        source.revision=u32(revision)
        terrain_test_write(t,&assets,"7.terrain",&source,ids[7])
        test_step(&w.terrain,commands,&resident,&app,&w.problems,
                  time={playing=true,tick=u64(len(ids)+revision)},cold=true)
        test_world_settle(&w.w)
        testing.expect_value(t,w.data.entries[0].source.revision,source.revision)
    }
    testing.expect_value(t,len(resident.loads),1)
    s:=&snapshot.entries[0].source
    testing.expect(t,source_region_read(s,{4,0,4},{4,0,4}))
    testing.expect_value(t,source_value(s,{4,0,4}) or_else 0,f32(1))
}
