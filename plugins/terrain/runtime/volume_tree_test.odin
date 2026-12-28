package terrain

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:testing"
import "mirai:asset"
import "mirai:std/base"
import "mirai:std/geom"

// The bytes a grid takes in memory besides the values of its pages: its
// tables of pages and blocks and its directory.
grid_tables_bytes :: proc "contextless" (g:^Grid($T)) -> int {
    return cap(g.pages)*size_of(Page(T))+cap(g.blocks)*size_of(Page_Block)+cap(g.encoded)*size_of(Page_Encoded)+len(g.top)*size_of(Tile)+len(g.tables)*(size_of([TABLE_SLABS]Tile)+size_of(rawptr))+cap(g.slabs)*size_of([3]i32)
}

// A Volume in memory with rock, caves and a cliff everywhere, as a World holds
// it: its coarse grid, its tree, and what shows of it, no chunk yet.
@(private="file")
Tree_World :: struct {data:Terrain_Data,resident:Terrain_Resident}

@(private="file")
tree_world :: proc(t:^testing.T,w:^Tree_World,samples:[3]int,cells:int) -> bool {
    entry:=Data_Source{id={461,9},change=1}
    s:=&entry.source
    if !testing.expect(t,source_make(s,.Volume,samples,1,cells) && grid_prepare(&s.field,{},samples-1,s.allocator)) {return false}
    for z in 0..<samples.z {for y in 0..<samples.y {for x in 0..<samples.x {
        p:=[3]f32{f32(x),f32(y),f32(z)}
        // Hills with a cliff, and caves some cells wide.
        d:=p.y-f32(samples.y)*0.55-7*math.sin(p.x*0.07)*math.cos(p.z*0.05)-(p.x+p.z>f32(samples.x)?9:0)
        cave:=9*(math.sin(p.x*0.16)*math.cos(p.y*0.13)+math.sin(p.y*0.15)*math.cos(p.z*0.14)+math.sin(p.z*0.17)*math.cos(p.x*0.12)+0.9)
        block_set(&s.field,{x,y,z},clamp(max(d,-cave),-4,4))
    }}}
    grid_settle(&s.field,{},samples-1,s.allocator)
    if !testing.expect(t,data_chunks_allocate(&entry,context.allocator) && coarse_ready(s)) {return false}
    append(&w.data.entries,entry)
    append(&w.resident.owners,Resident_Owner{source=entry.id,quad=entry.quad,sides={0..<SIDES=OWNER_SIDE_NONE}})
    append(&w.resident.sources,Resident_Source{id=entry.id,quad=entry.quad,deep=make([]bool,entry.quad.first[1])})
    held:=&w.resident.sources[0].chunks
    testing.expect(t,slots_init(held,quad_total(&entry.quad),context.allocator))
    for i in 0..<entry.quad.first[1] {slots_hold(held,i)}
    return true
}
@(private="file")
tree_world_free :: proc(w:^Tree_World) {
    for &source in w.resident.sources {delete(source.deep);slots_free(&source.chunks)}
    delete(w.resident.sources);delete(w.resident.owners)
    for &entry in w.data.entries {data_entry_free(&entry)}
    delete(w.data.entries)
}

