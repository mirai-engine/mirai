package foliage

import "base:runtime"
import "core:log"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:core"
import "mirai:host"
import gpu "mirai:render"
import render "mirai:engine/render"
import scene "mirai:engine/scene"
import "mirai:std/base"
import "mirai:std/geom"
import mm "mirai:std/math"
import pcg "plugins:pcg/runtime"

// One cell far past the instances of a frame: 200 000 points of three layers
// of different cost, drawn in the scene of a renderer without a device.

BIG_TREES :: 20_000   // a prefab of three parts with a far form
BIG_BUSHES :: 60_000  // a prefab of two parts
BIG_FERNS :: 120_000  // a mesh, filler
BIG_POINTS :: BIG_TREES+BIG_BUSHES+BIG_FERNS
BIG_NEAR :: BIG_TREES*3+BIG_BUSHES*2+BIG_FERNS // batch instances with every layer near

@(private="file")
Big_Fixture :: struct {
    renderer:gpu.Renderer,
    assets:host.Assets,
    app:host.App,
    resident:Foliage_Resident,
    entry:pcg.Pcg_Data_Entry,
    generated:pcg.Pcg_Generated,
    sources:scene.Streaming_Sources,
    problems:^core.Problems,
    id:core.World_Id,
    f:Foliage,
    frames:int,
    worst_ms:f64,     // the longest owner_publish of the frames so far
    worst_staged:int, // the most instances one of them prepared
    short:Short_Memory, // what the foliage asks for memory through
}

// The memory of the foliage of a fixture, its own and that of a frame: what
// its files ask of either goes on to the allocator behind, but the request
// numbered `fail` since it was armed, which is refused, as every one after
// it while `stuck`. Only what the foliage asks for itself counts: a request
// that grows what it holds.
@(private="file")
Short_Memory :: struct {
    asked:int,   // requests of the foliage since it was armed
    fail:int,    // the one refused; -1: none
    stuck:bool,  // and those after it
    refused:int,
    heap,temp:Short_Allocator,
}

@(private="file")
Short_Allocator :: struct {
    backing:runtime.Allocator,
    memory:^Short_Memory,
}

@(private="file")
short_memory :: proc(data:rawptr,mode:runtime.Allocator_Mode,size,alignment:int,old_memory:rawptr,old_size:int,location:=#caller_location) -> ([]byte,runtime.Allocator_Error) {
    a:=cast(^Short_Allocator)data
    m:=a.memory
    grows:=mode==.Alloc || mode==.Alloc_Non_Zeroed || (mode==.Resize || mode==.Resize_Non_Zeroed) && size>old_size
    if grows && m.fail>=0 && strings.contains(location.file_path,"foliage") && !strings.has_suffix(location.file_path,"_test.odin") {
        asked:=m.asked
        m.asked+=1
        if asked==m.fail || m.stuck && asked>m.fail {
            m.refused+=1
            return nil,.Out_Of_Memory
        }
    }
    return a.backing.procedure(a.backing.data,mode,size,alignment,old_memory,old_size,location)
}

// Refuses the request for memory numbered `fail` from now on, and those after it while stuck; -1: none.
@(private="file")
big_short :: proc(f:^Big_Fixture,fail:int,stuck:=false) {
    f.short.asked,f.short.fail,f.short.stuck,f.short.refused=0,fail,stuck,0
}

@(private="file")
big_mesh :: proc(f:^Big_Fixture) -> base.Asset_Id {
    triangle:=[3]geom.Vec3{{0,0,0},{1,0,0},{0,0,1}}
    order:=[3]u32{0,2,1}
    id,made:=host.assets_mesh_generate(&f.assets,{positions=triangle[:],indices=order[:]},options={no_lods=true})
    if !made {return {}}
    corners:=[3]gpu.Mesh_Vertex{{position=triangle[0],normal={0,1,0}},{position=triangle[1],normal={0,1,0}},{position=triangle[2],normal={0,1,0}}}
    handle,added:=gpu.mesh_add(&f.renderer,corners[:],order[:])
    if !added {return {}}
    f.assets.meshes[f.assets.index[id].index].handle=handle
    return id
}

