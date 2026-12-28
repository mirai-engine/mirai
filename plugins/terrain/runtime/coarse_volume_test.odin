package terrain

import "core:fmt"
import "core:math"
import "core:testing"
import "mirai:asset"
import "mirai:std/base"

// Rock with hills, of two layers, the second in a band of height.
@(private="file")
hills :: proc(t:^testing.T,s:^Source,samples:[3]int,cells:int) -> bool {
    if !testing.expect(t,source_make(s,.Volume,samples,0.5,cells) && source_layer_set(s,1,LAYER_DEFAULT) && grid_prepare(&s.field,{},samples-1,s.allocator) && grid_prepare(&s.weights,{},samples-1,s.allocator)) {return false}
    for z in 0..<samples.z {for y in 0..<samples.y {for x in 0..<samples.x {
        d:=f32(y)-f32(samples.y)*0.5-6*math.sin(f32(x)*0.09)*math.cos(f32(z)*0.07)
        block_set(&s.field,{x,y,z},clamp(d*0.5,-2,2))
        if d>-2 {block_set(&s.weights,{x,y,z},weights_pack({1,0,0},{WEIGHT_FULL,0,0}))}
    }}}
    grid_settle(&s.field,{},samples-1,s.allocator)
    grid_settle(&s.weights,{},samples-1,s.allocator)
    return true
}

// The coarse grid of a Volume is that measured from its samples again after
// any edit: digs, ground added, paint and a layer taken away, over the borders
// of its blocks and at its ends. Of a source read by pages the World holds the
// pages it held. A copy keeps the grid it had, and once it takes the
// other back, as a rollback does, both do the same to the last bit.
@(test)
an_edit_leaves_the_coarse_grid_of_a_volume_as_one_measured_again :: proc(t:^testing.T) {
    s,paged,past:Source
    defer source_destroy(&s);defer source_destroy(&paged);defer source_destroy(&past)
    SAMPLES :: [3]int{161,97,150}
    if !hills(t,&s,SAMPLES,16) {return}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    path:=fmt.tprintf("%s/hills.terrain",base.test_folder(t,"terrain"))
    testing.expect_value(t,source_save(&s,path,{471,1},&types),asset.Error.None)
    front:asset.Asset
    if !testing.expect_value(t,asset.asset_load_front(&front,path),asset.Error.None) {return}
    _,read:=source_read(&paged,&front,&types,pages=path,coarse=true)
    asset.asset_close(&front)
    if !testing.expect(t,read && coarse_ready(&paged) && grid_dense(&paged.field)==0) {return}
    same :: proc(a,b:^Source) -> bool {return grid_equal(&a.coarse.heights,&b.coarse.heights) && grid_equal(&a.coarse.weights,&b.coarse.weights)}
    testing.expect(t,source_coarse_build(&s) && same(&s,&paged),"the file holds what its samples give")
    // Only the points beside the surface hold values: the rest of the grid costs nothing.
    testing.expect(t,s.coarse.heights.size==coarse_size(&s) && s.coarse.heights.size==[3]int{21,13,20})
    // Near the distance to the surface, past the band of the samples too.
    down:=block_get(&s.coarse.heights,{10,10,10})-block_get(&s.coarse.heights,{10,8,10})
    testing.expectf(t,abs(down-8)<1.5,"two points of the grid are %v m apart, not 8",down)
    entry:=Data_Source{source=paged};paged={}
    defer paged=entry.source
    edits:=[]Brush{
        {kind=.Carve,center={0,0,0},radius=4,amount=1},
        {kind=.Carve,center={0,-3,1},radius=5,amount=1,blend=1},
        {kind=.Add,center={12,6,-9},radius=5,amount=1,layer=1},
        {kind=.Carve,shape=.Capsule,center={-38,2,-36},delta={30,-9,20},radius=2,amount=1},
        {kind=.Paint,center={5,-4,5},radius=6,amount=1,layer=0},
        {kind=.Carve,center={39,2,36},radius=4,amount=1},
        {kind=.Add,center={-20,14,20},radius=3,amount=0.5},
    }
    again:Source;defer source_destroy(&again)
    for brush,k in edits {
        if k==3 {testing.expect(t,data_source_copy(&past,&s))}
        change:=source_edit(&s,brush)
        if !testing.expectf(t,change.error==.None && change.changed,"edit %d: %v",k,change.error) {return}
        testing.expect(t,source_coarse_update(&s,change.low,change.high))
        testing.expect(t,source_clone(&again,&s) && source_coarse_build(&again))
        testing.expectf(t,same(&s,&again),"edit %d of %v leaves another grid than its samples give",k,brush.kind)
        testing.expect(t,brush_pages_read(&entry,brush,nil))
        source_edit(&entry.source,brush)
        held:=grid_dense(&entry.source.field)+grid_dense(&entry.source.weights)
        testing.expect(t,source_coarse_update(&entry.source,change.low,change.high))
        testing.expect_value(t,grid_dense(&entry.source.field)+grid_dense(&entry.source.weights),held)
        testing.expectf(t,same(&s,&entry.source),"edit %d: the source read by pages holds another grid",k)
        free_all(context.temp_allocator)
    }
    // Back to the third edit, and the rest again.
    testing.expect(t,!same(&s,&past))
    present:Source;defer source_destroy(&present)
    testing.expect(t,data_source_copy(&present,&s) && data_source_copy(&s,&past) && same(&s,&past))
    for brush in edits[3:] {
        change:=source_edit(&s,brush)
        testing.expect(t,source_coarse_update(&s,change.low,change.high))
    }
    testing.expect(t,same(&s,&present) && grid_equal(&s.field,&present.field),"the edits run again give the same grid")
    testing.expect(t,source_layer_remove(&s,0))
    testing.expect(t,source_clone(&again,&s) && source_coarse_build(&again))
    testing.expect(t,same(&s,&again),"the grid without a layer")
}

