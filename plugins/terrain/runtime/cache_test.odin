package terrain

import "core:testing"
import "mirai:core"
import "mirai:host"
import "mirai:std/base"
import phys "plugins:physics/runtime"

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
prediction_restores_both_sides_of_fixed_chunk_creation :: proc(t:^testing.T) {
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
    terrain_test_write(t,&assets,"source.terrain",&source,id)
    w,stage:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    if !terrain_test_world_init(t,&stage) {return}
    defer terrain_test_world_free(&stage)
    resident:Terrain_Resident
    defer terrain_resident_free(&resident)
    owner:=core.create(&w.entities)
    core.add(&w.transforms,owner,core.TRANSFORM_IDENTITY)
    core.add(&w.terrains,owner,Terrain{source=id,revision=1})
    test_world_settle(&w.w)
    ref:=test_world_ref(&w.w)
    history:core.Prediction_History
    if !testing.expect(t,core.prediction_init(&history,ref.info,2)) {return}
    defer core.prediction_destroy(&history)
    if !testing.expect(t,core.prediction_save(&history,0,ref)) {return}
    core.revisions_moved(w.storage_revisions[:])
    test_step(&w.terrain,core.commands_of(ref),&resident,&app,&w.problems)
    test_world_settle(&w.w)
    if !testing.expect_value(t,len(w.chunks.values),4) {return}
    first:=w.chunks.entities[0]
    if !testing.expect(t,core.prediction_save(&history,1,ref)) {return}
    if !testing.expect(t,core.prediction_restore(&history,0,ref,&stage.w)) {return}
    testing.expect_value(t,len(w.chunks.values),0)
    testing.expect(t,!core.alive(&w.entities,first))
    testing.expect_value(t,len(w.data.entries),0)
    if !testing.expect(t,core.prediction_restore(&history,1,ref,&stage.w)) {return}
    testing.expect_value(t,len(w.chunks.values),4)
    testing.expect_value(t,len(w.data.entries),1)
    testing.expect(t,core.alive(&w.entities,first))
    testing.expect_value(t,w.chunks.values[0].owner,owner)
}

// Start before the source exists in the World. The first brush arrives with
// the source and its drawing jobs finish in later ticks.
@(test)
cold_terrain_replays_a_dig_and_corrects_across_publication :: proc(t:^testing.T) {
    for kind in ([2]Source_Kind{.Heightfield,.Volume}) {
        root:=base.test_folder(t,"terrain")
        assets:host.Assets
        if !testing.expect(t,host.assets_init(&assets,{root=root,capacity=256})) {return}
        defer host.assets_destroy(&assets)
        app:=host.App{assets=&assets,allocator=context.allocator}
        source:Source
        samples:=kind==.Heightfield?[3]int{17,1,17}:[3]int{17,17,17}
        if !testing.expect(t,source_make(&source,kind,samples,1,8)) {return}
        defer source_destroy(&source)
        source.revision=1
        id:=base.Asset_Id{71,72}
        terrain_test_write(t,&assets,"source.terrain",&source,id)
        w,stage:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        if !terrain_test_world_init(t,&stage) {return}
        defer terrain_test_world_free(&stage)
        resident:Terrain_Resident
        defer terrain_resident_free(&resident)
        owner:=core.create(&w.entities)
        core.add(&w.transforms,owner,core.TRANSFORM_IDENTITY)
        core.add(&w.worlds,owner,core.World_Transform{transform={rotation=1,scale=1}})
        core.add(&w.terrains,owner,Terrain{source=id,solid=true})
        w.simulation.count=1
        w.simulation.items[0].position={-4,0,-4}
        w.settings={bodies=64,shapes=64,contacts=64,joints=1,characters=1,hulls=1,meshes=64,heightfields=64}
        test_world_settle(&w.w)
        ref:=test_world_ref(&w.w)
        history:core.Prediction_History
        TICKS :: 6
        if !testing.expect(t,core.prediction_init(&history,ref.info,TICKS)) {return}
        defer core.prediction_destroy(&history)
        trace:=make([]u64,TICKS*(core.copy_marks_count(ref.info)+1))
        defer delete(trace)
        heights:[TICKS]f32
        later:=false
        for pass in 0..<3 {
            if pass>0 && !testing.expect(t,core.prediction_restore(&history,0,ref,&stage.w)) {return}
            for tick in 0..<TICKS {
                if pass==0 && !testing.expect(t,core.prediction_save(&history,tick,ref)) {return}
                core.revisions_moved(w.storage_revisions[:])
                if tick==0 && pass!=2 {
                    brush:=Brush{kind=kind==.Heightfield?.Raise:.Carve,center={-4,0,-4},radius=3,amount=1}
                    testing.expect_value(t,dig(&w.terrain_requests,brush,owner),Edit_Error.None)
                }
                terrain_test_tick(&w,&resident,&app,{playing=true,resimulating=pass!=0,tick=u64(tick),dt=1.0/60})
                hit,ok:=phys.raycast({&w.state},{-4,10,-4},{0,-1,0})
                if !testing.expectf(t,ok,"%v pass %d tick %d had no ground",kind,pass,tick) {return}
                row:=trace[tick*(len(trace)/TICKS):][:len(trace)/TICKS]
                if pass==0 {
                    heights[tick]=hit.point.y
                    if tick>0 && len(resident.history.ticks[tick].draws)>0 {later=true}
                    core.world_state_hash_trace(&w.w,ref.info,row)
                    testing.expect(t,abs(hit.point.y)>0.5)
                } else if pass==1 {
                    _,diff:=core.world_state_hash_trace(&w.w,ref.info,row)
                    if !testing.expectf(t,diff=="" && hit.point.y==heights[tick],
                        "%v tick %d differs at %s, height %v vs %v",kind,tick,diff,hit.point.y,heights[tick]) {return}
                } else {
                    testing.expectf(t,abs(hit.point.y)<0.001,"%v unedited ground at %v",kind,hit.point.y)
                }
            }
            testing.expectf(t,later && core.count(&w.generated)>0,"%v drew chunks after tick zero",kind)
        }
        testing.expect_value(t,w.problems.count,0)
    }
}
