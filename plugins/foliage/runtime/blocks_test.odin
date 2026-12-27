package foliage

import "base:runtime"
import "core:log"
import "core:mem"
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

// The owner of cell {0,0} of a graph, with no cell yet: trees (layer 1),
// bushes (2) and ferns (3).
@(private="file")
big_init :: proc(t:^testing.T,f:^Big_Fixture) -> bool {
    f.renderer.allocator=context.allocator
    if !testing.expect(t,gpu.scene_init(&f.renderer)) {return false}
    root:=base.test_folder(t,"foliage-blocks")
    if !testing.expect(t,root!="" && host.assets_init(&f.assets,{root=root,capacity=64})) {return false}
    f.app={allocator=context.allocator,renderer=&f.renderer,assets=&f.assets}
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
    append(&owner.types,Type_Draw{first=0,count=3,far=true,kind=0,reach=mesh_reach(owner,100)},Type_Draw{first=3,count=2,kind=-1},Type_Draw{first=5,count=1,kind=-1})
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

@(private="file")
big_source :: proc(f:^Big_Fixture,at:[3]f32) {
    f.sources.items[0]={position=at,ahead=at}
    f.sources.count=1
    f.sources.revision+=1
}

// Places trees, bushes and ferns on a cell grid, with bushes lifted by shift;
// point `refused` gets a scale no batch holds.
@(private="file")
big_place_layers :: proc(f:^Big_Fixture,trees,bushes,ferns:int,shift:=f32(0),refused:=-1) {
    graph:=&f.generated.graphs[0]
    if len(graph.cells)==0 {append(&graph.cells,pcg.Generated_Cell{coord={0,0},built=true,placed=make([dynamic]pcg.Placed)})}
    cell:=&graph.cells[0]
    clear(&cell.placed)
    total:=trees+bushes+ferns
    side:=448
    for k in 0..<total {
        layer:=u32(k<trees?1:k<trees+bushes?2:3)
        first:=layer==1?0:layer==2?trees:trees+bushes
        at:=[3]f32{f32(k%side)*(64.0/f32(side)),layer==2?shift:0,f32(k/side)*(64.0/f32(side))}
        append(&cell.placed,pcg.Placed{position=at,rotation=1,scale=k==refused?{1e6,1e6,1e6}:{1,1,1},id=u64(layer)<<32|u64(k-first),layer=layer,filler=layer==3})
    }
    cell.revision+=1
    graph.revision+=1
}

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

@(private="file")
big_frame :: proc(f:^Big_Fixture) -> (ms:f64,prepared:int) {
    owner:=&f.resident.owners[0]
    gen:=&f.generated.graphs[0]
    f.resident.instances_left,f.resident.kinds_left=INSTANCES_A_FRAME,KINDS_A_FRAME
    before:=f.resident.stats.instances+f.resident.stats.impostors
    if owner_due(owner,&f.entry,gen,f.f,mm.TRANSFORM_IDENTITY,f.sources.revision,0,f.resident.zones_revision) {
        start:=time.tick_now()
        owner_publish(&f.resident,owner,f.f,&f.entry,gen,mm.TRANSFORM_IDENTITY,{},&f.sources,f.id,&f.app,f.problems)
        ms=time.duration_milliseconds(time.tick_since(start))
    }
    prepared=int(f.resident.stats.instances+f.resident.stats.impostors-before)
    f.frames+=1
    f.worst_ms,f.worst_staged=max(f.worst_ms,ms),max(f.worst_staged,prepared)
    return
}

@(private="file")
big_settle :: proc(f:^Big_Fixture,most:=512) -> int {
    for frame in 1..=most {
        big_frame(f)
        if !f.resident.owners[0].pending {return frame}
    }
    return -1
}

@(private="file")
big_held :: proc(f:^Big_Fixture) -> (shown,hidden:int) {
    _,shown=gpu.batch_count(&f.renderer)
    for record in f.renderer.scene.batch.records {if record.used && record.staged {hidden+=int(record.count)}}
    return
}

@(private="file")
big_below :: proc(f:^Big_Fixture,from:[3]f32) -> f32 {
    hit,found:=render.batch_ray(&f.renderer,f.id,from,{0,-1,0},100)
    return found?hit.distance:-1
}

@(private="file")
big_problem :: proc(f:^Big_Fixture,code:string) -> bool {
    return f.problems.count==1 && base.text_equal(f.problems.entries[0].code[:],code)
}

// Over a bush alone, under the lifted parts of the trees (at 200k layout).
BIG_OVER_BUSH :: [3]f32{40.2,1.5,20.2}

// One 200k-point cell is prepared in bounded blocks over frames, shows whole
// with stable picks, then replaces only the changed layer while keeping the
// intact layers' batches and visible state until swap.
@(test)
a_large_cell_prepares_in_blocks_shows_whole_and_keeps_intact_layers :: proc(t:^testing.T) {
    f:=new(Big_Fixture);defer free(f)
    if !big_init(t,f) {return}
    defer big_destroy(f)
    owner:=&f.resident.owners[0]
    big_place_layers(f,BIG_TREES,BIG_BUSHES,BIG_FERNS)
    for f.frames<256 {
        big_frame(f)
        shown,hidden:=big_held(f)
        if !owner.pending {break}
        testing.expectf(t,shown==0 && (hidden>0 || f.frames==1),"frame %d shows %d instances of a version of which %d are prepared",f.frames,shown,hidden)
    }
    shown,hidden:=big_held(f)
    testing.expect(t,shown==BIG_NEAR && hidden==0,"every part of every instance shows, and nothing is left hidden")
    testing.expectf(t,f.frames>BIG_NEAR/(INSTANCES_A_FRAME+BLOCK_INSTANCES) && f.worst_staged<=INSTANCES_A_FRAME+BLOCK_INSTANCES,"%d frames, worst %d instances",f.frames,f.worst_staged)
    stats:=f.resident.stats
    testing.expect(t,stats.instances==BIG_NEAR && stats.impostors==BIG_TREES && stats.frames==u64(f.frames) && stats.cancelled==0)
    cell:=&owner.cells[0]
    for b in cell.batches {
        info,found:=gpu.batch_info(&f.renderer,int(u32(b.handle))-1)
        testing.expect(t,found && info.count<=BLOCK_INSTANCES && !b.hidden)
        plant,picked:=foliage_picked(&f.resident,b.handle,info.count-1)
        testing.expect(t,picked && plant.id==u64(b.layer)<<32|u64(int(b.first)+info.count-1),"a pick of a block names its instance")
    }
    log.infof("%d points, %d instances of %d batches and %d impostors, %.1f MiB: %d frames, worst %.2f ms, max %d/frame",BIG_POINTS,shown,len(cell.batches),stats.impostors,f64(stats.bytes)/(1<<20),f.frames,f.worst_ms,f.worst_staged)

    // Move only the bush layer: trees and ferns keep their existing batches.
    before:=make([dynamic]Resident_Batch,context.temp_allocator)
    append(&before,..cell.batches[:])
    f.frames,f.worst_ms,f.worst_staged=0,0,0
    big_place_layers(f,BIG_TREES,BIG_BUSHES,BIG_FERNS,shift=1)
    prepared:=0
    for f.frames<256 {
        big_frame(f)
        if !owner.pending {break}
        shown,hidden=big_held(f)
        prepared=max(prepared,hidden)
        testing.expect(t,shown==BIG_NEAR && big_below(f,BIG_OVER_BUSH)==1.5,"previous version stays whole while preparing")
    }
    testing.expect_value(t,prepared,BIG_BUSHES*2)
    shown,hidden=big_held(f)
    testing.expect(t,shown==BIG_NEAR && hidden==0 && big_below(f,BIG_OVER_BUSH)==0.5,"replacement shows whole")
    testing.expect(t,f.frames>1,"spread across frames")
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
    testing.expect_value(t,f.problems.count,0)
}

// A version superseded before it shows, reversed by camera movement, or losing
// a staged block keeps what showed whole and leaves no hidden blocks behind.
@(test)
a_version_outdated_before_it_shows_is_let_go_and_what_showed_stays :: proc(t:^testing.T) {
    f:=new(Big_Fixture);defer free(f)
    if !big_init(t,f) {return}
    defer big_destroy(f)
    owner:=&f.resident.owners[0]
    trees,bushes,ferns:=6_000,10_000,6_000
    near_total:=trees*3+bushes*2+ferns
    big_place_layers(f,trees,bushes,ferns)
    if !testing.expect(t,big_settle(f)>0) {return}
    // Ray over the middle of the bush band, away from trees and ferns.
    bush_at:=f.generated.graphs[0].cells[0].placed[trees+bushes/2].position+{0.2,1.5,0.2}
    testing.expect_value(t,big_below(f,bush_at),f32(1.5))

    // Another revision while one is prepared.
    big_place_layers(f,trees,bushes,ferns,shift=1)
    for _ in 0..<2 {big_frame(f)}
    _,first:=big_held(f)
    big_place_layers(f,trees,bushes,ferns,shift=2)
    big_frame(f)
    shown,hidden:=big_held(f)
    testing.expect(t,first>0 && hidden==0 && shown==near_total && big_below(f,bush_at)==1.5,"discarded blocks leave, visible version stays")
    testing.expect_value(t,f.resident.stats.cancelled,u64(1))
    testing.expect(t,big_settle(f)>0 && big_below(f,bush_at)<0,"only the last version shows")

    // Sources leave and return before the far version shows: held layer stays true until swap.
    stats:=f.resident.stats
    big_source(f,{32,0,332})
    big_frame(f)
    testing.expect(t,owner.cells[0].next.preparing && owner.cells[0].layers[0].near && !owner.cells[0].next.layers[0].near,"live cell stays near while far replacement prepares")
    big_source(f,{32,0,32})
    testing.expect(t,big_settle(f)>0)
    now:=f.resident.stats
    shown,hidden=big_held(f)
    testing.expect(t,shown==near_total && hidden==0 && now.cancelled==stats.cancelled+1)
    testing.expect_value(t,now.kept-stats.kept,u64(near_total))
    testing.expect(t,f.problems.count==0 && now.refused==0,"superseded version is not a problem")

    // A block lost in the renderer refuses the version and retries whole.
    big_place_layers(f,trees,bushes,ferns,shift=3)
    for _ in 0..<2 {big_frame(f)}
    lost:=false
    for b in owner.cells[0].next.batches {if b.hidden && !lost {lost=gpu.batch_remove(&f.renderer,b.handle)}}
    testing.expect(t,lost && big_settle(f)>0)
    shown,hidden=big_held(f)
    testing.expect(t,shown==near_total && hidden==0 && f.resident.stats.cancelled==now.cancelled+1 && f.resident.stats.refused==1,"version retries whole")
    testing.expect(t,big_problem(f,"foliage.batch"),"lost block is reported")
}

// Far forms (impostors + instance crowns, then cell crown) prepare in blocks
// while other layers stay intact; impostor swap waits for frame budget and
// charges IMPOSTORS_SHOWN_COST in one write.
@(test)
the_far_forms_of_a_layer_are_prepared_in_blocks_and_the_others_stay :: proc(t:^testing.T) {
    f:=new(Big_Fixture);defer free(f)
    if !big_init(t,f) {return}
    defer big_destroy(f)
    owner:=&f.resident.owners[0]
    trees,bushes,ferns:=6_000,4_000,4_000
    big_place_layers(f,trees,bushes,ferns)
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
    testing.expect_value(t,shown,trees+bushes*2+ferns)
    testing.expect_value(t,crowns,(trees+BLOCK_INSTANCES-1)/BLOCK_INSTANCES)
    testing.expect_value(t,f.resident.impostors.count,trees)
    testing.expect(t,now.instances-stats.instances==u64(trees) && now.impostors-stats.impostors==u64(trees) && now.kept-stats.kept==u64(bushes*2+ferns))
    testing.expect(t,f.worst_staged<=INSTANCES_A_FRAME+BLOCK_INSTANCES)

    // Farther: one cell crown replaces per-instance crowns over frames, impostors stay.
    stats=now
    f.frames=0
    big_source(f,{32,0,1032})
    if !testing.expect(t,big_settle(f)>0) {return}
    now=f.resident.stats
    shown,_=big_held(f)
    testing.expect(t,cell.far && cell.crown!={} && shown==bushes*2+ferns,"cell crown replaces instance crowns")
    testing.expect(t,now.instances==stats.instances && now.impostors==stats.impostors+u64(trees) && f.resident.impostors.count==trees && len(f.resident.impostors.writes)==1,"impostors stay unchanged")
    testing.expect(t,f.frames>1,"cell crown builds over frames")

    // Impostors wait for frame budget and write once when shown.
    d:=&f.resident.impostors
    probe:=Resident_Cell{coord={5,5}}
    defer resident_cell_free(&f.resident,&probe)
    probe.next={impostors_key=99,preparing=true,whole=true}
    resize(&probe.next.impostors,256)
    clear(&d.writes)
    f.resident.instances_left=0
    testing.expect(t,!cell_show(&f.resident,owner,&probe,&f.app,f.problems) && len(d.writes)==0,"waits for frame budget")
    f.resident.instances_left=INSTANCES_A_FRAME
    testing.expect(t,cell_show(&f.resident,owner,&probe,&f.app,f.problems) && len(d.writes)==1 && d.writes[0][1]==256)
    testing.expect_value(t,f.resident.instances_left,INSTANCES_A_FRAME-256/IMPOSTORS_SHOWN_COST)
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
    big_place_layers(f,BLOCK_INSTANCES+1,0,0)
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
        foliage_render(&f.resident,core.ref(&w.data),{},{},core.ref(&w.marks),core.read(&w.foliages),core.read(&w.graphs),core.read(&w.worlds),nil,core.ref(&f.sources),{foliage=.High},f.id,&f.app,nil,f.problems)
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

// A refused block cancels its version whole, keeps what showed, backs off so
// sibling cells advance, and clears backoff immediately when the graph changes.
@(test)
a_version_the_renderer_refuses_a_block_of_shows_nothing_and_gives_its_turn :: proc(t:^testing.T) {
    f:=new(Big_Fixture);defer free(f)
    if !big_init(t,f) {return}
    defer big_destroy(f)
    owner:=&f.resident.owners[0]
    trees,bushes,ferns,second_count:=4_000,12_000,4_000,2_000
    near_total:=trees*3+bushes*2+ferns
    big_place_layers(f,trees,bushes,ferns)
    if !testing.expect(t,big_settle(f)>0) {return}
    bush_at:=f.generated.graphs[0].cells[0].placed[trees+bushes/2].position+{0.2,1.5,0.2}
    before:=make([dynamic]Resident_Batch,context.temp_allocator)
    append(&before,..owner.cells[0].batches[:])
    stats:=f.resident.stats
    big_place_layers(f,trees,bushes,ferns,shift=1,refused=trees+9_000)
    big_second(f,second_count)
    f.frames=0
    refused,second:=-1,-1
    for f.frames<120 {
        big_frame(f)
        shown,hidden:=big_held(f)
        preparing:=false
        for &cell in owner.cells {preparing||=cell.next.preparing}
        showed:=len(owner.cells)>1 && owner.cells[1].built
        if refused<0 && f.resident.stats.refused>0 {refused=f.frames}
        if second<0 && showed {second=f.frames}
        whole:=shown==near_total+(showed?second_count:0) && big_below(f,bush_at)==1.5
        if !testing.expectf(t,whole && (preparing || hidden==0),"frame %d: %d shown, %d hidden",f.frames,shown,hidden) {return}
    }
    testing.expectf(t,refused>1 && second==refused+1,"refused at frame %d, second cell at frame %d",refused,second)
    same:=len(owner.cells[0].batches)==len(before)
    for b,i in owner.cells[0].batches {same&&=i<len(before) && b.handle==before[i].handle}
    testing.expect(t,same,"cell keeps its visible batches")
    refusals:=f.resident.stats.refused
    testing.expectf(t,refusals>=2 && refusals<=6 && f.resident.stats.cancelled-stats.cancelled==refusals && owner.cells[0].wait>REFUSED_WAIT,"backed off across %d refusals",refusals)
    testing.expect(t,big_problem(f,"foliage.batch"),"refused block reported")
    big_place_layers(f,trees,bushes,ferns,shift=1)
    settled:=big_settle(f)
    shown,hidden:=big_held(f)
    testing.expectf(t,settled>0 && settled<=16,"next version shows in %d frames without waiting",settled)
    testing.expect(t,shown==near_total+second_count && hidden==0 && big_below(f,bush_at)==0.5,"replacement shows whole")
}

// Density band is chosen from incoming points without moving the source, and a
// cancelled or refused replacement never mutates the visible cell's hysteresis state.
@(test)
the_first_block_uses_the_density_of_the_points_it_draws :: proc(t:^testing.T) {
    f:=new(Big_Fixture);defer free(f)
    if !big_init(t,f) {return}
    defer big_destroy(f)
    owner:=&f.resident.owners[0]
    owner.looks[0].expected=12
    big_source(f,{32,0,181})
    for count in ([?]int{12,1,12}) {
        big_place_layers(f,count,0,0)
        if !testing.expect_value(t,big_settle(f),1) {return}
        held:=&owner.cells[0]
        near:=count==1
        testing.expectf(t,held.layers[0].near==near && held.batches[0].role==(near?ROLE_MESH:ROLE_CROWN),"wrong form at %d points",count)
    }

    // At 105 m (z=169, cell edge z=64) a sparse cell is in the hysteresis band:
    // keep=110 m > 105 m > admit=100 m. Moving beyond keep and returning to 105 m
    // before the far version publishes must keep meshes visible.
    big_source(f,{32,0,32})
    big_place_layers(f,6_000,0,0)
    owner.looks[0].expected=1_000_000
    if !testing.expect(t,big_settle(f)>0) {return}
    big_source(f,{32,0,169}) // 105 m: hysteresis keeps meshes
    testing.expect(t,big_settle(f)>0 && owner.cells[0].layers[0].near)
    big_source(f,{32,0,332}) // past keep: starts preparing far version
    big_frame(f)
    testing.expect(t,owner.cells[0].next.preparing && owner.cells[0].layers[0].near && !owner.cells[0].next.layers[0].near,"held layer stays true until swap")
    big_source(f,{32,0,169}) // back into hysteresis before publish
    testing.expect(t,big_settle(f)>0 && owner.cells[0].layers[0].near && owner.cells[0].batches[0].role==ROLE_MESH,"returning to hysteresis keeps visible meshes")
    testing.expect_value(t,f.problems.count,0)
}

@(test)
occupied_layers_share_reach_but_keep_their_density_and_hysteresis :: proc(t:^testing.T) {
    f:=new(Big_Fixture);defer free(f)
    if !big_init(t,f) {return}
    defer big_destroy(f)
    owner:=&f.resident.owners[0]
    owner.types[1]={first=3,count=2,far=true,kind=0,reach=mesh_reach(owner,25)}
    owner.types[2]={first=5,count=1,far=true,kind=0,reach=mesh_reach(owner,100)}
    owner.looks[2].expected=1
    testing.expect_value(t,len(owner.reaches),2)
    big_place_layers(f,1,0,1)
    for c in ([]struct{distance:f32,trees,ferns,rebuilt:bool}{
        {0,true,true,true}, {60,true,true,false}, {120,true,false,true},
        {160,false,false,true}, {140,false,false,false}, {80,true,true,true},
    }) {
        before:=f.resident.stats.cells
        big_source(f,{32,0,64+c.distance})
        if !testing.expect(t,big_settle(f)>0) {return}
        held:=&owner.cells[0]
        if !testing.expect_value(t,len(held.layers),2) {return}
        testing.expect(t,held.layers[0].look==0 && held.layers[1].look==2)
        testing.expect(t,held.layers[0].near==c.trees && held.layers[1].near==c.ferns)
        testing.expect_value(t,f.resident.stats.cells!=before,c.rebuilt)
        testing.expect(t,!f.resident.work.bands[1].valid,"an empty layer never tests the box")
        testing.expect_value(t,f.resident.impostors.count,2)
        testing.expect_value(t,len(held.batches),(c.trees?3:1)+(c.ferns?1:0))
        for b in held.batches {
            testing.expect(t,b.layer==1 && b.role==(c.trees?ROLE_MESH:ROLE_CROWN) ||
                b.layer==3 && c.ferns && b.role==ROLE_MESH)
        }
    }
}

@(test)
moving_frames_reuse_cell_storage_and_keep_global_tables :: proc(t:^testing.T) {
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    f:=new(Big_Fixture);defer free(f)
    if !big_init(t,f) {return}
    defer big_destroy(f)
    w:Foliage_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    e:=foliage_add(&w,1,{})
    test_world_settle(&w)
    append(&w.data.entries,f.entry)
    resident:=&f.resident
    gen:=&f.generated.graphs[0]
    resident.owners[0].entity,gen.entity=e,e
    resident.epoch,resident.structure=render.batches_epoch(&f.renderer),f.assets.structure
    big_place_layers(f,4,0,3)
    big_second(f,2)
    ground:pcg.Pcg_Ground
    defer core.value_free(&ground,type_info_of(pcg.Pcg_Ground))
    append(&ground.owners,pcg.Ground_Row{entity=e})
    for cell in gen.cells {
        core.pool_append(&ground.wants,&ground.owners[0].cell_group,pcg.Ground_Want{coord=cell.coord})
    }
    wants:=pcg.ground_wanted(pcg.ground_owner(&ground,e))
    f.app.allocator=mem.tracking_allocator(&tracker)
    defer f.app.allocator=context.allocator
    // An unused kind and a marked row expose either global pass on a cell-only update.
    append(&resident.kinds,kind_held({{7,8},64}))
    impostor_rows_build(resident)
    resident.impostors.rows[0].sphere.x=17
    for rebuild,i in ([?]bool{true,true,false,true,false,true,true}) {
        nearest:=i%2
        big_source(f,{32+64*f32(nearest),0,32})
        wants[nearest].near,wants[1-nearest].near=0,0.5
        if rebuild {
            gen.revision+=1
            for &cell in gen.cells {cell.revision+=1}
        }
        before:=resident.stats.cells
        allocations:=tracker.total_allocation_count
        foliage_render(resident,core.ref(&w.data),core.ref(&f.generated),core.ref(&ground),core.ref(&w.marks),
            core.read(&w.foliages),core.read(&w.graphs),core.read(&w.worlds),nil,
            core.ref(&f.sources),{foliage=.High},f.id,&f.app,nil,f.problems)
        if i>=2 {testing.expect_value(t,tracker.total_allocation_count,allocations)}
        testing.expect_value(t,resident.stats.cells!=before,rebuild)
        if rebuild && testing.expect_value(t,len(resident.work.builds),2) {
            testing.expect_value(t,resident.work.builds[0].index,u32(nearest))
        }
        testing.expect_value(t,len(resident.kinds),2)
        testing.expect_value(t,resident.impostors.rows[0].sphere.x,f32(17))
        testing.expect_value(t,resident.impostors.count,4)
    }
}