// The owner of the cell {0,0} of a graph, built from its source as it is,
// with no cell yet: trees (layer 1), bushes (2) and ferns (3).
@(private="file")
big_init :: proc(t:^testing.T,f:^Big_Fixture) -> bool {
    f.renderer.allocator=context.allocator
    if !testing.expect(t,gpu.scene_init(&f.renderer)) {return false}
    root:=base.test_folder(t,"foliage-blocks")
    if !testing.expect(t,root!="" && host.assets_init(&f.assets,{root=root,capacity=64})) {return false}
    f.app={allocator=context.allocator,renderer=&f.renderer,assets=&f.assets}
    f.short={fail=-1,heap={context.allocator,&f.short},temp={context.temp_allocator,&f.short}}
    f.id={index=1}
    gpu.scene_world(&f.renderer,render.world_key(f.id))
    f.problems=new(core.Problems)
    f.f=FOLIAGE_DEFAULT
    f.resident=Foliage_Resident{app=&f.app,world=f.id,detail={1,1}}
    f.entry=pcg.Pcg_Data_Entry{id={9,9},epoch=1,loads=1}
    f.entry.source.info.cell_size=64
    mesh,crown:=big_mesh(f),big_mesh(f)
    if !testing.expect(t,mesh!={} && crown!={}) {return false}
    desc,ok:=render.batch_desc(&f.assets,{mesh=mesh})
    if !testing.expect(t,ok) {return false}
    desc.flags={.Casts_Shadow,.Ray_Visible}
    desc.fade_distance,desc.cull_distance=80,100
    desc.object_id=1
    append(&f.resident.owners,Resident_Owner{entity=1,source={9,9},foliage=f.f,epoch=1,loads=1,transform=mm.TRANSFORM_IDENTITY,built=true})
    owner:=&f.resident.owners[0]
    append(&owner.looks,
        Look{layer=1,asset={6,6},prefab=true,scale={1,1},height={1,1},impostor_distance=60,cull_distance=2000,casts_shadow=true,ray_visible=true},
        Look{layer=2,asset={7,7},prefab=true,scale={1,1},height={1,1},cull_distance=100},
        Look{layer=3,asset={8,8},scale={1,1},height={1,1},cull_distance=100,filler=true,span=BIG_FERNS},
    )
    if !testing.expect(t,looks_ids(owner.looks[:],&owner.ids)) {return false}
    lifted:=mm.Mat4(1)
    lifted[3]={0,2,0,1}
    append(&owner.parts,Part_Draw{desc=desc,placement=1,identity=true},Part_Draw{desc=desc,placement=lifted},Part_Draw{desc=desc,placement=lifted})
    append(&owner.parts,Part_Draw{desc=desc,placement=1,identity=true},Part_Draw{desc=desc,placement=lifted})
    append(&owner.parts,Part_Draw{desc=desc,placement=1,identity=true})
    append(&owner.types,Type_Draw{first=0,count=3,far=true,kind=0,reach=100},Type_Draw{first=3,count=2,kind=-1},Type_Draw{first=5,count=1,kind=-1})
    key:=Kind_Key{{6,6},64}
    append(&owner.kinds,key,Kind_Key{},Kind_Key{})
    kind:=new(Resident_Kind,runtime.heap_allocator())
    kind^={key=key,holds=1,made=true,color=1,normal=2,surface=3,crown=crown,albedo={0.2,0.4,0.1}}
    // A crown of 128 triangles, as a tree of a few voxels has.
    kind.crown_positions=make([][3]f32,4*64)
    kind.crown_indices=make([]u32,6*64)
    for q in 0..<64 {
        y,b:=f32(q)*0.06,u32(q*4)
        copy(kind.crown_positions[q*4:],[][3]f32{{-1,y,-1},{1,y,-1},{1,y+0.1,1},{-1,y+0.1,1}})
        copy(kind.crown_indices[q*6:],[]u32{b,b+1,b+2,b,b+2,b+3})
    }
    append(&f.resident.kinds,kind)
    append(&f.generated.graphs,pcg.Generated_Graph{entity=1,cells=make([dynamic]pcg.Generated_Cell)})
    big_source(f,{32,0,32})
    return true
}

@(private="file")
big_destroy :: proc(f:^Big_Fixture) {
    foliage_resident_free(&f.resident)
    pcg.pcg_generated_free(&f.generated)
    free(f.problems)
    host.assets_destroy(&f.assets)
    gpu.scene_destroy(&f.renderer)
}

// The one streaming source, at a place of the world.
@(private="file")
big_source :: proc(f:^Big_Fixture,at:[3]f32) {
    f.sources.items[0]={position=at,ahead=at}
    f.sources.count=1
    f.sources.revision+=1
}

// What the graph places in its cell from now on: every point of each layer
// on a grid of the cell, those of the bushes moved by shift; the point
// numbered `refused` has a scale no batch holds.
@(private="file")
big_place :: proc(f:^Big_Fixture,shift:=f32(0),points:=BIG_POINTS,refused:=-1) {
    graph:=&f.generated.graphs[0]
    if len(graph.cells)==0 {append(&graph.cells,pcg.Generated_Cell{coord={0,0},built=true,placed=make([dynamic]pcg.Placed)})}
    cell:=&graph.cells[0]
    clear(&cell.placed)
    side:=448
    for k in 0..<points {
        layer:=u32(k<BIG_TREES?1:k<BIG_TREES+BIG_BUSHES?2:3)
        first:=layer==1?0:layer==2?BIG_TREES:BIG_TREES+BIG_BUSHES
        at:=[3]f32{f32(k%side)*(64.0/f32(side)),layer==2?shift:0,f32(k/side)*(64.0/f32(side))}
        append(&cell.placed,pcg.Placed{position=at,rotation=1,scale=k==refused?{1e6,1e6,1e6}:{1,1,1},id=u64(layer)<<32|u64(k-first),layer=layer,filler=layer==3})
    }
    cell.revision+=1
    graph.revision+=1
}

