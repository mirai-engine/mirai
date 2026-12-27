package terrain

import "core:fmt"
import "core:mem"
import "core:testing"
import "core:time"
import "mirai:asset"
import "mirai:core"
import "mirai:host"
import "mirai:std/base"

@(test)
distant_volumes_schedule_only_their_roots :: proc(t:^testing.T) {
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    data:=&w.data
    data.settings={sources=3,chunks=4096,resident_distance=40}
    for i in 0..<3 {
        e:=core.create(&w.entities)
        entry:=Data_Source{id={981,u64(i+1)},change=1}
        info:=Source_Info{kind=.Volume,samples={417,65,473},cell=1,chunk_cells=8,layer_count=1,layers={0=LAYER_DEFAULT}}
        if !testing.expect(t,source_allocate(&entry.source,info) && data_chunks_allocate(&entry,context.allocator)) {return}
        testing.expect_value(t,quad_total(&entry.quad),28110)
        append(&data.entries,entry)
        core.add(&w.worlds,e,core.World_Transform{transform={position={1000*f32(i),0,0},rotation=1,scale=1}})
        core.add(&w.terrains,e,Terrain{source=entry.id})
    }
    test_world_settle(&w.w)
    v:Terrain_Visual
    defer terrain_data_free(&v.data)
    if !testing.expect(t,visual_follow(&v.data,data)) {return}
    data=&v.data
    for &entry in data.entries {testing.expect_value(t,len(entry.pending),0)}
    tracking:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracking,context.allocator);defer mem.tracking_allocator_destroy(&tracking)
    context.allocator=mem.tracking_allocator(&tracking)
    assets:=host.Assets{allocator=context.allocator}
    r:=&v.resident
    r.assets=&assets
    defer terrain_resident_free(r)
    c:=Chunk_Tables{ids=core.read(&w.ids)}
    start:=time.tick_now()
    owners_sync(&c,r,data,&w.terrains,nil,&w.problems)
    data_pending_spread(data,r)
    bytes:=tracking.current_memory_allocated
    setup:=time.tick_since(start)
    for frame in 0..<24 {
        for &owner in r.owners {owner.drawing=true;clear(&owner.changed)}
        for &source in r.sources {clear(&source.changed)}
        if frame==4 {
            data_mark(&data.entries[1],{changed=true,low={8,8,8},high={8,8,8}})
            data_pending_spread(data,r)
        }
        p:=[3]f32{f32(frame)*0.25,0,1000}
        if frame>=8 && frame<20 {p={1000*f32((frame-8)/4)+f32(frame)*0.25,0,0}}
        source_place(&w,p)
        view:=core.VIEW_DEFAULT
        view.position=p
        view.size={1280,720}
        resident_lod(r,data,core.read(&w.worlds),lod_views_of(view,{},nil),core.ref(&w.streaming),core.ref(&w.simulation),data.settings,&w.terrains,&c,&w.problems,false)
        resident_cut(r,data)
        terrain_schedule(data,r,.Render,true,&w.problems,&w.terrains)
        _,ok:=visual_draws(&v,&assets,frame==0,{},nil,core.read(&w.parents),core.read(&w.worlds),core.read(&w.transforms),nil,{})
        testing.expect(t,ok && len(v.draws)==0)
        changed:=0
        for &source in r.sources {
            changed+=len(source.changed)
            if frame<8 {testing.expect(t,len(source.chunks.held)<=2 && len(source.grounds.held)==0)}
        }
        if frame==0 {
            testing.expect(t,tracking.current_memory_allocated<512*1024)
            fmt.printfln("3 x 28110 setup %v, %d bytes, first cut %d bytes",setup,bytes,tracking.current_memory_allocated)
        }
        if frame>=8 {
            testing.expect(t,r.stats.visited<4096 && len(r.order)<=int(r.stats.visited))
            if frame==8 {testing.expect(t,r.stats.visited>168 && changed>0)}
            if frame==23 {testing.expect_value(t,r.stats.visited,168)}
            continue
        }
        expected:=frame==0?3*7*8:frame==4?1:0
        testing.expect_value(t,r.stats.visited,3*7*8)
        testing.expect_value(t,len(r.order),expected)
        testing.expect_value(t,changed,expected)
    }
    testing.expect(t,r.lod_pass>=4 && w.problems.count==0)
    testing.expect(t,bytes<512*1024)
}