// The tree of a Volume has every chunk under one root. Whatever pieces of it
// show, chunks beside nodes of any depth, near enough to a viewer to share
// their samples or not, all of them together are one closed surface, vertex
// for vertex, with one normal at each vertex a chunk shares with a node. A
// node takes far fewer triangles than its chunks and stays by their surface.
@(test)
any_cut_of_the_tree_of_a_volume_closes_as_one_surface :: proc(t:^testing.T) {
    Case :: struct {samples:[3]int,cells,depth:int}
    // The last one ends off the points of its coarse grid.
    for c in ([]Case{{{129,65,97},16,3},{{97,65,97},8,4},{{129,65,129},32,2},{{94,59,70},16,3}}) {
        w:Tree_World
        defer tree_world_free(&w)
        if !tree_world(t,&w,c.samples,c.cells) {return}
        s,q:=&w.data.entries[0].source,&w.data.entries[0].quad
        owner,source:=&w.resident.owners[0],&w.resident.sources[0]
        testing.expect_value(t,q.depth,c.depth)
        testing.expect_value(t,quad_total(q)-q.first[q.depth],1)
        for i in 0..<q.first[1] {
            at:=i
            for parent:=quad_parent(q,at);parent>=0;parent=quad_parent(q,at) {at=parent}
            testing.expect_value(t,at,q.first[q.depth])
        }
        mesh:Chunk_Mesh;chunk_mesh_init(&mesh);defer chunk_mesh_destroy(&mesh)
        whole,welded:geom.Mesh_Buffer
        geom.mesh_buffer_init(&whole);defer geom.mesh_buffer_destroy(&whole)
        geom.mesh_buffer_init(&welded);defer geom.mesh_buffer_destroy(&welded)
        state:=u32(1234567)
        full,volume:=0,f32(0)
        for round in 0..<8 {
            next :: proc(state:^u32) -> f32 {state^=state^*1664525+1013904223;return f32(state^>>8)/f32(1<<24)}
            // Every chunk, near; the root alone; then any cut.
            open:=make([]bool,quad_total(q),context.temp_allocator)
            cut:=make([dynamic]int,context.temp_allocator)
            for i:=quad_total(q)-1;i>=0;i-=1 {
                parent:=quad_parent(q,i)
                if parent>=0 && !open[parent] {continue}
                open[i]=i>=q.first[1] && round!=1 && (round==0 || i==quad_total(q)-1 || next(&state)<0.7)
                if !open[i] {append(&cut,i)}
            }
            for &deep in source.deep {deep=false}
            for i in cut {if i<q.first[1] {source.deep[i]=round==0 || next(&state)<0.7}}
            geom.mesh_buffer_clear(&whole)
            normals:=make(map[[3]f32][3]f32,context.temp_allocator)
            coarse,shared:=0,0
            for i in cut {
                chunk:=i<q.first[1]
                beside:Volume_Beside
                if chunk {beside=volume_beside(&w.resident,&w.data,owner,linalg.to_int(chunk_coord(s,i)))}
                coarse+=int(beside!=0)
                testing.expect(t,round>0 || beside==0)
                if !testing.expect(t,chunk?chunk_build(s,chunk_coord(s,i),&mesh,{},{},beside):node_build(s,q,i,{},nil,&mesh)) {return}
                first:=u32(len(whole.positions))
                for p,k in mesh.geometry.positions {
                    // In samples, exact.
                    place:=linalg.round((p+mesh.origin-source_origin(s))*4096)/4096
                    append(&whole.positions,place)
                    if !mesh.locked[k] || !chunk && beside!=0 {continue}
                    if held,found:=normals[place];found {shared+=int(linalg.length(held-mesh.geometry.normals[k])<1e-3)} else {normals[place]=mesh.geometry.normals[k]}
                }
                for index in mesh.geometry.indices {append(&whole.indices,first+index)}
            }
            if !testing.expect(t,geom.mesh_weld(geom.mesh_buffer_view(&whole),0,&welded)) {return}
            topology:=geom.mesh_topology(welded.positions[:],welded.indices[:],by_position=false)
            testing.expectf(t,geom.mesh_topology_is_closed(topology),"%v by %d, round %d: %d pieces, %d chunks beside a node: %v",c.samples,c.cells,round,len(cut),coarse,topology)
            holds:=geom.mesh_volume(welded.positions[:],welded.indices[:])
            triangles:=len(welded.indices)/3
            if round==0 {full,volume=triangles,holds}
            if round==1 {testing.expectf(t,triangles*8<full,"the root takes %d triangles of %d",triangles,full)}
            if round>1 {testing.expect(t,coarse>0 && shared>0)}
            testing.expectf(t,abs(holds-volume)<0.15*volume,"%v by %d, round %d: it holds %v of %v",c.samples,c.cells,round,holds,volume)
            free_all(context.temp_allocator)
        }
    }
}