// What the graph places in a second cell, {1,0}, from now on: so many ferns.
@(private="file")
big_second :: proc(f:^Big_Fixture,points:int) {
    graph:=&f.generated.graphs[0]
    if len(graph.cells)<2 {append(&graph.cells,pcg.Generated_Cell{coord={1,0},built=true,placed=make([dynamic]pcg.Placed)})}
    cell:=&graph.cells[1]
    clear(&cell.placed)
    for k in 0..<points {
        append(&cell.placed,pcg.Placed{position={64+f32(k%64),0,f32(k/64)*0.5},rotation=1,scale={1,1,1},id=u64(3)<<32|u64(k),layer=3,filler=true})
    }
    cell.revision+=1
    graph.revision+=1
}

// A frame of the foliage of the fixture: how long its owner took and what
// it prepared, instances of every part and crown and impostors.
@(private="file")
big_frame :: proc(f:^Big_Fixture) -> (ms:f64,prepared:int) {
    owner:=&f.resident.owners[0]
    gen:=&f.generated.graphs[0]
    f.resident.instances_left,f.resident.kinds_left=INSTANCES_A_FRAME,KINDS_A_FRAME
    before:=f.resident.stats.instances+f.resident.stats.impostors
    if owner_due(owner,&f.entry,gen,f.f,mm.TRANSFORM_IDENTITY,f.sources.revision,0,f.resident.zones_revision) {
        context.allocator,context.temp_allocator={short_memory,&f.short.heap},{short_memory,&f.short.temp}
        start:=time.tick_now()
        owner_publish(&f.resident,owner,f.f,&f.entry,gen,mm.TRANSFORM_IDENTITY,nil,&f.sources,f.id,&f.app,f.problems)
        ms=time.duration_milliseconds(time.tick_since(start))
    }
    prepared=int(f.resident.stats.instances+f.resident.stats.impostors-before)
    f.frames+=1
    f.worst_ms,f.worst_staged=max(f.worst_ms,ms),max(f.worst_staged,prepared)
    return
}

// Frames until the cell shows what its graph places, at most; -1 past them.
@(private="file")
big_settle :: proc(f:^Big_Fixture,most:=512) -> int {
    for frame in 1..=most {
        big_frame(f)
        if !f.resident.owners[0].pending {return frame}
    }
    return -1
}

// The instances the renderer draws, and those of the blocks it hides.
@(private="file")
big_held :: proc(f:^Big_Fixture) -> (shown,hidden:int) {
    _,shown=gpu.batch_count(&f.renderer)
    for record in f.renderer.scene.batch.records {if record.used && record.staged {hidden+=int(record.count)}}
    return
}

// How far below `from` the first instance stands that a ray down meets.
@(private="file")
big_below :: proc(f:^Big_Fixture,from:[3]f32) -> f32 {
    hit,found:=render.batch_ray(&f.renderer,f.id,from,{0,-1,0},100)
    return found?hit.distance:-1
}

// Over a bush alone, under the lifted parts of the trees.
BIG_OVER_BUSH :: [3]f32{40.2,1.5,20.2}

// A cell far past the instances of a frame is prepared in blocks over
// frames, within the instances of each, and nothing of it shows until all of
// it does, in one frame; a pick of a block names the instance it draws.
@(test)
a_cell_past_the_instances_of_a_frame_is_prepared_within_them_and_shown_whole :: proc(t:^testing.T) {
    f:=new(Big_Fixture);defer free(f)
    if !big_init(t,f) {return}
    defer big_destroy(f)
    owner:=&f.resident.owners[0]
    big_place(f)
    for f.frames<256 {
        big_frame(f)
        shown,hidden:=big_held(f)
        if !owner.pending {break}
        // Its first frame groups its points alone.
        testing.expectf(t,shown==0 && (hidden>0 || f.frames==1),"frame %d shows %d instances of a version of which %d are prepared",f.frames,shown,hidden)
    }
    shown,hidden:=big_held(f)
    testing.expect(t,shown==BIG_NEAR && hidden==0,"every part of every instance shows, and nothing is left hidden")
    testing.expectf(t,f.frames>BIG_NEAR/(INSTANCES_A_FRAME+BLOCK_INSTANCES) && f.worst_staged<=INSTANCES_A_FRAME+BLOCK_INSTANCES,"%d frames, of which one prepared %d instances, of the %d a frame builds",f.frames,f.worst_staged,INSTANCES_A_FRAME)
    stats:=f.resident.stats
    testing.expect(t,stats.instances==BIG_NEAR && stats.impostors==BIG_TREES && stats.frames==u64(f.frames) && stats.cancelled==0)
    cell:=&owner.cells[0]
    for b in cell.batches {
        info,found:=gpu.batch_info(&f.renderer,int(u32(b.handle))-1)
        testing.expect(t,found && info.count<=BLOCK_INSTANCES && !b.hidden)
        // The last instance of the block is that of its layer in the cell, past the blocks before it.
        plant,picked:=foliage_picked(&f.resident,b.handle,info.count-1)
        testing.expect(t,picked && plant.id==u64(b.layer)<<32|u64(int(b.first)+info.count-1),"a pick of a block names its instance")
    }
    log.infof("%d points, %d instances of %d batches and %d impostors, %.1f MiB: %d frames, the longest %.2f ms, at most %d instances a frame",BIG_POINTS,shown,len(cell.batches),stats.impostors,f64(stats.bytes)/(1<<20),f.frames,f.worst_ms,f.worst_staged)
    testing.expect_value(t,f.problems.count,0)
}