@(test)
streaming_and_digging_a_shared_volume_directory :: proc(t:^testing.T) {
    path:=fmt.tprintf("%s/blocks.terrain",base.test_folder(t,"terrain"))
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    s:Source;defer source_destroy(&s)
    info:=Source_Info{kind=.Volume,samples={961,481,1761},cell=1,chunk_cells=32,layer_count=1,layers={0=LAYER_DEFAULT}}
    if !testing.expect(t,source_allocate(&s,info)) {return}
    g:=&s.field
    for z in 0..<(g.counts.z/SLAB) {for y in 0..<(g.counts.y/SLAB) {for x in 0..<(g.counts.x/SLAB) {
        q:=[3]int{x,y,z}*SLAB
        if !testing.expect(t,grid_fill_box(g,q,q,-3,s.allocator)) {return}
    }}}
    at:=[3]int{8,8,8}
    testing.expect(t,grid_put(g,at,-2,s.allocator))
    if !testing.expect_value(t,source_save(&s,path,{981,4},&types),asset.Error.None) {return}
    front:asset.Asset
    if !testing.expect_value(t,asset.asset_load_front(&front,path),asset.Error.None) {return}
    _,ok:=source_read(&s,&front,&types,pages=path)
    asset.asset_close(&front)
    if !testing.expect(t,ok) {return}
    tracking:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracking,context.allocator);defer mem.tracking_allocator_destroy(&tracking)
    other:Source;defer source_destroy(&other)
    start:=time.tick_now()
    if !testing.expect(t,source_clone(&other,&s,mem.tracking_allocator(&tracking))) {return}
    fmt.printfln("clone %v, %d bytes for %d pages",time.tick_since(start),tracking.current_memory_allocated,len(g.pages))
    testing.expect(t,len(g.pages)==181440 && tracking.current_memory_allocated<128*1024)
    testing.expect(t,source_region_read(&other,at,at) && !source_region_held(&s,at,at))
    testing.expect(t,source_region_read(&s,at,at))
    testing.expect(t,raw_data(g.pages)==raw_data(other.field.pages) && raw_data(g.blocks)==raw_data(other.field.blocks))
    snapshot:Source;defer source_destroy(&snapshot)
    if !testing.expect(t,data_source_copy(&snapshot,&other)) {return}
    left,_:=source_pages_leave(&other,returning=true)
    testing.expect(t,left==1 && source_region_held(&snapshot,at,at) && !source_region_held(&other,at,at))
    testing.expect(t,data_source_copy(&other,&snapshot) && grid_value(&other.field,at)==-2)
    change:=source_edit(&other,{kind=.Carve,center=source_point(&s,at),radius=2,amount=1})
    testing.expect(t,change.changed && grid_value(g,at)==-2 && grid_value(&other.field,at)>0)
    testing.expect(t,raw_data(g.pages)!=raw_data(other.field.pages))
    source_destroy(&s)
    testing.expect(t,grid_value(&snapshot.field,at)==-2)
    testing.expect(t,data_source_copy(&other,&snapshot) && grid_value(&other.field,at)==-2)
}

// Assertions over the full tree include the zero state of untouched nodes.
@(private)
test_rows :: proc(s:^Slots($T)) -> []^T {
    rows:=make([]^T,s.count,context.temp_allocator)
    empty:=new(T,context.temp_allocator)
    for &row,i in rows {
        row=slot_at(s,i)
        if row==nil {row=empty}
    }
    return rows
}
