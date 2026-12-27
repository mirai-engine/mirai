package terrain

import "core:fmt"
import "core:math"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import "mirai:engine/scene"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"
import phys "plugins:physics/runtime"

// A source saved in root: a Heightfield no page of which is uniform, or a Volume half full.
@(private="file")
reach_source :: proc(t:^testing.T,root:string,id:base.Asset_Id,kind:Source_Kind,samples:[3]int) {
    source:Source
    if !testing.expect(t,source_make(&source,kind,samples,1,16)) {return}
    defer source_destroy(&source)
    if kind==.Heightfield {for z in 0..<samples.z {for x in 0..<samples.x {source_set(&source,{x,0,z},f32((x*7+z*3)%5)*0.125)}}}
    source.revision=1
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    testing.expect_value(t,source_save(&source,fmt.tprintf("%s/source.terrain",root),id,&types),asset.Error.None)
}

@(private="file")
reach_owner :: proc(w:^Terrain_Test_World,id:base.Asset_Id,scale:f32=1) -> core.Entity {
    e:=core.create(&w.entities)
    place:=core.TRANSFORM_IDENTITY
    place.scale=scale
    core.add(&w.transforms,e,place)
    core.add(&w.worlds,e,core.World_Transform{transform=mm.Transform(place)})
    core.add(&w.terrains,e,Terrain{source=id,solid=true})
    test_world_settle(&w.w)
    return e
}

// A terrain left to it keeps every chunk while its pages fit in the budget of samples, and past it those
// that fit around a source, at any scale and whatever of it is in memory. A distance given stays, as does
// every chunk when it is below 0.
@(test)
a_terrain_past_its_budget_streams_what_fits_around_a_source :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{371,372}
    reach_source(t,root,id,.Heightfield,{513,1,513})
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=root,capacity=16})) {return}
    defer host.assets_destroy(&assets)
    whole:=0
    Case :: struct {name:string,given:f32,share,scale:f32,streams:bool}
    for c in ([]Case{
        {"fits",0,1,1,false},{"a sample over",0,0.9999,1,true},{"a quarter of it",0,0.25,1,true},{"a quarter, larger",0,0.25,3,true},
        {"next to nothing",0,0.001,1,true},{"given",77,0.25,1,true},{"given, and fits",77,1,1,true},{"every chunk",-1,0.25,1,false},
    }) {
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        e:=reach_owner(&w,id,c.scale)
        if !testing.expect(t,data_ready(&w.data,{},context.allocator)) {return}
        entry:=data_load(&w.data,&assets,id,&w.problems,e)
        if !testing.expect(t,entry!=nil && source_paged(&entry.source)) {return}
        if whole==0 {
            // What it was loaded with counts the pages that stay in the file.
            whole=entry.whole_cost
            testing.expectf(t,whole>=513*513 && source_cost(&entry.source)<whole/2,"%d of %d in memory",source_cost(&entry.source),whole)
            testing.expect(t,source_region_read(&entry.source,{},{512,0,512}))
            testing.expect(t,source_cost(&entry.source)==whole && source_whole_cost(&entry.source)==whole)
        }
        w.data.settings.samples=u32(f32(whole)*c.share+(c.share==1?1:0))
        reach:=settings_reach({resident_distance=c.given},&w.data,&w.terrains,core.read(&w.worlds)).resident_distance
        if c.given!=0 || !c.streams {testing.expectf(t,reach==max(c.given,0),"%s: %v",c.name,reach);continue}
        width:=16*c.scale
        kept:=reach*scene.RESIDENT_KEEP/c.scale
        testing.expectf(t,reach>=width && math.mod(reach,width)==0,"%s: %v m, chunks of %v",c.name,reach,width)
        testing.expectf(t,reach==width || math.PI*kept*kept*f32(whole)/(512*512)<=f32(w.data.settings.samples),"%s: %v m keep more than the budget",c.name,reach)
    }
}

// In Play the ground of a World that does not stream is all there, whatever was built of it, and a tick run
// again over a copy of the World of before finds the same. One that no longer fits, or streams, lets it go.
@(test)
the_ground_in_play_does_not_follow_what_collides :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{375,376}
    reach_source(t,root,id,.Volume,{65,33,65})
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=root,capacity=256})) {return}
    defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    w.settings={bodies=64,shapes=512,contacts=64,joints=1,characters=1,hulls=1,meshes=256,heightfields=1}
    resident:Terrain_Resident
    defer terrain_resident_free(&resident)
    reach_owner(&w,id)
    before:Terrain_Data
    defer terrain_data_free(&before)
    held :: proc(w:^Terrain_Test_World) -> bool {
        s:=&w.data.entries[0].source
        return source_region_held(s,{},s.field.size-1) && int(w.data.samples)==source_cost(s)
    }
    for tick in 0..<4*GROUND_TURN {
        if tick==2 {testing.expect(t,terrain_data_copy(&before,&w.data))}
        terrain_test_tick(&w,&resident,&app,{playing=true,dt=1.0/60,tick=u64(tick)},{},{})
        testing.expectf(t,held(&w),"tick %d: a page is not in memory",tick)
    }
    // Everything is built: nothing reads the pages of the copy again.
    testing.expect(t,terrain_data_copy(&w.data,&before))
    for tick in 2..<6 {
        terrain_test_tick(&w,&resident,&app,{playing=true,dt=1.0/60,tick=u64(tick),resimulating=true},{},{})
        testing.expectf(t,held(&w),"tick %d again: a page is not in memory",tick)
    }
    w.simulation.count=1
    for tick in 6..<6+4*GROUND_TURN {terrain_test_tick(&w,&resident,&app,{playing=true,dt=1.0/60,tick=u64(tick)},{},{resident_distance=16})}
    testing.expect(t,!held(&w),"a World that streams keeps every page")
}