// A cell whose graph places one of its layers otherwise keeps what it shows,
// all of it, until the next version shows, all of it: the blocks of the
// layers that stay are the same batches, and only the layer that changed is
// prepared.
@(test)
a_version_shows_whole_and_keeps_the_layers_that_stay :: proc(t:^testing.T) {
    f:=new(Big_Fixture);defer free(f)
    if !big_init(t,f) {return}
    defer big_destroy(f)
    owner:=&f.resident.owners[0]
    big_place(f)
    if !testing.expect(t,big_settle(f)>0) {return}
    before:=make([dynamic]Resident_Batch,context.temp_allocator)
    append(&before,..owner.cells[0].batches[:])
    stats:=f.resident.stats
    f.frames,f.worst_ms,f.worst_staged=0,0,0
    big_place(f,1)
    prepared:=0
    for f.frames<256 {
        big_frame(f)
        if !owner.pending {break}
        shown,hidden:=big_held(f)
        prepared=max(prepared,hidden)
        testing.expect(t,shown==BIG_NEAR && big_below(f,BIG_OVER_BUSH)==1.5,"what the cell showed stays whole while the next version is prepared")
    }
    testing.expect_value(t,prepared,BIG_BUSHES*2)
    shown,hidden:=big_held(f)
    testing.expect(t,shown==BIG_NEAR && hidden==0 && big_below(f,BIG_OVER_BUSH)==0.5,"the next version shows whole")
    testing.expect(t,f.frames>1,"over frames")
    kept:=0
    for b in owner.cells[0].batches {
        same:=false
        for old in before {same||=old.handle==b.handle}
        testing.expectf(t,same==(b.layer!=2),"layer %d, block %d",b.layer,b.first)
        if same {kept+=1}
    }
    testing.expect_value(t,kept,len(before)-2*((BIG_BUSHES+BLOCK_INSTANCES-1)/BLOCK_INSTANCES))
    now:=f.resident.stats
    testing.expect_value(t,now.instances-stats.instances,u64(BIG_BUSHES*2))
    testing.expect_value(t,now.kept-stats.kept,u64(BIG_TREES*3+BIG_FERNS))
    log.infof("a layer of %d of %d points placed otherwise: %d instances prepared and %d kept, %d frames, the longest %.2f ms",BIG_BUSHES,BIG_POINTS,now.instances-stats.instances,now.kept-stats.kept,f.frames,f.worst_ms)
    testing.expect_value(t,f.problems.count,0)
}