// A cave far deeper than a Volume once reached: dug across the borders of its
// blocks, kept by its file, read by pages and dug again.
@(test)
a_cave_deeper_than_the_old_limit_is_dug_saved_read_by_pages_and_dug_again :: proc(t:^testing.T) {
    s,paged:Source;defer source_destroy(&s);defer source_destroy(&paged)
    // 512 cells deep: its ground from the middle of the box down.
    if !testing.expect(t,source_make(&s,.Volume,{65,513,65},1,32)) {return}
    g:=&s.field
    blocks:=g.counts.x*g.counts.y*g.counts.z
    held_before:=0
    for page in g.pages {if page.values!=nil {held_before+=1}}
    // A shaft 200 m down from the top of the ground, at a corner of four columns of blocks.
    shaft:=Brush{kind=.Carve,shape=.Capsule,center={0,0,0},delta={0,-200,0},radius=3,amount=1}
    change:=source_edit(&s,shaft)
    if !testing.expect(t,change.error==.None && change.changed) {return}
    from,to:=grid_pages(g,change.low,change.high)
    testing.expect(t,to.y-from.y>=12 && to.x>from.x && to.z>from.z,"the dig crosses blocks along every axis")
    middle:=[3]int{32,256,32}
    testing.expect(t,(source_value(&s,middle-{0,180,0}) or_else 0)>0,"air 180 m down the shaft")
    testing.expect(t,(source_value(&s,middle-{8,180,0}) or_else 0)<0 && (source_value(&s,middle-{0,230,0}) or_else 0)<0,"rock beside it and under it")
    // What it holds: the blocks its surface crosses.
    with_values:=0
    for page in g.pages {if page.values!=nil {with_values+=1}}
    testing.expect(t,with_values>held_before && with_values<blocks,"only the blocks a surface crosses hold values")
    dense:=65*513*65*size_of(f32)
    // The file keeps it, and a source read by pages reads only where it is asked.
    root:=base.test_folder(t,"terrain")
    path:=fmt.tprintf("%s/cave.terrain",root)
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    id:=base.Asset_Id{451,452}
    data,error:=source_bytes(&s,id,&types)
    if !testing.expect_value(t,error,asset.Error.None) {return}
    defer delete(data)
    // Its pages code their distances from the plane of their neighbors: no compressor is needed.
    testing.expectf(t,len(data)<dense/128,"its file takes %d bytes of the %d of every sample",len(data),dense)
    testing.expect_value(t,source_save(&s,path,id,&types),asset.Error.None)
    front:asset.Asset
    if !testing.expect_value(t,asset.asset_load_front(&front,path),asset.Error.None) {return}
    got,ok:=source_read(&paged,&front,&types,pages=path)
    asset.asset_close(&front)
    if !testing.expect(t,ok && got==id) {return}
    testing.expect_value(t,grid_dense(&paged.field),0)
    testing.expect(t,len(paged.field.pages)<=len(g.pages),"it holds no more pages than the one saved")
    low,high:=middle-{12,196,12},middle-{-12,164,-12}
    testing.expect(t,!source_region_held(&paged,low,high) && source_region_read(&paged,low,high))
    same:=true
    for z in low.z..=high.z {for y in low.y..=high.y {for x in low.x..=high.x {same&&=(source_value(&paged,{x,y,z}) or_else 0)==(source_value(&s,{x,y,z}) or_else 0)}}}
    testing.expect(t,same,"the cave reads as it was saved")
    testing.expect(t,grid_dense(&paged.field)<with_values*PAGE_VALUES/2,"the rest of the shaft stays in the file")
    // Dug again down there, and shown: the chunk that deep builds its walls.
    room:=source_edit(&paged,{kind=.Carve,center={0,-180,0},radius=8,amount=1})
    testing.expect(t,room.error==.None && room.changed)
    testing.expect(t,(source_value(&paged,middle-{6,180,0}) or_else 0)>0,"the room is wider than the shaft")
    mesh:Chunk_Mesh;chunk_mesh_init(&mesh);defer chunk_mesh_destroy(&mesh)
    deep:=[3]i32{0,i32((256-180)/32),0}
    region_low,region_high,_:=chunk_pages_region(&paged,chunk_index(&paged,deep))
    testing.expect(t,source_region_read(&paged,region_low,region_high))
    testing.expect(t,chunk_build(&paged,deep,&mesh) && len(mesh.geometry.indices)>0,"the walls of the room")
}

// A Volume far past the old limit costs the blocks its surfaces cross: the
// air over them and the ground under them hold nothing, in memory or in its
// file, and its file gives it back.
@(test)
a_large_volume_holds_and_stores_only_the_blocks_of_its_surfaces :: proc(t:^testing.T) {
    s,loaded:Source;defer source_destroy(&s);defer source_destroy(&loaded)
    if !testing.expect(t,source_make(&s,.Volume,{513,513,513},1,64)) {return}
    testing.expect(t,source_edit(&s,{kind=.Carve,center={100,0,-60},radius=10,amount=1}).changed)
    g:=&s.field
    blocks:=g.counts.x*g.counts.y*g.counts.z
    dense:=513*513*513*size_of(f32)
    // What a table of every block took before, without one value.
    tables_before:=blocks*size_of(Page(f32))
    held:=grid_dense(g)*size_of(f32)
    tables:=grid_tables_bytes(g)
    testing.expectf(t,len(g.pages)<blocks*2/3,"it holds %d pages of its %d blocks",len(g.pages),blocks)
    testing.expectf(t,tables<tables_before && held+tables<dense/4,"values %d, tables %d (%d for every block), every sample %d",held,tables,tables_before,dense)
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    id:=base.Asset_Id{461,462}
    path:=fmt.tprintf("%s/wide.terrain",base.test_folder(t,"terrain"))
    testing.expect_value(t,source_save(&s,path,id,&types),asset.Error.None)
    got,ok:=source_load(&loaded,path,&types)
    if !testing.expect(t,ok && got==id) {return}
    testing.expect(t,grid_equal(&loaded.field,g) && grid_equal(&loaded.weights,&s.weights),"the file gives back every sample")
    testing.expect(t,len(loaded.field.pages)<=len(g.pages) && len(loaded.field.tables)<=len(g.tables),"and holds no more than it had")
    // Saved again it is the same file: what a grid holds of pages of one value does not change it.
    testing.expect(t,grid_prepare(&loaded.field,{4,4,4},{5,5,5},loaded.allocator))
    a,a_error:=source_bytes(&s,id,&types)
    b,b_error:=source_bytes(&loaded,id,&types)
    defer delete(a);defer delete(b)
    testing.expect(t,a_error==.None && b_error==.None && string(a)==string(b))
}