// A node of a Volume reads no page of its source: from its coarse grid alone
// it is the mesh the whole source gives, of the layers of its surface.
@(test)
the_nodes_of_a_volume_read_no_page :: proc(t:^testing.T) {
    s,paged:Source;defer source_destroy(&s);defer source_destroy(&paged)
    if !hills(t,&s,{257,97,257},32) || !testing.expect(t,source_coarse_build(&s)) {return}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    path:=fmt.tprintf("%s/nodes.terrain",base.test_folder(t,"terrain"))
    testing.expect_value(t,source_save(&s,path,{471,2},&types),asset.Error.None)
    front:asset.Asset
    if !testing.expect_value(t,asset.asset_load_front(&front,path),asset.Error.None) {return}
    _,read:=source_read(&paged,&front,&types,pages=path,coarse=true)
    asset.asset_close(&front)
    if !testing.expect(t,read) {return}
    // Nothing is left to read them from.
    delete(paged.file,paged.allocator);paged.file=""
    whole,part:Chunk_Mesh
    chunk_mesh_init(&whole);defer chunk_mesh_destroy(&whole)
    chunk_mesh_init(&part);defer chunk_mesh_destroy(&part)
    q:=quad_of(&s)
    for i in q.first[1]..<quad_total(&q) {
        low,high:=piece_pages_region(&paged,&q,i)
        testing.expect(t,high.x<low.x)
        if !testing.expect(t,node_build(&s,&q,i,{},nil,&whole) && node_build(&paged,&q,i,{},nil,&part)) {return}
        testing.expect_value(t,base.hash64(geom_bytes(&part)),base.hash64(geom_bytes(&whole)))
        // The top of the ground is of the second layer, whatever is under it.
        for uv,k in part.geometry.uvs {
            if abs(part.geometry.positions[k].y+part.origin.y)>4 {continue}
            share:=part.maps.palette[0]==1?uv.x:part.maps.palette[1]==1?uv.y:0
            if share<0.9 {testing.expectf(t,false,"node %d: vertex %d shows %v of it",i,k,share);break}
        }
    }
    testing.expect(t,len(part.geometry.indices)>0 && grid_dense(&paged.field)==0 && grid_dense(&paged.weights)==0)
}

@(private="file")
geom_bytes :: proc(mesh:^Chunk_Mesh) -> []u8 {
    out:=make([dynamic]u8,context.temp_allocator)
    for list in ([][][3]f32{mesh.geometry.positions[:],mesh.geometry.normals[:]}) {for &v in list {append(&out,..(^[12]u8)(&v)[:])}}
    for &v in mesh.geometry.uvs {append(&out,..(^[8]u8)(&v)[:])}
    return out[:]
}

// A dig changes what nodes past the chunks it touches show, through the grid
// they share. What shows takes every node whose surface changed for one to
// build again, though the World that shows follows the edits alone.
@(test)
a_dig_builds_again_every_node_its_coarse_grid_reaches :: proc(t:^testing.T) {
    entry:=Data_Source{id={471,3},change=1}
    if !hills(t,&entry.source,{257,97,257},32) || !testing.expect(t,data_chunks_allocate(&entry,context.allocator)) {return}
    data,shown:Terrain_Data
    defer terrain_data_free(&data);defer terrain_data_free(&shown)
    data.settings,data.ready=TERRAIN_SETTINGS_DEFAULT,true
    append(&data.entries,entry)
    if !testing.expect(t,visual_follow(&shown,&data)) {return}
    q:=&shown.entries[0].quad
    mesh:Chunk_Mesh;chunk_mesh_init(&mesh);defer chunk_mesh_destroy(&mesh)
    Node :: struct {hash,edits:u64,version:u32}
    look :: proc(t:^testing.T,entry:^Data_Source,mesh:^Chunk_Mesh,out:[]Node) {
        q:=&entry.quad
        for &node,k in out {
            i:=q.first[1]+k
            testing.expect(t,node_build(&entry.source,q,i,{},nil,mesh))
            node={base.hash64(geom_bytes(mesh)),entry.edits[i],data_version(entry,i)}
        }
    }
    before,after:=make([]Node,quad_total(q)-q.first[1]),make([]Node,quad_total(q)-q.first[1])
    defer delete(before);defer delete(after)
    look(t,&shown.entries[0],&mesh,before)
    past:=0
    // By a side of four nodes, inside one, and at a corner, past which most stay.
    for center,dig in ([][3]f32{{-1,1,-2},{17,1,15},{-30,-1,33},{-56,1,-56}}) {
        change:=data_edit(&data,&data.entries[0],{kind=.Carve,center=center,radius=4,amount=1})
        testing.expect(t,change.error==.None && change.changed && visual_follow(&shown,&data))
        look(t,&shown.entries[0],&mesh,after)
        again:=0
        for node,k in after {
            if node.version!=before[k].version {again+=1}
            if node.hash==before[k].hash {continue}
            testing.expectf(t,node.version!=before[k].version,"the dig at %v changes node %d, which shows what it showed",center,q.first[1]+k)
            past+=int(node.edits==before[k].edits)
        }
        if dig==3 {testing.expectf(t,2*again<len(after),"%d nodes of %d are built again",again,len(after))}
        copy(before,after)
        free_all(context.temp_allocator)
    }
    testing.expect(t,past>0,"no node past the chunks of a dig changed")
}