// A version whose cell places otherwise again before it shows, or whose
// sources turn back, is let go: its hidden blocks leave the renderer, the
// cell keeps what it shows, and only the last version shows. A block the
// renderer loses refuses its version, a problem, to be prepared again.
@(test)
a_version_outdated_before_it_shows_is_let_go_and_what_showed_stays :: proc(t:^testing.T) {
    f:=new(Big_Fixture);defer free(f)
    if !big_init(t,f) {return}
    defer big_destroy(f)
    owner:=&f.resident.owners[0]
    big_place(f)
    if !testing.expect(t,big_settle(f)>0) {return}
    // Another revision while one is prepared.
    big_place(f,1)
    for _ in 0..<8 {big_frame(f)}
    _,first:=big_held(f)
    big_place(f,2)
    big_frame(f)
    shown,hidden:=big_held(f)
    testing.expect(t,first>INSTANCES_A_FRAME && hidden==0 && shown==BIG_NEAR && big_below(f,BIG_OVER_BUSH)==1.5,"the blocks of the version let go leave, and what showed stays")
    testing.expect_value(t,f.resident.stats.cancelled,u64(1))
    testing.expect(t,big_settle(f)>0 && big_below(f,BIG_OVER_BUSH)<0,"only the last version shows: its bushes are above the ray")
    // The sources leave and turn back before the far version shows: nothing is prepared again.
    stats:=f.resident.stats
    big_source(f,{32,0,332})
    for _ in 0..<4 {big_frame(f)}
    testing.expect(t,owner.cells[0].next.preparing && !owner.cells[0].near[0],"the trees give way to their far form")
    big_source(f,{32,0,32})
    testing.expect(t,big_settle(f)>0)
    now:=f.resident.stats
    shown,hidden=big_held(f)
    testing.expect(t,shown==BIG_NEAR && hidden==0 && now.cancelled==stats.cancelled+1)
    testing.expect_value(t,now.kept-stats.kept,u64(BIG_NEAR))
    testing.expect(t,f.problems.count==0 && now.refused==0,"a version let go for another is no problem")
    // A block the renderer loses.
    big_place(f,3)
    for _ in 0..<8 {big_frame(f)}
    lost:=false
    for b in owner.cells[0].next.batches {if b.hidden && !lost {lost=gpu.batch_remove(&f.renderer,b.handle)}}
    testing.expect(t,lost && big_settle(f)>0)
    shown,hidden=big_held(f)
    testing.expect(t,shown==BIG_NEAR && hidden==0 && f.resident.stats.cancelled==now.cancelled+1 && f.resident.stats.refused==1,"the version is prepared again, whole")
    testing.expect(t,big_problem(f,"foliage.batch"),"the block lost is a problem")
}

// Past the reach of its mesh a layer with a far form shows its impostors and
// the crowns rays meet, in blocks as its mesh, and the other layers stay as
// they are; farther, one crown of the cell takes the place of those crowns.
@(test)
the_far_forms_of_a_layer_are_prepared_in_blocks_and_the_others_stay :: proc(t:^testing.T) {
    f:=new(Big_Fixture);defer free(f)
    if !big_init(t,f) {return}
    defer big_destroy(f)
    owner:=&f.resident.owners[0]
    big_place(f)
    if !testing.expect(t,big_settle(f)>0) {return}
    stats:=f.resident.stats
    f.frames,f.worst_ms,f.worst_staged=0,0,0
    big_source(f,{32,0,332})
    if !testing.expect(t,big_settle(f)>0) {return}
    cell:=&owner.cells[0]
    now:=f.resident.stats
    shown,_:=big_held(f)
    crowns:=0
    for b in cell.batches {if b.role==ROLE_CROWN {crowns+=1}}
    testing.expect_value(t,shown,BIG_TREES+BIG_BUSHES*2+BIG_FERNS)
    testing.expect_value(t,crowns,(BIG_TREES+BLOCK_INSTANCES-1)/BLOCK_INSTANCES)
    testing.expect_value(t,f.resident.impostors.count,BIG_TREES)
    testing.expect(t,now.instances-stats.instances==BIG_TREES && now.impostors-stats.impostors==BIG_TREES && now.kept-stats.kept==BIG_BUSHES*2+BIG_FERNS)
    testing.expect(t,f.worst_staged<=INSTANCES_A_FRAME+BLOCK_INSTANCES)
    log.infof("a layer of %d points turned to its far form: %d crowns and %d impostors prepared, %d instances kept, %d frames, the longest %.2f ms",BIG_TREES,now.instances-stats.instances,now.impostors-stats.impostors,now.kept-stats.kept,f.frames,f.worst_ms)
    // Farther, the crown of the cell.
    stats=now
    f.frames,f.worst_ms,f.worst_staged=0,0,0
    big_source(f,{32,0,1032})
    if !testing.expect(t,big_settle(f)>0) {return}
    now=f.resident.stats
    shown,_=big_held(f)
    // The assets of the fixture have no renderer to take the mesh of the crown, so no batch draws it here.
    testing.expect(t,cell.far && cell.crown!={} && shown==BIG_BUSHES*2+BIG_FERNS,"the crown of the cell in place of a crown an instance")
    testing.expect(t,now.instances==stats.instances && now.impostors==stats.impostors+BIG_TREES && f.resident.impostors.count==BIG_TREES && len(f.resident.impostors.writes)==1,"its impostors stay as they are")
    testing.expect(t,f.frames>BIG_TREES*256*2/CROWN_VERTICES_COST/(2*INSTANCES_A_FRAME),"the crown of the cell is made over frames")
    log.infof("the crown of a cell of %d trees of 128 triangles: %d frames, the longest %.2f ms",BIG_TREES,f.frames,f.worst_ms)
    testing.expect_value(t,f.problems.count,0)
}

