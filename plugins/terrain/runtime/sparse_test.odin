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
distant_empty_volumes_schedule_only_edited_roots :: proc(t:^testing.T) {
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
        testing.expect_value(t,quad_total(&entry.quad),28131)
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
            testing.expect(t,source_set(&data.entries[1].source,{8,8,8},-2))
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
            if frame<8 {testing.expect(t,len(source.chunks.held)<=(frame<4?1:3) && len(source.grounds.held)==0)}
        }
        if frame==0 {
            testing.expect(t,tracking.current_memory_allocated<512*1024)
            fmt.printfln("3 x 28110 setup %v, %d bytes, first cut %d bytes",setup,bytes,tracking.current_memory_allocated)
        }
        if frame>=8 {
            testing.expect(t,r.stats.visited<4096 && len(r.order)<=int(r.stats.visited))
            // Only the one that was edited holds what to look at under its root.
            testing.expect(t,(r.stats.visited>8)==(frame>=12 && frame<16))
            continue
        }
        // The roots, empty, once; that of the edit waits for a slot from then on.
        testing.expect_value(t,r.stats.visited,3)
        testing.expect_value(t,len(r.order),frame==0?3:frame<4?0:1)
        testing.expect_value(t,changed,frame==0?3:0)
    }
    // With the camera still, rewind to before the edit. The brush alone
    // then opens a column through solid or air, up to its circular edge.
    if !testing.expect(t,visual_follow(data,&w.data)) {return}
    data_pending_spread(data,r)
    view:=core.VIEW_DEFAULT
    view.position,view.size=w.streaming.items[0].position,{1280,720}
    entry:=&data.entries[1]
    origin:=source_origin(&entry.source)
    for radius in ([4]f32{0,5,6,0}) {
        focus:=Terrain_Focus{source=entry.id,center=origin+{60,32,60},radius=radius}
        resident_lod(r,data,core.read(&w.worlds),lod_views_of(view,{},nil),core.ref(&w.streaming),core.ref(&w.simulation),data.settings,&w.terrains,&c,&w.problems,false,focus)
        resident_cut(r,data)
        columns:=0
        for i in r.owners[1].visit {if int(i)<entry.quad.first[1] && focus_reaches(focus,node_box(&entry.source,&entry.quad,nil,int(i))) {columns+=int(slot_at(&r.owners[1].nodes,i).cut)}}
        testing.expectf(t,(columns>0)==(radius>0) && columns%entry.quad.tall[0]==0,"a brush of %v m opens %d chunks",radius,columns)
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

// Two of ten layers contain a surface. The directories alone exceed the
// budget, while every surface and the detail around the viewer fit together.
@(test)
sparse_volume_roots_leave_room_for_the_viewer :: proc(t:^testing.T) {
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    data:=&w.data
    data.settings={sources=20,chunks=16384,resident_distance=96,samples=32<<20}
    info:=Source_Info{kind=.Volume,samples={769,641,449},cell=1,chunk_cells=32,layer_count=1,layers={0=LAYER_DEFAULT}}
    for i in 0..<20 {
        e:=core.create(&w.entities)
        entry:=Data_Source{id={991,u64(i+1)},change=1}
        if !testing.expect(t,source_allocate(&entry.source,info)) {return}
        g:=&entry.source.field
        for y in ([2]int{18,22}) {
            testing.expect(t,grid_fill_box(g,{0,y,0},{g.counts.x-1,y,g.counts.z-1},-3,context.allocator))
        }
        if !testing.expect(t,data_chunks_allocate(&entry,context.allocator)) {return}
        append(&data.entries,entry)
        position:=[3]f32{0,0,1000*f32(i)}
        if i==1 {position.z=-1000}
        core.add(&w.worlds,e,core.World_Transform{transform={position=position,rotation=1,scale=1}})
        core.add(&w.terrains,e,Terrain{source=entry.id})
    }
    test_world_settle(&w.w)
    assets:=host.Assets{allocator=context.allocator}
    r:=Terrain_Resident{assets=&assets}
    defer terrain_resident_free(&r)
    c:=Chunk_Tables{ids=core.read(&w.ids)}
    owners_sync(&c,&r,data,&w.terrains,nil,&w.problems)
    for &owner,i in r.owners {owner.far=i>0}
    view:=core.VIEW_DEFAULT
    view.size={1280,720}
    view.far=1500
    source_place(&w,view.position)
    elapsed:time.Duration
    RUNS :: 20
    for frame in 0..=RUNS {
        r.marks+=1
        start:=time.tick_now()
        resident_lod(&r,data,core.read(&w.worlds),lod_views_of(view,{},nil),core.ref(&w.streaming),core.ref(&w.simulation),data.settings,&w.terrains,&c,&w.problems,false)
        resident_cut(&r,data)
        // No free job slots: measure selection and scheduling with the same backlog.
        terrain_schedule(data,&r,.Render,true,&w.problems,&w.terrains)
        if frame>0 {elapsed+=time.tick_since(start)}
    }
    fmt.printfln("16800 roots: %.3f ms, %d visited, %d scheduled",time.duration_milliseconds(elapsed)/RUNS,r.stats.visited,len(r.order))
    testing.expect_value(t,w.problems.count,0)
    testing.expect(t,r.stats.visited<2000 && len(r.order)<2000)
    for &owner,o in r.owners {
        source:=&r.sources[o]
        if o==0 {
            i:=chunk_index(&data.entries[o].source,{12,10,7})
            node:=slot_at(&owner.nodes,i)
            testing.expect(t,node!=nil && node.cut)
        } else if o==1 {
            testing.expect_value(t,len(owner.visit),1)
            testing.expect(t,!slot_at(&source.chunks,owner.visit[0]).urgent)
        } else if !testing.expect(t,len(owner.visit)==1 && len(source.chunks.held)==1) {break}
    }
    // Even when every section loads, only the surface layers take slots.
    owners_sync(&c,&r,data,&w.terrains,nil,&w.problems)
    resident_lod(&r,data,core.read(&w.worlds),lod_views_of(view,{},nil),core.ref(&w.streaming),core.ref(&w.simulation),data.settings,&w.terrains,&c,&w.problems,false)
    testing.expect_value(t,w.problems.count,0)
    testing.expect(t,r.stats.visited<4096 && len(r.owners[19].visit)==1)
    i:=chunk_index(&data.entries[0].source,{12,10,7})
    testing.expect(t,slot_at(&r.owners[0].nodes,i).cut)
}