// Volumes with more to collide with than the physics has slots collide around the simulation sources; those that
// fit, and those told a distance or none, as they are told.
@(test)
volumes_past_the_slots_of_the_physics_collide_around_the_simulation :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{373,374}
    reach_source(t,root,id,.Volume,{129,33,129})
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=root,capacity=512})) {return}
    defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    // starves: the ground under what walks finds no slot, as chunks far behind it hold them.
    Case :: struct {name:string,meshes:i32,given:f32,sources:int,limited,starves:bool}
    for c in ([]Case{
        {"with room",256,0,1,false,false},{"without room",32,0,1,true,false},{"nothing to collide around",32,0,0,false,false},
        {"without room, everywhere",32,-1,1,false,true},{"without room, a distance",32,24,1,false,false},
    }) {
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        w.settings={bodies=64,shapes=512,contacts=64,joints=1,characters=1,hulls=1,meshes=c.meshes,heightfields=1}
        resident:Terrain_Resident
        defer terrain_resident_free(&resident)
        owner:=reach_owner(&w,id)
        settings:=Terrain_Settings{collision_distance=c.given}
        tick:=u64(0)
        w.simulation.count=c.sources
        for x in -56..=56 {
            // It stands a while where it starts: the slots there are fill up.
            for _ in 0..<(x==-56?64*GROUND_TURN:2) {
                at:=[3]f32{f32(x),0,8}
                w.simulation.items[0]={position=at,ahead=at}
                terrain_test_tick(&w,&resident,&app,{playing=true,dt=1.0/60,tick=tick},{},settings)
                tick+=1
            }
        }
        testing.expectf(t,(resident.volumes_reach>0)==c.limited,"%s: %v m",c.name,resident.volumes_reach)
        starved:=core.problem_find(&w.problems,owner,"terrain.collider_budget")!=nil
        testing.expectf(t,starved==c.starves,"%s: starved %v, %d colliders",c.name,starved,core.count(&w.grounds))
        if c.sources==0 || c.starves {continue}
        _,under:=phys.raycast(core.ref(&w.state),{56,20,8},{0,-1,0},60)
        testing.expectf(t,under,"%s: no ground under it",c.name)
    }
}

// The finest detail of displaced chunks takes their cells to what their textures tell apart, within what a chunk
// may hold; the one of the settings stays.
@(test)
displaced_chunks_split_to_what_their_cells_need :: proc(t:^testing.T) {
    for c in ([]struct{given:u32,cell:f32,chunk:u32,detail:u8}{
        {0,1,32,3},{0,0.5,32,2},{0,0.25,32,1},{0,0.05,32,1},{0,2,32,3},{0,2,16,4},{0,1,64,2},{0,1,256,1},{2,1,32,2},{4,0.25,256,4},{9,1,32,4},
    }) {testing.expectf(t,displacement_detail_of(c.given,c.cell,c.chunk)==c.detail,"%v: %d",c,displacement_detail_of(c.given,c.cell,c.chunk))}
}

// A source that names no cells takes chunks of those of its neighbors, or larger ones where it would have too
// many; what it names stays.
@(test)
a_source_takes_the_chunks_its_samples_allow :: proc(t:^testing.T) {
    for c in ([]struct{samples:[3]int,cells:int}{
        {{5,1,5},CHUNK_CELLS_AUTO},{{1025,1,1025},CHUNK_CELLS_AUTO},{{SAMPLES_MAX,1,SAMPLES_MAX},CHUNK_CELLS_AUTO},
        {{2049,513,2049},CHUNK_CELLS_AUTO},{{4097,1025,4097},64},{{4097,4097,4097},64},{{8193,4097,8193},128},
    }) {
        cells:=chunk_cells_of(c.samples)
        testing.expectf(t,cells==c.cells,"%v: %d",c.samples,cells)
        testing.expect(t,source_valid({kind=c.samples.y==1?.Heightfield:.Volume,samples={u32(c.samples.x),u32(c.samples.y),u32(c.samples.z)},cell=1,chunk_cells=u32(cells),layer_count=1,layers={0=LAYER_DEFAULT}}))
    }
    source:Source
    defer source_destroy(&source)
    testing.expect(t,source_make(&source,.Heightfield,{65,1,65},1,0) && source.chunk_cells==CHUNK_CELLS_AUTO)
    testing.expect(t,source_make(&source,.Heightfield,{65,1,65},1,8) && source.chunk_cells==8)
    testing.expect(t,!source_make(&source,.Heightfield,{65,1,65},1,2))
}