// A pick is relative to the block on screen, even after the graph replaced its points.
@(test)
a_pick_follows_the_shown_points_until_their_replacement_shows :: proc(t:^testing.T) {
    f:=new(Big_Fixture);defer free(f)
    if !big_init(t,f) {return}
    defer big_destroy(f)
    w:Foliage_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    e:=core.create(&w.entities)
    core.add(&w.foliages,e,FOLIAGE_DEFAULT)
    core.add(&w.graphs,e,pcg.Pcg_Graph{source={9,9}})
    test_world_settle(&w)
    owner:=&f.resident.owners[0]
    owner.entity,f.generated.graphs[0].entity=e,e
    big_place(f,points=BLOCK_INSTANCES+1)
    if !testing.expect(t,big_settle(f)>0) {return}
    held:=&owner.cells[0]
    handle,kept:=held.batches[0].handle,held.batches[len(held.batches)-1].handle
    _,past:=foliage_picked(&f.resident,handle,BLOCK_INSTANCES)
    testing.expect(t,!past,"the next block belongs to another handle")
    gen:=&f.generated.graphs[0]
    cell:=&gen.cells[0]
    old:=cell.placed[0].id
    cell.placed[0].id=0xfedc_ba98_7654_3210
    cell.placed[1].position.y+=1
    cell.placed[BLOCK_INSTANCES].id+=17
    gen.revision+=1
    cell.revision+=1
    for whole in ([?]bool{false,true}) {
        f.resident.instances_left=whole?10*INSTANCES_A_FRAME:1
        owner.pending,held.stale=true,true
        ready:=cell_prepare(&f.resident,owner,held,cell.placed[:],cell.revision,nil,0,f.id,&f.app,f.problems)
        if !testing.expect(t,ready==whole && held.next.preparing) {return}
        plant,ok:=foliage_picked(&f.resident,handle,0)
        testing.expect(t,ok && plant.id==old,"the original plant is still visible")
        f.resident.epoch,f.resident.structure=render.batches_epoch(&f.renderer),f.assets.structure
        foliage_render(&f.resident,core.ref(&w.data),{},core.ref(&w.marks),core.read(&w.foliages),core.read(&w.graphs),core.read(&w.worlds),nil,core.ref(&f.sources),{foliage=.High},f.id,&f.app,nil,f.problems)
        shown,hidden:=big_held(f)
        testing.expect(t,shown>0 && hidden==0 && !held.next.preparing && !f.resident.work.open,"a missing graph releases all hidden blocks")
    }
    if !testing.expect(t,big_settle(f)>0) {return}
    _,stale:=foliage_picked(&f.resident,handle,0)
    plant,picked:=foliage_picked(&f.resident,owner.cells[0].batches[0].handle,0)
    testing.expect(t,!stale && picked && plant.id==cell.placed[0].id)
    last,found:=foliage_picked(&f.resident,kept,0)
    testing.expect(t,found && last.id==cell.placed[BLOCK_INSTANCES].id,"a retained block now names the replacement point")
}

BIG_SECOND :: 6_000             // ferns of a second cell
BIG_REFUSED :: BIG_TREES+30_000 // a bush past seven blocks of its layer

// Whether the problems of the fixture are one, of a code.
@(private="file")
big_problem :: proc(f:^Big_Fixture,code:string) -> bool {
    return f.problems.count==1 && base.text_equal(f.problems.entries[0].code[:],code)
}

// A version of which the renderer refuses a block, after many of it were
// prepared, shows nothing of it: its hidden blocks leave, the cell keeps the
// batches it showed, and it is a problem. The cell waits before it is
// prepared again, longer each time, so the cells after it take their turn at
// once; what the graph places next is prepared without waiting, and shows whole.
@(test)
a_version_the_renderer_refuses_a_block_of_shows_nothing_and_gives_its_turn :: proc(t:^testing.T) {
    f:=new(Big_Fixture);defer free(f)
    if !big_init(t,f) {return}
    defer big_destroy(f)
    owner:=&f.resident.owners[0]
    big_place(f)
    if !testing.expect(t,big_settle(f)>0) {return}
    before:=make([dynamic]Resident_Batch,context.temp_allocator)
    append(&before,..owner.cells[0].batches[:])
    stats:=f.resident.stats
    // Its bushes move, one of them of a scale no batch holds, and a second cell comes.
    big_place(f,1,refused=BIG_REFUSED)
    big_second(f,BIG_SECOND)
    f.frames=0
    refused,second:=-1,-1
    for f.frames<300 {
        big_frame(f)
        shown,hidden:=big_held(f)
        preparing:=false
        for &cell in owner.cells {preparing||=cell.next.preparing}
        showed:=len(owner.cells)>1 && owner.cells[1].built
        if refused<0 && f.resident.stats.refused>0 {refused=f.frames}
        if second<0 && showed {second=f.frames}
        whole:=shown==BIG_NEAR+(showed?BIG_SECOND:0) && big_below(f,BIG_OVER_BUSH)==1.5
        if !testing.expectf(t,whole && (preparing || hidden==0),"frame %d: %d instances show and %d are hidden",f.frames,shown,hidden) {return}
    }
    testing.expectf(t,refused>2 && second==refused+1,"refused at frame %d, past blocks of several frames; the second cell shows at frame %d",refused,second)
    same:=len(owner.cells[0].batches)==len(before)
    for b,i in owner.cells[0].batches {same&&=i<len(before) && b.handle==before[i].handle}
    testing.expect(t,same,"the cell keeps the batches it showed")
    refusals:=f.resident.stats.refused
    testing.expectf(t,refusals>=3 && refusals<=6 && f.resident.stats.cancelled-stats.cancelled==refusals && owner.cells[0].wait>REFUSED_WAIT,"refused %d times in 300 frames: it is tried again, each time later",refusals)
    testing.expect(t,big_problem(f,"foliage.batch"),"the block refused is a problem")
    // What the graph places next has no such bush.
    big_place(f,1)
    settled:=big_settle(f)
    shown,hidden:=big_held(f)
    testing.expectf(t,settled>0 && settled<=32,"the next version shows after %d frames, without waiting",settled)
    testing.expect(t,shown==BIG_NEAR+BIG_SECOND && hidden==0 && big_below(f,BIG_OVER_BUSH)==0.5,"and shows whole")
    log.infof("a block refused at frame %d of a version of %d points: %d refusals in 300 frames, the cell after it shown at frame %d; the next version whole in %d frames",refused,BIG_POINTS,refusals,second,settled)
}

SHORT_TREES :: BLOCK_INSTANCES+1904 // trees of two blocks

// A frame of a fixture of SHORT_TREES trees whose cell goes from showing
// `was` instances to showing `next`: it shows one or the other, whole, with
// the impostors and the crown of what it shows, and holds no hidden block
// nor crown of a version that is not being prepared.
@(private="file")
short_frame :: proc(t:^testing.T,f:^Big_Fixture,generated,was,next:int,k:int) -> bool {
    big_frame(f)
    shown,hidden:=big_held(f)
    cell:=len(f.resident.owners[0].cells)>0?&f.resident.owners[0].cells[0]:nil
    preparing:=cell!=nil && cell.next.preparing
    crowned:=cell!=nil && cell.crown!={}
    crowns:=len(f.resident.crowns)
    coherent:=(shown==was || shown==next) && (preparing || hidden==0)
    // Far away the trees show no mesh, and rays meet the crown of the cell.
    coherent&&=crowned==(cell!=nil && cell.built && shown==0)
    coherent&&=crowns<=1 && (preparing || crowns==(crowned?1:0)) && f.assets.stats.generated==generated+crowns
    coherent&&=f.resident.impostors.count==(cell!=nil && cell.built?SHORT_TREES:0)
    return testing.expectf(t,coherent,"request %d refused, frame %d: %d instances show (%d or %d), %d hidden, %d impostors, %d crowns of %d meshes",k,f.frames,shown,was,next,hidden,f.resident.impostors.count,crowns,f.assets.stats.generated-generated)
}

// The cell of a fixture goes to what the graph and the sources ask for now,
// with the request for memory numbered k refused on the way: every frame is
// coherent (short_frame), and it ends showing `next`. Whether one was refused.
@(private="file")
short_step :: proc(t:^testing.T,f:^Big_Fixture,generated,was,next:int,k:int,stuck:=0) -> (refused,ok:bool) {
    big_short(f,k,stuck>0)
    for frame in 1..=600 {
        if stuck>0 && frame==stuck+1 {f.short.fail=-1}
        short_frame(t,f,generated,was,next,k) or_return
        if !f.resident.owners[0].pending && frame>stuck {break}
    }
    refused=f.short.refused>0
    f.short.fail=-1
    shown,hidden:=big_held(f)
    ok=testing.expectf(t,!f.resident.owners[0].pending && shown==next && hidden==0,"request %d refused: %d instances show of %d, %d hidden",k,shown,next,hidden)
    return
}

// Whichever request for memory of the foliage is refused while a version of
// a cell is prepared or shown (a table, the scratch of a block, its
// impostors, the crown of the cell or the list that shares it), the cell
// keeps what it showed, whole, nothing of the version stays behind, and the
// version shows whole once the memory is there: from nothing to its meshes,
// from them to the crown of the cell far away, and back.
@(test)
a_version_without_memory_keeps_what_showed_and_shows_whole_once_there_is :: proc(t:^testing.T) {
    requests,refusals:=0,0
    for k:=0;;k+=1 {
        f:=new(Big_Fixture);defer free(f)
        if !big_init(t,f) {return}
        defer big_destroy(f)
        generated:=f.assets.stats.generated
        some:=false
        refused,ok:=false,false
        big_place(f,points=SHORT_TREES)
        if refused,ok=short_step(t,f,generated,0,SHORT_TREES*3,k);!ok {return}
        some||=refused
        big_source(f,{32,0,1032})
        if refused,ok=short_step(t,f,generated,SHORT_TREES*3,0,k);!ok {return}
        some||=refused
        testing.expect(t,f.resident.owners[0].cells[0].far && len(f.resident.crowns)==1)
        big_source(f,{32,0,32})
        if refused,ok=short_step(t,f,generated,0,SHORT_TREES*3,k);!ok {return}
        some||=refused
        testing.expect(t,len(f.resident.crowns)==0 && f.assets.stats.generated==generated,"the crown of the cell goes with its far version")
        refusals+=int(f.resident.stats.refused)
        if !some {break}
        requests=k+1
    }
    testing.expect(t,requests>=8,"the foliage asked for memory of its own")
    // No memory at all for a while: nothing is prepared, and all of it once there is.
    f:=new(Big_Fixture);defer free(f)
    if !big_init(t,f) {return}
    defer big_destroy(f)
    generated:=f.assets.stats.generated
    big_place(f,points=SHORT_TREES)
    if _,ok:=short_step(t,f,generated,0,SHORT_TREES*3,-1);!ok {return}
    big_source(f,{32,0,1032})
    if _,ok:=short_step(t,f,generated,SHORT_TREES*3,0,0,stuck=40);!ok {return}
    testing.expect(t,big_problem(f,"foliage.memory"),"what has no memory is a problem")
    log.infof("%d requests for memory of the foliage refused one at a time over three versions of a cell of %d trees: %d versions let go, each shown whole after",requests,SHORT_TREES,refusals)
}

// The impostors of a version go to the buffer of the world when it shows,
// all of those of its cell in that frame as one write, whatever the frame
// has left to prepare, which they cost what copying them takes; a block the
// cell lets go of without memory to list it has the buffer take all again.
@(test)
the_impostors_of_a_version_go_whole_when_it_shows_and_cost_the_frame :: proc(t:^testing.T) {
    f:=new(Big_Fixture);defer free(f)
    if !big_init(t,f) {return}
    defer big_destroy(f)
    owner:=&f.resident.owners[0]
    d:=&f.resident.impostors
    cell:=Resident_Cell{coord={5,5}}
    defer resident_cell_free(&f.resident,&cell)
    for count,k in ([]int{BIG_TREES,BIG_POINTS,BIG_POINTS}) {
        cell.next={impostors_key=u64(k+1),preparing=true,whole=true}
        if !testing.expect(t,resize(&cell.next.impostors,count)==nil) {return}
        for &g,i in cell.next.impostors {g={position={f32(i%448),0,f32(i/448)},row=1}}
        clear(&d.writes)
        was:=d.count
        f.resident.instances_left=0
        testing.expect(t,!cell_show(&f.resident,owner,&cell,&f.app,f.problems) && cell.next.whole && d.count==was && len(d.writes)==0,"in a frame with instances left")
        f.resident.instances_left=INSTANCES_A_FRAME
        start:=time.tick_now()
        shown:=cell_show(&f.resident,owner,&cell,&f.app,f.problems)
        us:=time.duration_microseconds(time.tick_since(start))
        last:=len(d.writes)>0?d.writes[len(d.writes)-1]:[2]u32{}
        testing.expect(t,shown && d.count==count && int(last[1])==count && d.blocks[cell.impostors-1].first==last[0],"one write of the block of the cell")
        testing.expect_value(t,f.resident.instances_left,INSTANCES_A_FRAME-count/IMPOSTORS_SHOWN_COST)
        log.infof("a version of %d impostors shows in %.0f us: %.1f MiB to the buffer of the world in that frame, %d of the %d instances of the frame",count,us,f64(count*size_of(Impostor_Instance))/(1<<20),count/IMPOSTORS_SHOWN_COST,INSTANCES_A_FRAME)
    }
    // No memory for the list of what the buffer is to take.
    delete(d.writes)
    d.writes=make([dynamic][2]u32,runtime.Allocator{short_memory,&f.short.heap})
    big_short(f,0,true)
    impostors_free(d,&cell.impostors)
    f.short.fail=-1
    testing.expect(t,d.whole && d.count==0 && cell.impostors==0,"the buffer takes all of it again")
    testing.expect_value(t,f.problems.count,0)
}

// At 117 m a full layer is past even its keep distance, and a sparse one
// is within its admission distance. The source need not move to switch.
@(test)
the_first_block_uses_the_density_of_the_points_it_draws :: proc(t:^testing.T) {
    f:=new(Big_Fixture);defer free(f)
    if !big_init(t,f) {return}
    defer big_destroy(f)
    owner:=&f.resident.owners[0]
    owner.looks[0].expected=12
    big_source(f,{32,0,181})
    for count in ([?]int{12,1,12}) {
        big_place(f,points=count)
        if !testing.expect_value(t,big_settle(f),1) {return}
        held:=&owner.cells[0]
        near:=count==1
        testing.expectf(t,held.near[0]==near && held.batches[0].role==(near?ROLE_MESH:ROLE_CROWN),"wrong form at %d points",count)
    }
    testing.expect_value(t,f.problems.count,0)
}
