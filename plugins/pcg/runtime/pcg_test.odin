package pcg

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:slice"
import "core:testing"
import "core:time"
import "mirai:asset"
import "mirai:core"
import scene "mirai:engine/scene"
import volume "mirai:engine/volume"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"
import pcg_lib "mirai:std/pcg"

@(test_world)
Pcg_World :: struct {
    using world:Test_World,
    ids:core.Table(core.Id),
    names:core.Table(core.Name),
    transforms:core.Table(core.Transform),
    parents:core.Table(core.Parent),
    worlds:core.Table(core.World_Transform),
    graphs:core.Table(Pcg_Graph),
    zones:core.Table(Pcg_Zone),
    volumes:core.Table(volume.Volume),
    splines:core.Table(volume.Spline),
    suppressed:core.Table(Pcg_Suppressed),
    pendings:core.Table(scene.Prefab_Pending),
    instances:core.Table(scene.Prefab_Instance),
    members:core.Table(scene.Prefab_Member),
    data:Pcg_Data,
    selection:Pcg_Selection,
    ground:Pcg_Ground,
    ground_requests:Pcg_Ground_Requests,
    suppressions:Pcg_Suppressions,
    suppress:Pcg_Suppress_Requests,
    promote:Pcg_Promote_Requests,
    streaming:scene.Streaming_Sources,
    queries:core.Ground_Queries,
    network:core.Network,
}

// A world of graphs, what they place (kept by world, as the application
// keeps it) and a ground that is the plane y = height when probe is on.
@(private="file")
Pcg_Test :: struct {
    using w:Pcg_World,
    generated:Pcg_Generated,
    problems:core.Problems,
    assets:^host.Assets,
    height:f32,
    probes:int,
}

@(private="file")
test_open :: proc(w:core.World_Read) -> (core.Ground_Query,bool) {
    probe :: proc(user:rawptr,origins:[][3]f32,down:[3]f32,hits:[]core.Ground_Hit,found:[]core.Ground_Found) {
        f:=cast(^Pcg_Test)user
        f.probes+=len(origins)
        for origin,k in origins {hits[k],found[k]={point={origin.x,f.height,origin.z},normal={0,1,0},weights={0,255,0,0},layers={1={7,7}}},.Ground}
    }
    return {user=w.data,probe=probe,spacing=1},true
}

@(private="file")
test_init :: proc(t:^testing.T,f:^Pcg_Test) -> bool {
    if !test_world_init(t,&f.w) {return false}
    f.network.role=.Server
    pcg_requests_serve(&f.suppress,&f.promote,&f.ground_requests,{},PCG_SETTINGS_DEFAULT,&f.problems)
    return true
}

@(private="file")
test_destroy :: proc(f:^Pcg_Test) {
    pcg_generated_free(&f.generated)
    test_world_destroy(&f.w)
}

@(private="file")
test_where :: proc(w:^Pcg_World) -> volume.Where {
    return {volumes=core.read(&w.volumes),worlds=core.read(&w.worlds),splines=core.read(&w.splines)}
}

// One frame of the library: suppressions and promotions, the ground, then what the graphs place.
@(private="file")
test_step :: proc(f:^Pcg_Test,phase:=core.Phase.Frame,time:core.Time={}) {
    w:=&f.w
    f.probes=0
    pcg_bind(&f.generated,core.ref(&w.selection),context.allocator)
    at:=test_where(w)
    spawner:=scene.Spawner{core.commands(w,test_world_info(w)),f.assets,&f.problems}
    pcg_suppress(&w.suppressions,&w.suppress,&w.promote,&w.suppressed,core.read(&w.graphs),core.read(&w.ids),core.read(&w.worlds),core.ref(&f.generated),core.ref(&w.network),spawner,context.allocator)
    test_world_settle(w)
    pcg_ground(&w.ground,&w.ground_requests,core.ref(&w.data),core.read(&w.graphs),core.ref(&w.streaming),core.ref(&w.queries),core.read(&w.zones),at,test_world_ref(w),{phase=phase},nil,&f.problems)
    pcg_update(&f.generated,&w.selection,core.ref(&w.data),core.ref(&w.ground),core.ref(&w.suppressions),core.read(&w.graphs),core.read(&w.zones),core.read(&w.ids),at,time,{phase=phase},nil,context.allocator,&f.problems)
    clear(&w.queries.changed.items)
    // The begin of the next tick: the room of its requests.
    pcg_requests_serve(&w.suppress,&w.promote,&w.ground_requests,{},PCG_SETTINGS_DEFAULT,&f.problems)
}

// A graph of a source the data holds, at a place, with an Id.
@(private="file")
test_graph :: proc(f:^Pcg_Test,s:^Pcg_Source,id:base.Asset_Id,at:mm.Transform=mm.TRANSFORM_IDENTITY,entity_id:=base.Entity_Id(500)) -> core.Entity {
    if data_find(&f.data,id)==nil {
        f.data.made+=1
        append(&f.data.entries,Pcg_Data_Entry{id=id,epoch=f.data.made,loads=1,source=s^})
        s^={}
    }
    e:=core.create(&f.entities)
    core.add(&f.ids,e,core.Id{value=entity_id})
    core.add(&f.graphs,e,Pcg_Graph{source=id})
    core.add(&f.worlds,e,core.World_Transform{transform=at})
    test_world_settle(&f.w)
    return e
}

// A source of trees with saplings around them and bushes kept apart from both.
@(private="file")
forest :: proc(s:^Pcg_Source) -> (tree,sapling,bush:u32) {
    source_init(s)
    s.info.seed=11
    t:=source_layer_add(s,.Scatter,.Macro)
    t.density,t.radius,t.scale,t.asset,t.collides=0.02,2,{1,1},{3,3},true
    tree=t.id
    c:=source_layer_add(s,.Cascade,.Macro)
    c.parent_layer,c.density,c.radius,c.scale=tree,3,0.3,{1,1}
    sapling=c.id
    b:=source_layer_add(s,.Scatter,.Meso)
    b.density,b.radius,b.scale=1,0.5,{1,1}
    bush=b.id
    return
}

// A flat ground of a cell: the plane y = 0, nothing kept out.
@(private="file")
flat :: proc(cell_size:f32,heights:[]f32,kept:[]u64) -> Pcg_Ground_Cell {
    for &h in heights {h=0}
    for &k in kept {k=0}
    return {cell_size=cell_size,samples=9,heights=heights,weights=make([]Layer_Weights,len(heights),context.temp_allocator),kept=kept}
}

@(private="file")
unbounded :: proc() -> Pcg_Region {return {volume=volume.world(),pose=mm.TRANSFORM_IDENTITY}}

// What a cell of a source places on flat ground.
@(private="file")
place :: proc(t:^testing.T,s:^Pcg_Source,coord:[2]i32,suppressed:[]u64={},spans:[]Pcg_Span={},zones:[]Pcg_Zone_Placed={},loc:=#caller_location) -> [dynamic]Placed {
    scratch:Pcg_Scratch
    testing.expect(t,scratch_init(&scratch),loc=loc)
    defer scratch_destroy(&scratch)
    heights:[81]f32
    kept:[KEPT_WORDS]u64
    cin:=Pcg_Cell_Input{source=s,seed=s.info.seed,coord=coord,ground=flat(s.info.cell_size,heights[:],kept[:]),frame=linalg.MATRIX4F32_IDENTITY,domain=unbounded(),zones=zones,spans=spans,suppressed=suppressed,share=generated_share(s)}
    out:=make([dynamic]Placed,context.temp_allocator)
    testing.expect(t,cell_generate(&cin,&scratch,&out),loc=loc)
    return out
}

@(private="file")
of_layer :: proc(placed:[]Placed,layer:u32) -> [dynamic]Placed {
    out:=make([dynamic]Placed,context.temp_allocator)
    for p in placed {if p.layer==layer {append(&out,p)}}
    return out
}

@(private="file")
flat_distance :: proc(a,b:[3]f32) -> f32 {return linalg.length(a.xz-b.xz)}

// A .pcg comes back as it was written, programs compiled, and a file cut or
// damaged anywhere is refused without touching the source it would replace.
@(test)
a_pcg_asset_comes_back_as_it_was_written_and_damage_is_refused :: proc(t:^testing.T) {
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    s:Pcg_Source
    forest(&s)
    defer source_destroy(&s)
    s.info.ecotopes=2
    tree,_:=source_layer(&s,1)
    tree.ground_rule={enabled=true,slope={0,0.5},height={-10,90},layers={0={7,7}},weight=0.25}
    testing.expect(t,source_layer_texts(&s,1,"let n = fbm2(x*0.01, z*0.01, 4, 2, 0.5); clamp(n + 0.5 + mask(3) - ecotope(1), 0, 1)"))
    fence:=source_layer_add(&s,.Grammar,.Macro)
    fence.channel=1
    symbols:=[?]Grammar_Symbol_Def{grammar_symbol("Post",0.2,false,{9,1}),grammar_symbol("Rail",2,true,{9,2})}
    testing.expect(t,source_layer_texts(&s,fence.id,"","[Post, [Rail, Post]*]",symbols[:]))
    // The empty cell first: it goes before the painted one, which a later cell would move.
    source_cell(&s,{4,-1},true)
    painted:=source_cell(&s,{-2,3},true)
    for k in 0..<PAINT_SAMPLES*PAINT_SAMPLES {append(&painted.density,u8(k*7));append(&painted.ecotopes,u8(k),u8(255-k%256))}
    data,error:=source_bytes(&s,{5,6},&types)
    defer delete(data)
    if !testing.expect_value(t,error,asset.Error.None) {return}
    file:asset.Asset
    testing.expect_value(t,asset.asset_open(&file,data),asset.Error.None)
    back:Pcg_Source
    defer source_destroy(&back)
    id,issue:=source_read(&back,&file,&types)
    asset.asset_close(&file)
    testing.expect(t,issue.kind==.None && id==base.Asset_Id{5,6})
    testing.expect_value(t,back.info,s.info)
    if !testing.expect_value(t,len(back.layers),len(s.layers)) {return}
    for l,i in s.layers {
        b:=back.layers[i]
        testing.expect_value(t,b.params,l.params)
        testing.expect(t,b.field_expr==l.field_expr && b.grammar_expr==l.grammar_expr && slice.equal(b.grammar_symbols,l.grammar_symbols),"its texts come back")
    }
    testing.expect(t,len(back.compiled)==len(back.layers) && back.compiled[0].has_field && back.compiled[0].masks==1<<3 && back.compiled[3].has_grammar,"its programs are compiled on reading")
    if !testing.expect_value(t,len(back.cells),2) {return}
    testing.expect(t,back.cells[0].coord==[2]i32{4,-1} && back.cells[1].coord==[2]i32{-2,3},"in the order of z, then x")
    testing.expect(t,slice.equal(back.cells[1].density[:],painted.density[:]) && slice.equal(back.cells[1].ecotopes[:],painted.ecotopes[:]))
    // Cut at any length, or with any byte changed, a file is refused or read whole: the source stays.
    for length in 0..<len(data) {
        cut:asset.Asset
        if asset.asset_open(&cut,data[:length])!=.None {continue}
        _,refused:=source_read(&back,&cut,&types)
        asset.asset_close(&cut)
        testing.expect(t,refused.kind!=.None,"a cut file is refused")
    }
    damaged:=slice.clone(data,context.temp_allocator)
    rng:=mm.rng_make(77)
    for _ in 0..<400 {
        copy(damaged,data)
        for _ in 0..<4 {damaged[mm.random_below(&rng,u32(len(damaged)))]~=u8(1+mm.random_below(&rng,255))}
        other:asset.Asset
        if asset.asset_open(&other,damaged)!=.None {continue}
        read:Pcg_Source
        if _,ok:=source_read(&read,&other,&types);ok.kind==.None {testing.expect(t,source_valid(&read),"what reads is valid")}
        source_destroy(&read)
        asset.asset_close(&other)
    }
    testing.expect_value(t,len(back.layers),len(s.layers))
    // What does not validate is not written: an expression that does not compile, a radius past a quarter cell, a parent after its cascade.
    testing.expect(t,source_layer_texts(&s,1,"fbm2(x, z"))
    issue=source_issue(&s)
    testing.expect(t,issue.kind==.Field && issue.layer==1 && issue.field.kind==.Syntax)
    _,invalid:=source_bytes(&s,{5,6},&types)
    testing.expect_value(t,invalid,asset.Error.Invalid)
    testing.expect(t,source_layer_texts(&s,1,""))
    tree,_=source_layer(&s,1)
    tree.radius=s.info.cell_size
    testing.expect_value(t,source_issue(&s).kind,Pcg_Issue_Kind.Layer)
    tree.radius=2
    testing.expect(t,source_valid(&s))
    cascade,_:=source_layer(&s,2)
    cascade.parent_layer=3
    testing.expect_value(t,source_issue(&s).kind,Pcg_Issue_Kind.Layer)
    cascade.parent_layer=1
    fence,_=source_layer(&s,4)
    testing.expect(t,source_layer_texts(&s,4,"","[Post, Gate]",symbols[:]))
    testing.expect_value(t,source_issue(&s).kind,Pcg_Issue_Kind.Grammar)
}

// Fields: a layer stands where its viability says, from the frame x of each
// point, the mask of its zones or the ecotopes painted in its cell. Grammars
// split a span into modules, each in the cell of its middle, with ids from
// the spline, the span and the ordinal.
@(test)
fields_and_grammars_decide_where_a_layer_places :: proc(t:^testing.T) {
    s:Pcg_Source
    source_init(&s)
    defer source_destroy(&s)
    s.info.seed=3
    east:=source_layer_add(&s,.Scatter,.Macro)
    east.density=0.5
    testing.expect(t,source_layer_texts(&s,east.id,"select(x - 16, 1, 0)"))
    masked:=source_layer_add(&s,.Scatter,.Macro)
    masked.density=0.5
    testing.expect(t,source_layer_texts(&s,masked.id,"mask(2)"))
    fence:=source_layer_add(&s,.Grammar,.Macro)
    fence.channel=1
    symbols:=[?]Grammar_Symbol_Def{grammar_symbol("Post",0.2,false,{9,1}),grammar_symbol("Rail",2,true,{9,2})}
    testing.expect(t,source_layer_texts(&s,fence.id,"","[Post, [Rail, Post]*]",symbols[:]))
    if !testing.expect_value(t,source_compile(&s).kind,Pcg_Issue_Kind.None) {return}
    // A zone of channel 2 over x < 10.
    zone:=Pcg_Zone_Placed{region={volume=volume.box({5,100,100}),pose=mm.Transform{position={5,0,16},rotation=1,scale={1,1,1}}},zone={blend=0},channel=2,weight=1}
    zone.box=volume.bounds(zone.region.volume,zone.region.pose)
    zones:=[?]Pcg_Zone_Placed{zone}
    spans:=[?]Pcg_Span{{entity=900,span=0,channel=1,a={1,0,4},b={61,0,4}},{entity=900,span=1,channel=2,a={1,0,9},b={20,0,9}}}
    first:=place(t,&s,{0,0},spans=spans[:],zones=zones[:])
    second:=place(t,&s,{1,0},spans=spans[:],zones=zones[:])
    easts:=of_layer(first[:],1)
    testing.expect(t,len(easts)>20,"some stand")
    for p in easts {testing.expect(t,p.position.x>16,"none where the field says 0")}
    for p in of_layer(first[:],2) {testing.expect(t,p.position.x<10+1e-3,"none outside the zone of its mask")}
    testing.expect(t,len(of_layer(first[:],2))>5)
    posts,posts_next:=of_layer(first[:],3),of_layer(second[:],3)
    testing.expect(t,len(posts)>0 && len(posts_next)>0,"the span crosses both cells")
    ids:=make([dynamic]u64,context.temp_allocator)
    for p in posts {
        testing.expect(t,p.position.x>=1 && p.position.x<32,"each module in the cell of its middle")
        testing.expect(t,p.asset=={9,1} || p.asset=={9,2})
        append(&ids,p.id)
    }
    for p in posts_next {append(&ids,p.id)}
    slice.sort(ids[:])
    for i in 1..<len(ids) {testing.expect(t,ids[i]!=ids[i-1],"each module its own id")}
    key:=base.hash_mix(900,u64(3))
    testing.expect(t,slice.contains(ids[:],pcg_lib.grammar_span_id(key,0,0)),"the first module is named by the spline, the span and ordinal 0")
    // The same inputs give the same, and another seed other points.
    again:=place(t,&s,{0,0},spans=spans[:],zones=zones[:])
    testing.expect(t,slice.equal(again[:],first[:]))
    s.info.seed=4
    other:=place(t,&s,{0,0},spans=spans[:],zones=zones[:])
    testing.expect(t,!slice.equal(other[:],first[:]))
}

// Macro points keep their places, and Meso points keep apart from them by
// their exact radii across the borders of cells; the cascades grow around
// the points that stand, apart from them; the layers of a dither group share
// one set of points, each to one layer.
@(test)
meso_keeps_apart_from_macro_and_cascades_grow_around_their_parents :: proc(t:^testing.T) {
    s:Pcg_Source
    tree,sapling,bush:=forest(&s)
    defer source_destroy(&s)
    if !testing.expect_value(t,source_compile(&s).kind,Pcg_Issue_Kind.None) {return}
    trees:=make([dynamic]Placed,context.temp_allocator)
    middle:[dynamic]Placed
    for k in 0..<9 {
        coord:=[2]i32{i32(k%3)-1,i32(k/3)-1}
        placed:=place(t,&s,coord)
        if coord=={0,0} {middle=placed}
        append(&trees,..of_layer(placed[:],tree)[:])
    }
    bushes,saplings:=of_layer(middle[:],bush),of_layer(middle[:],sapling)
    testing.expect(t,len(bushes)>100 && len(saplings)>0 && len(of_layer(middle[:],tree))>0)
    for b in bushes {
        for tr in trees {testing.expect(t,flat_distance(b.position,tr.position)>=2.5-1e-3,"a bush stands no nearer to a tree than both radii, in any cell")}
        for sp in saplings {testing.expect(t,flat_distance(b.position,sp.position)>=0.8-1e-3,"nor to a sapling")}
    }
    for i in 0..<len(trees) {for j in i+1..<len(trees) {testing.expect(t,flat_distance(trees[i].position,trees[j].position)>=4-1e-3,"trees keep apart across cells")}}
    for sp in saplings {
        parent:=-1
        for tr,k in trees {if tr.id==sp.parent {parent=k}}
        if !testing.expect(t,parent>=0,"a sapling names a tree that stands") {continue}
        testing.expect(t,flat_distance(sp.position,trees[parent].position)>=2.3-1e-3,"beyond both reaches")
        testing.expect_value(t,sp.id>>32,u64(sapling))
    }
    // A dither group: two layers of one footprint share points, never both at one.
    d:Pcg_Source
    source_init(&d)
    defer source_destroy(&d)
    a:=source_layer_add(&d,.Scatter)
    a.density,a.dither_group=0.3,5
    b:=source_layer_add(&d,.Scatter)
    b.density,b.dither_group=0.3,5
    testing.expect(t,source_layer_texts(&d,b.id,"0.5"))
    if !testing.expect_value(t,source_compile(&d).kind,Pcg_Issue_Kind.None) {return}
    testing.expect_value(t,len(d.units),1)
    shared:=place(t,&d,{0,0})
    points:=make([dynamic]u64,context.temp_allocator)
    for p in shared {append(&points,p.id&0xffffffff)}
    slice.sort(points[:])
    for i in 1..<len(points) {testing.expect(t,points[i]!=points[i-1],"a point goes to one layer")}
    as,bs:=len(of_layer(shared[:],1)),len(of_layer(shared[:],2))
    testing.expect(t,as>bs && bs>0,"each by its share and viability")
}

// What is suppressed is taken out after the points kept apart: chopping a
// tree leaves its place empty, and no bush or sapling moves into it.
@(test)
suppressing_a_tree_never_grows_bushes_at_its_stump :: proc(t:^testing.T) {
    s:Pcg_Source
    tree,_,bush:=forest(&s)
    defer source_destroy(&s)
    if !testing.expect_value(t,source_compile(&s).kind,Pcg_Issue_Kind.None) {return}
    before:=place(t,&s,{2,-3})
    trees:=of_layer(before[:],tree)
    if !testing.expect(t,len(trees)>0) {return}
    chopped:=[?]u64{trees[0].id}
    after:=place(t,&s,{2,-3},chopped[:])
    testing.expect_value(t,len(after),len(before)-1)
    kept:=0
    for p in before {
        if p.id==trees[0].id {continue}
        testing.expect(t,kept<len(after) && after[kept]==p,"everything else stays as it was")
        kept+=1
    }
    for p in of_layer(after[:],bush) {testing.expect(t,flat_distance(p.position,trees[0].position)>=2.5-1e-3,"nothing grows at the stump")}
}

// Taking points out is world data: pages of SUPPRESSED_PAGE under the graph,
// which a world copy takes with it and a rollback puts back, the generator
// placing what each says; a page from the network is not trusted to fit.
@(test)
suppressed_points_are_pages_that_copy_and_roll_back_with_the_world :: proc(t:^testing.T) {
    f:Pcg_Test
    if !test_init(t,&f) {return}
    defer test_destroy(&f)
    s:Pcg_Source
    _,_,bush:=forest(&s)
    if !testing.expect_value(t,source_compile(&s).kind,Pcg_Issue_Kind.None) {source_destroy(&s);return}
    graph:=test_graph(&f,&s,{8,8})
    test_world_settle(&f.w)
    // A bounded graph without sources: every cell of its Volume.
    core.add(&f.volumes,graph,volume.box({40,10,40}))
    test_world_settle(&f.w)
    test_step(&f)
    test_step(&f)
    placed,_,ok:=pcg_cell(&f.generated,graph,{0,0})
    if !testing.expect(t,ok && len(of_layer(placed,bush))>SUPPRESSED_PAGE+2,"the cell is placed") {return}
    bushes:=of_layer(placed,bush)
    for b in bushes[:SUPPRESSED_PAGE+2] {pcg_suppress_request(&f.suppress,{graph,{0,0},b.id})}
    pcg_suppress_request(&f.suppress,{graph,{0,0},bushes[0].id})
    pcg_suppress_request(&f.suppress,{graph,{0,0},0xdead})
    // A client asks nothing.
    f.network.role=.Client
    test_step(&f)
    testing.expect_value(t,core.count(&f.suppressed),0)
    f.network.role=.Server
    for b in bushes[:SUPPRESSED_PAGE+2] {pcg_suppress_request(&f.suppress,{graph,{0,0},b.id})}
    test_step(&f)
    testing.expect_value(t,core.count(&f.suppressed),2)
    total:=0
    for row in 0..<core.count(&f.suppressed) {
        page:=core.at(&f.suppressed,row)
        parent,_:=core.get(&f.parents,core.entity_at(&f.suppressed,row))
        testing.expect(t,page.graph==500 && page.coord==[2]i32{0,0} && parent.entity==graph,"under its graph, named by its Id")
        total+=int(page.count)
    }
    testing.expect_value(t,total,SUPPRESSED_PAGE+2)
    test_step(&f)
    shown,_,_:=pcg_cell(&f.generated,graph,{0,0})
    testing.expect_value(t,len(shown),len(placed)-(SUPPRESSED_PAGE+2))
    // A copy of the world holds the same pages, and places the same from its copied source.
    copied:Pcg_Test
    if !test_init(t,&copied) {return}
    defer test_destroy(&copied)
    testing.expect(t,test_world_copy(&copied.w,&f.w))
    testing.expect_value(t,core.count(&copied.suppressed),2)
    testing.expect(t,len(copied.data.entries)==1 && len(copied.data.entries[0].source.compiled)==len(copied.data.entries[0].source.layers),"the copy holds the programs of its source")
    // The copy holds the source of the entry it came from, and copying again holds it no more times.
    held,from:=&copied.data.entries[0],&f.data.entries[0]
    testing.expect(t,held.shared!=nil && held.shared==from.shared && raw_data(held.source.cells)==raw_data(from.source.cells) && raw_data(held.source.compiled)==raw_data(from.source.compiled),"one source for both")
    testing.expect(t,pcg_data_copy(&copied.data,&f.data) && pcg_data_copy(&copied.data,&f.data))
    testing.expect_value(t,from.shared.holders,2)
    test_step(&copied)
    test_step(&copied)
    copy_shown,_,copy_ok:=pcg_cell(&copied.generated,graph,{0,0})
    testing.expect(t,copy_ok && slice.equal(copy_shown,shown),"the same points")
    // More of the cell: the second page fills, then a third one.
    snapshot:Pcg_World
    if !test_world_init(t,&snapshot) {return}
    defer test_world_destroy(&snapshot)
    testing.expect(t,test_world_copy(&snapshot,&f.w))
    for b in bushes[SUPPRESSED_PAGE+2:][:SUPPRESSED_PAGE] {pcg_suppress_request(&f.suppress,{graph,{0,0},b.id})}
    test_step(&f)
    testing.expect_value(t,core.count(&f.suppressed),3)
    counts:=make([dynamic]u32,context.temp_allocator)
    for row in 0..<core.count(&f.suppressed) {append(&counts,core.at(&f.suppressed,row).count)}
    slice.sort(counts[:])
    testing.expect(t,slice.equal(counts[:],[]u32{2,SUPPRESSED_PAGE,SUPPRESSED_PAGE}),"pages fill before new ones come")
    // Rollback: the world before, and its cells place what they placed then.
    testing.expect(t,test_world_copy(&f.w,&snapshot))
    test_step(&f)
    back,_,_:=pcg_cell(&f.generated,graph,{0,0})
    testing.expect_value(t,core.count(&f.suppressed),2)
    testing.expect(t,slice.equal(back,shown),"what the rollback puts back shows again")
    // Taking the pages away puts everything back.
    for core.count(&f.suppressed)>0 {core.destroy(&f.entities,core.entity_at(&f.suppressed,0));test_world_settle(&f.w)}
    test_step(&f,.Fixed,{resimulating=true})
    corrected,_,_:=pcg_cell(&f.generated,graph,{0,0})
    testing.expect_value(t,len(corrected),len(placed))
    test_step(&f)
    all,_,_:=pcg_cell(&f.generated,graph,{0,0})
    testing.expect_value(t,len(all),len(placed))
    // A page from the network is not trusted to fit.
    hostile:=core.create(&f.entities)
    core.add(&f.suppressed,hostile,Pcg_Suppressed{graph=500,coord={0,0},count=max(u32),items={0={bushes[0].id}}})
    test_world_settle(&f.w)
    test_step(&f)
    owner:=suppressed_owner(&f.suppressions,graph)
    ids,_:=suppressed_cell(owner,{0,0})
    testing.expect(t,owner.row!=nil && len(ids)<=SUPPRESSED_PAGE && slice.contains(ids,bushes[0].id))
    // A graph without an Id says why it cannot.
    nameless:=core.create(&f.entities)
    core.add(&f.graphs,nameless,Pcg_Graph{source={8,8}})
    core.add(&f.worlds,nameless,core.World_Transform{transform=mm.TRANSFORM_IDENTITY})
    test_world_settle(&f.w)
    before:=f.problems.count
    pcg_suppress_request(&f.suppress,{nameless,{0,0},1})
    test_step(&f)
    testing.expect(t,f.problems.count>before)
}

// The ground is read GROUND_SAMPLES samples a frame, the nearest first; the
// cells waiting take coarse tiles, which their fine tiles replace frame after
// frame, and the cells place again when their tile changes.
@(test)
the_ground_is_read_by_a_count_and_coarse_tiles_turn_fine :: proc(t:^testing.T) {
    f:Pcg_Test
    if !test_init(t,&f) {return}
    defer test_destroy(&f)
    s:Pcg_Source
    forest(&s)
    if !testing.expect_value(t,source_compile(&s).kind,Pcg_Issue_Kind.None) {source_destroy(&s);return}
    test_world_info(&f.w).ground_query_open=test_open
    f.height=3
    graph:=test_graph(&f,&s,{8,8})
    core.add(&f.volumes,graph,volume.box({160,50,160}))
    test_world_settle(&f.w)
    test_step(&f)
    owner:=ground_owner(&f.ground,graph)
    if !testing.expect(t,owner.row!=nil) {return}
    testing.expect_value(t,owner.samples,u32(33))
    testing.expect_value(t,len(ground_wanted(owner)),121)
    fine,coarse:=0,0
    for tile in ground_tiles(owner) {
        n:=ground_tile_samples(owner,tile.coord)
        if n==33 {fine+=1} else if n==SAMPLES_MIN {coarse+=1}
    }
    testing.expect_value(t,fine,(GROUND_SAMPLES-GROUND_COARSE)/(33*33))
    testing.expect_value(t,fine+coarse,121)
    testing.expect(t,f.probes<=GROUND_SAMPLES,"no more than the count of a frame")
    // A coarse tile places already, on its coarse ground.
    coarse_cell:=[2]i32{}
    for tile in ground_tiles(owner) {if ground_tile_samples(owner,tile.coord)==SAMPLES_MIN {coarse_cell=tile.coord;break}}
    _,revision,placed_ok:=pcg_cell(&f.generated,graph,coarse_cell)
    testing.expect(t,placed_ok)
    tile,_:=ground_cell(owner,coarse_cell)
    h,_,on:=ground_at(tile,5,5)
    testing.expect(t,on && h==3,"on the height of the ground")
    testing.expect(t,tile.low==3 && tile.high==3,"a tile keeps the range of its heights")
    frames:=1
    for frames<20 {
        test_step(&f)
        frames+=1
        testing.expect(t,f.probes<=GROUND_SAMPLES)
        done:=true
        for tile in ground_tiles(owner) {done&&=ground_tile_samples(owner,tile.coord)==33}
        if done {break}
    }
    testing.expect(t,frames<20,"every tile turns fine")
    for held in ground_tiles(owner) {
        low,high:=heights_range(core.pool_items(&f.ground.heights,held.heights))
        testing.expect(t,held.low==3 && low==3 && held.high==3 && high==3,"and so does the one that replaces it")
    }
    low,high:=heights_range({NO_GROUND,2,-1,NO_GROUND})
    testing.expect(t,low==-1 && high==2)
    low,high=heights_range({NO_GROUND})
    testing.expect(t,low==0 && high==0)
    test_step(&f)
    _,later,_:=pcg_cell(&f.generated,graph,coarse_cell)
    testing.expect(t,later!=revision,"the cell placed again on its fine tile")
    // Nothing changes: nothing is read, nothing placed again.
    test_step(&f)
    builds:=f.generated.stats.builds
    test_step(&f)
    testing.expect_value(t,f.probes,0)
    testing.expect_value(t,f.generated.stats.builds,builds)
    // An excluding zone keeps points out of where it is, and is read again where it moves.
    keep:=core.create(&f.entities)
    core.add(&f.zones,keep,Pcg_Zone{exclude=true})
    core.add(&f.volumes,keep,volume.box({16,50,16}))
    core.add(&f.worlds,keep,core.World_Transform{transform=mm.Transform{position={16,0,16},rotation=1,scale={1,1,1}}})
    test_world_settle(&f.w)
    for _ in 0..<3 {test_step(&f)}
    inside,_,_:=pcg_cell(&f.generated,graph,{0,0})
    testing.expect_value(t,len(inside),0)
    outside,_,_:=pcg_cell(&f.generated,graph,{2,2})
    testing.expect(t,len(outside)>0)
    core.edit(&f.worlds,keep).position.x=80
    for _ in 0..<3 {test_step(&f)}
    restored,_,_:=pcg_cell(&f.generated,graph,{0,0})
    testing.expect(t,len(restored)>0)
    excluded,_,_:=pcg_cell(&f.generated,graph,{2,0})
    testing.expect_value(t,len(excluded),0)
}

// Promoting a point takes it out of its graph and spawns the prefab of its
// layer where it stood, as an entity of the scene.
@(test)
promoting_a_point_suppresses_it_and_spawns_its_prefab_where_it_stood :: proc(t:^testing.T) {
    CRATE :: base.Asset_Id{0xc7,9}
    PCG :: base.Asset_Id{0xc7,10}
    folder:=base.test_folder(t,"pcg-promote")
    if folder=="" {return}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    crate:asset.Scene;asset.scene_init(&crate,&types,CRATE)
    asset.scene_entity_add(&crate,1,0,"Crate")
    crate.doc.kind=asset.KIND_PREFAB
    testing.expect_value(t,asset.scene_save(&crate,fmt.tprintf("%s/crate.prefab",folder)),asset.Error.None)
    asset.scene_destroy(&crate)
    s:Pcg_Source
    tree,_,bush:=forest(&s)
    trunk,_:=source_layer(&s,tree)
    trunk.asset=CRATE
    bytes,error:=source_bytes(&s,PCG,&types)
    source_destroy(&s)
    if !testing.expect_value(t,error,asset.Error.None) {return}
    testing.expect(t,os.write_entire_file(fmt.tprintf("%s/trees.pcg",folder),bytes)==nil)
    delete(bytes)
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=folder,capacity=16})) {return}
    defer host.assets_destroy(&assets)
    testing.expect(t,host.assets_scan(&assets))
    testing.expect(t,host.assets_scene(&assets,CRATE)!=nil,"the prefab is loaded")
    f:Pcg_Test
    if !test_init(t,&f) {return}
    defer test_destroy(&f)
    f.assets=&assets
    place:=mm.Transform{position={100,2,-50},rotation=1,scale={1,1,1}}
    graph:=core.create(&f.entities)
    core.add(&f.ids,graph,core.Id{value=500})
    core.add(&f.graphs,graph,Pcg_Graph{source=PCG})
    core.add(&f.worlds,graph,core.World_Transform{transform=place})
    core.add(&f.volumes,graph,volume.box({15,10,15}))
    test_world_settle(&f.w)
    app:=host.App{assets=&assets,allocator=context.allocator}
    defer host.app_content_destroy(&app)
    library:Pcg_Library
    defer pcg_library_free(&library)
    pcg_load(&f.data,core.read(&f.graphs),&app,&library,&f.problems)
    host.app_content_adopt(&app)
    pcg_load(&f.data,core.read(&f.graphs),&app,&library,&f.problems)
    if !testing.expect(t,len(f.data.entries)==1 && f.data.entries[0].issue.kind==.None,"the source is read from its file") {return}
    testing.expect_value(t,f.data.entries[0].source.allocator.procedure,runtime.heap_allocator().procedure)
    test_step(&f)
    test_step(&f)
    placed,_,ok:=pcg_cell(&f.generated,graph,{0,0})
    trees:=of_layer(placed,tree)
    if !testing.expect(t,ok && len(trees)>0) {return}
    chosen:=trees[0]
    entities:=core.count(&f.transforms)
    pcg_promote(&f.promote,{graph,{0,0},chosen.id})
    test_step(&f)
    // The index of what is taken out is made again at the next tick.
    test_step(&f)
    testing.expect_value(t,core.count(&f.suppressed),1)
    page:=core.at(&f.suppressed,0)
    testing.expect(t,page.count==1 && page.items[0].id==chosen.id,"the point is taken out")
    after,_,_:=pcg_cell(&f.generated,graph,{0,0})
    _,still:=placed_find(after,chosen.id)
    testing.expect(t,!still)
    spawned:=core.NONE
    for row in 0..<core.count(&f.names) {
        name:=core.at(&f.names,row)
        if base.text_get(name.text[:])=="Crate" {spawned=core.entity_at(&f.names,row)}
    }
    if !testing.expect(t,spawned!=core.NONE && core.count(&f.transforms)>entities,"its prefab is spawned") {return}
    at,_:=core.get(&f.transforms,spawned)
    want:=mm.transform_compose(place,{position=chosen.position,rotation=chosen.rotation,scale=chosen.scale})
    testing.expect(t,linalg.length(at.position-want.position)<1e-3,"where it stood in the world")
    testing.expect(t,abs(linalg.dot(at.rotation,want.rotation))>0.9999)
    // A point of a layer without a prefab is taken out, and says why it was not promoted.
    bushes:=of_layer(after,bush)
    if !testing.expect(t,len(bushes)>0) {return}
    before:=f.problems.count
    pcg_promote(&f.promote,{graph,{0,0},bushes[0].id})
    test_step(&f)
    test_step(&f)
    testing.expect(t,f.problems.count>before)
    testing.expect_value(t,core.at(&f.suppressed,0).count,u32(2))
}

// Hostile inputs: a ground of NaN places nothing, a program that cannot run
// and work memory that runs out place nothing and say so, and requests of
// cells and points that are not there take nothing.
@(test)
hostile_inputs_place_nothing_and_never_crash :: proc(t:^testing.T) {
    s:Pcg_Source
    forest(&s)
    defer source_destroy(&s)
    testing.expect(t,source_layer_texts(&s,1,"perlin2(x*0.1, z*0.1) + height*0 + 0.5"))
    if !testing.expect_value(t,source_compile(&s).kind,Pcg_Issue_Kind.None) {return}
    scratch:Pcg_Scratch
    if !testing.expect(t,scratch_init(&scratch)) {return}
    defer scratch_destroy(&scratch)
    heights:[81]f32
    kept:[KEPT_WORDS]u64
    for &h in heights {h=NO_GROUND}
    cin:=Pcg_Cell_Input{source=&s,seed=1,coord={0,0},ground={cell_size=32,samples=9,heights=heights[:],weights=make([]Layer_Weights,81,context.temp_allocator),kept=kept[:]},frame=linalg.MATRIX4F32_IDENTITY,domain=unbounded(),share=1}
    out:=make([dynamic]Placed,context.temp_allocator)
    testing.expect(t,cell_generate(&cin,&scratch,&out) && len(out)==0,"no ground, nothing")
    // Coordinates far out and a cell of extreme coordinates.
    for &h in heights {h=1e30}
    cin.coord={COORD_MAX,-COORD_MAX}
    testing.expect(t,cell_generate(&cin,&scratch,&out))
    for p in out {testing.expect(t,p.position.x-p.position.x==0,"what stands is finite")}
    clear(&out)
    // A program whose code was damaged does not run, and nothing is appended.
    for &h in heights {h=0}
    cin.coord={0,0}
    held:=s.compiled[0].field.code[0]
    s.compiled[0].field.code[0].dst=200
    testing.expect(t,!cell_generate(&cin,&scratch,&out) && len(out)==0)
    s.compiled[0].field.code[0]=held
    // Out of memory: the work memory of an arena too small for the cell.
    buffer:=make([]u8,96*1024)
    defer delete(buffer)
    arena:mem.Arena
    mem.arena_init(&arena,buffer)
    small:Pcg_Scratch
    if scratch_init(&small,mem.arena_allocator(&arena)) {
        testing.expect(t,!cell_generate(&cin,&small,&out) && len(out)==0,"without memory nothing is appended")
    }
    testing.expect(t,!scratch_init(&small,mem.nil_allocator()),"without any memory there is no work memory")
    // A source not compiled places nothing.
    source_compiled_free(&s)
    testing.expect(t,cell_generate(&cin,&scratch,&out) && len(out)==0)
    // Lookups of what is not there.
    testing.expect(t,data_find(nil,{1,1})==nil && generated_graph(nil,core.NONE)==nil && ground_owner(nil,core.NONE).row==nil && suppressed_owner(nil,core.NONE).row==nil)
    _,_,found:=pcg_cell(nil,core.NONE,{0,0})
    testing.expect(t,!found)
    cell,_:=ground_cell({},{0,0})
    testing.expect(t,cell.absent)
    // NaN and infinite places fall in some cell, and a mask of no zone is 0.
    coord,local:=cell_of(32,{f32(0h7fc00000),f32(0h7f800000)})
    testing.expect(t,coord.x<=COORD_MAX && local.x>=0 && local.y>=0)
    testing.expect_value(t,zone_mask(nil,0,{0,0,0}),f32(0))
}

@(private="file")
hills_open :: proc(w:core.World_Read) -> (core.Ground_Query,bool) {
    probe :: proc(user:rawptr,origins:[][3]f32,down:[3]f32,hits:[]core.Ground_Hit,found:[]core.Ground_Found) {
        f:=cast(^Pcg_Test)user
        f.probes+=len(origins)
        for origin,k in origins {
            height:=2*math.sin(origin.x*0.7)+math.cos(origin.z*0.9)
            hits[k],found[k]={point={origin.x,height,origin.z},normal={0,1,0},weights={0,255,0,0},layers={1={7,7}}},.Ground
        }
    }
    return {user=w.data,probe=probe,spacing=0.5},true
}

// A tile asks the ground for its samples in blocks: each sample, of a whole
// tile or of a sparse one, is what a line of its own finds in the frame of
// the graph, past the first block and in a last one that is not full.
@(test)
the_samples_of_a_tile_are_those_of_a_line_each :: proc(t:^testing.T) {
    f:=new(Pcg_Test);defer free(f)
    q,_:=hills_open({data=f})
    frame:=mm.Transform{position={12,3,-7},rotation=mm.quat_axis_angle({0,1,0},0.4),scale={1,1,1}}
    N :: 17
    keys:[PROBE_LINES+5]u16
    for &key,i in keys {key=u16(i*4)}
    for named in ([2][]u16{nil,keys[:]}) {
        heights:[N*N]f32
        weights:[N*N]Layer_Weights
        count:=len(named)>0?len(named):N*N
        w:=Tile_Work{task={coord={2,-1}},frame_world=mm.transform_matrix(frame),cell_size=32,samples=N,keys=named,heights=heights[:count],weights=weights[:count]}
        w.frame_local,_=mm.transform_inverse_matrix(frame)
        testing.expect(t,tile_sample(&q,&w) && f.probes==count)
        for i in 0..<count {
            k:=len(named)>0?int(named[i]):i
            at:=mm.mat4_point(w.frame_world,cell_corner(32,{2,-1})+{f32(k%N)*2,0,f32(k/N)*2})
            hit,_:=core.ground_along(q,at,-(w.frame_world*[4]f32{0,1,0,0}).xyz)
            testing.expect_value(t,heights[i],mm.mat4_point(w.frame_local,hit.point).y)
            testing.expect(t,weights[i]=={{255,0,0,0},0})
        }
        f.probes=0
        testing.expect(t,w.layers.count==1 && w.layers.items[0]=={{7,7},{},{},{}})
    }
}

// The ground cache is state of the world: a copy for Play, or a rollback into
// the world it came from, places on its first frame what the world placed,
// without reading the ground again. A world without it reads the whole ground
// again over frames, its cells standing meanwhile on the coarse tiles of
// cells not read yet: what excluding it from the copy (transient) would cost.
@(test)
the_ground_cache_copies_with_the_world_and_spares_reading_it_again :: proc(t:^testing.T) {
    Case :: struct {name:string,rollback,without:bool}
    cases:=[]Case{
        {"Play: a new world from the edited one",false,false},
        {"a rollback into the world it came from",true,false},
        {"a new world without the ground cache",false,true},
    }
    placements :: proc(g:^Pcg_Generated,e:core.Entity) -> (all:[dynamic]Placed) {
        all=make([dynamic]Placed,context.temp_allocator)
        if graph:=generated_graph(g,e);graph!=nil {
            for &cell in graph.cells {if cell.built {append(&all,..cell.placed[:])}}
        }
        return
    }
    for c in cases {
        f:=new(Pcg_Test)
        defer free(f)
        if !test_init(t,f) {return}
        defer test_destroy(f)
        test_world_info(&f.w).ground_query_open=hills_open
        s:Pcg_Source
        forest(&s)
        if !testing.expect_value(t,source_compile(&s).kind,Pcg_Issue_Kind.None) {source_destroy(&s);return}
        graph:=test_graph(f,&s,{8,8})
        core.add(&f.volumes,graph,volume.box({40,10,40}))
        test_world_settle(&f.w)
        for _ in 0..<64 {
            test_step(f)
            if f.probes==0 {break}
        }
        before:=placements(&f.generated,graph)
        bytes:=ground_bytes(&f.ground)
        if !testing.expectf(t,len(before)>0 && bytes>0,"%s: placed %d, ground %d bytes",c.name,len(before),bytes) {continue}
        into:=f
        if c.rollback {
            snapshot:=new(Pcg_World)
            defer free(snapshot)
            if !test_world_init(t,snapshot) {return}
            defer test_world_destroy(snapshot)
            testing.expect(t,test_world_copy(snapshot,&f.w))
            // The world goes on and the ground changes under it, then rolls back.
            ground_tiles({&f.ground.owners[0],&f.ground})[0].revision+=1
            test_step(f)
            testing.expect(t,test_world_copy(&f.w,snapshot))
        } else {
            into=new(Pcg_Test)
            if !test_init(t,into) {free(into);return}
            test_world_info(&into.w).ground_query_open=hills_open
            testing.expect(t,test_world_copy(&into.w,&f.w))
        }
        defer if into!=f {test_destroy(into);free(into)}
        // A copy holds the lists it was given, without the room the world kept to grow them.
        copied:=ground_bytes(&into.ground)
        testing.expectf(t,copied>bytes/2 && (c.rollback || copied<=bytes),"%s: the copy holds %d bytes of ground, the world %d",c.name,copied,bytes)
        if c.without {
            core.value_free(&into.ground,type_info_of(Pcg_Ground))
            into.ground={}
        }
        test_step(into)
        after:=placements(&into.generated,graph)
        if c.without {
            // It places on coarse tiles first, the same once the ground is read again.
            testing.expectf(t,into.probes>0 && !slice.equal(after[:],before[:]),"%s: %d probes, placed as before %v",c.name,into.probes,slice.equal(after[:],before[:]))
            for _ in 0..<16 {
                test_step(into)
                if into.probes==0 {break}
            }
            again:=placements(&into.generated,graph)
            testing.expectf(t,slice.equal(again[:],before[:]),"%s: read again, it places as before",c.name)
            continue
        }
        testing.expectf(t,into.probes==0,"%s: %d probes of the ground",c.name,into.probes)
        testing.expectf(t,slice.equal(after[:],before[:]),"%s: %d placed, %d before",c.name,len(after),len(before))
    }
}

// A ground probe that finds no terrain anywhere: authored points must still
// appear while generated layers wait for ground.
@(private="file")
no_ground_open :: proc(w:core.World_Read) -> (core.Ground_Query,bool) {
    probe :: proc(user:rawptr,origins:[][3]f32,down:[3]f32,hits:[]core.Ground_Hit,found:[]core.Ground_Found) {
        for &hit,k in hits {hit,found[k]={},.None}
    }
    return {user=w.data,probe=probe,spacing=1},true
}

// Authored layers round-trip through .pcg v3, validate strictly against
// hostile data (and reject Scatter piggybacking), move across cell borders
// keeping stable ids, survive absent terrain with zero probes when Authored-only,
// rasterize into Micro occupancy across cell borders, re-bucket on cell_size
// changes, and drop on layer removal.
@(test)
authored_points_round_trip_emit_without_ground_and_occupy_micro :: proc(t:^testing.T) {
    s:Pcg_Source
    source_init(&s)
    defer source_destroy(&s)
    l:=source_layer_add(&s,.Authored,.Macro)
    testing.expect_value(t,l.density,f32(0))
    l.asset,l.radius={0xaa,0xbb},2.5
    sc:=source_layer_add(&s,.Scatter,.Macro)
    sc.asset,sc.density={0xaa,0xbb},0 // density=0 Scatter must NOT accept authored points
    m:=source_layer_add(&s,.Scatter,.Micro)
    m.asset,m.density={0xcc,0xdd},0.5
    // Near the right border of cell (0,0) so its radius reaches into cell (1,0).
    rot:=linalg.normalize(mm.Quat(quaternion(x=0,y=0.3826834,z=0,w=0.9238795)))
    c0,id0,ok0:=source_point_add(&s,l.id,{31.0,4.5,16.0},rot,{1.5,2.0,1.5})
    testing.expect(t,ok0 && c0=={0,0} && point_authored(id0) && point_layer(id0)==l.id && point_ordinal(id0)==1)
    // Hostile adds (including density=0 Scatter piggyback) are refused without mutating state.
    _,_,bad_scatter:=source_point_add(&s,sc.id,{2,0,2},1,{1,1,1})
    _,_,bad_micro:=source_point_add(&s,m.id,{2,0,2},1,{1,1,1})
    _,_,bad_scale:=source_point_add(&s,l.id,{2,0,2},1,{0,1,1})
    _,_,bad_neg:=source_point_add(&s,l.id,{2,0,2},1,{-1,1,1})
    _,_,bad_nan:=source_point_add(&s,l.id,{math.nan_f32(),0,2},1,{1,1,1})
    _,_,bad_rot:=source_point_add(&s,l.id,{2,0,2},0,{1,1,1})
    testing.expect(t,!bad_scatter && !bad_micro && !bad_scale && !bad_neg && !bad_nan && !bad_rot)
    testing.expect_value(t,source_point_count(&s),1)

    // Authored layer invariants: Micro tier, density > 0, and field_expr are rejected.
    bad_authored:Pcg_Source
    testing.expect(t,source_copy(&bad_authored,&s))
    defer source_destroy(&bad_authored)
    bad_authored.layers[0].tier=.Micro
    testing.expect_value(t,source_issue(&bad_authored).kind,Pcg_Issue_Kind.Layer)
    bad_authored.layers[0].tier=.Macro
    bad_authored.layers[0].density=0.1
    testing.expect_value(t,source_issue(&bad_authored).kind,Pcg_Issue_Kind.Layer)
    bad_authored.layers[0].density=0
    testing.expect(t,source_layer_texts(&bad_authored,l.id,"1"))
    testing.expect_value(t,source_issue(&bad_authored).kind,Pcg_Issue_Kind.Layer)

    // Move across a cell boundary preserves stable id and prunes the empty source cell.
    moved_src:Pcg_Source
    testing.expect(t,source_copy(&moved_src,&s))
    defer source_destroy(&moved_src)
    mc,mok:=source_point_move(&moved_src,{0,0},id0,{35.0,6.0,18.0},rot,{2,2,2})
    testing.expect(t,mok && mc=={1,0} && len(moved_src.cells)==1 && moved_src.cells[0].coord=={1,0})
    mpt,mfound:=source_point_find(&moved_src,{1,0},id0)
    testing.expect(t,mfound && mpt.position=={35.0,6.0,18.0} && mpt.scale=={2,2,2})
    fc,_,fok:=source_point_find_id(&moved_src,id0)
    testing.expect(t,fok && fc=={1,0})
    _,bad_mv:=source_point_move(&moved_src,{1,0},id0,{35.0,6.0,18.0},0,{1,1,1})
    testing.expect(t,!bad_mv)

    // Round-trip through binary .pcg v3 bytes.
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    bytes,err:=source_bytes(&s,{0x12,0x34},&types)
    if !testing.expect_value(t,err,asset.Error.None) {return}
    defer delete(bytes)
    file:asset.Asset
    if !testing.expect_value(t,asset.asset_open(&file,bytes),asset.Error.None) {return}
    defer asset.asset_close(&file)
    testing.expect_value(t,file.blob.header.kind_version,u16(PCG_VERSION))
    read:Pcg_Source
    source_init(&read)
    defer source_destroy(&read)
    rid,issue:=source_read(&read,&file,&types)
    if !testing.expect(t,issue.kind==.None && rid=={0x12,0x34}) {return}
    testing.expect_value(t,read.layers[0].kind,Pcg_Layer_Kind.Authored)
    testing.expect_value(t,source_point_count(&read),1)
    pt,found:=source_point_find(&read,{0,0},id0)
    testing.expect(t,found && pt.position=={31.0,4.5,16.0} && pt.scale=={1.5,2.0,1.5})

    // Hostile corruption: point moved outside its cell is rejected.
    corrupt:Pcg_Source
    testing.expect(t,source_copy(&corrupt,&read))
    defer source_destroy(&corrupt)
    corrupt.cells[0].points[0].position.x=99
    testing.expect_value(t,source_issue(&corrupt).kind,Pcg_Issue_Kind.Cell)
    // A rotation that is not of length 1, and an id given twice, are too.
    corrupt.cells[0].points[0]=read.cells[0].points[0]
    testing.expect_value(t,source_issue(&corrupt).kind,Pcg_Issue_Kind.None)
    corrupt.cells[0].points[0].rotation=2
    testing.expect_value(t,source_issue(&corrupt).kind,Pcg_Issue_Kind.Cell)
    corrupt.cells[0].points[0]=read.cells[0].points[0]
    append(&corrupt.cells[0].points,read.cells[0].points[0])
    testing.expect_value(t,source_issue(&corrupt).kind,Pcg_Issue_Kind.Cell)

    // Re-bucketing on cell_size change keeps all points valid, and the paint of its cells.
    rechunk:Pcg_Source
    testing.expect(t,source_copy(&rechunk,&read))
    defer source_destroy(&rechunk)
    painted:=source_cell(&rechunk,{5,5},true)
    resize(&painted.density,PAINT_SAMPLES*PAINT_SAMPLES)
    testing.expect(t,source_rechunk_points(&rechunk,16) && source_valid(&rechunk))
    testing.expect_value(t,rechunk.info.cell_size,f32(16))
    _,moved_found:=source_point_find(&rechunk,{1,1},id0)
    testing.expect(t,moved_found,"31,16 moved from cell (0,0) at 32m to cell (1,1) at 16m")
    painted=source_cell(&rechunk,{5,5})
    testing.expect(t,painted!=nil && len(painted.density)==PAINT_SAMPLES*PAINT_SAMPLES,"the painted cell stays")

    // A cell size that puts more than POINTS_CELL_MAX points in one cell, or
    // that is no cell size, is refused with the source as it was.
    crowded:Pcg_Source
    testing.expect(t,source_copy(&crowded,&read))
    defer source_destroy(&crowded)
    for k in 0..<POINTS_CELL_MAX/2+1 {
        _,_,left:=source_point_add(&crowded,l.id,{10,0,10},1,{1,1,1})
        _,_,right:=source_point_add(&crowded,l.id,{40,0,10},1,{1,1,1})
        if !testing.expectf(t,left && right,"point %d",k) {break}
    }
    held:Pcg_Source
    testing.expect(t,source_copy(&held,&crowded))
    defer source_destroy(&held)
    for size in ([?]f32{64,2,math.nan_f32()}) {
        testing.expectf(t,!source_rechunk_points(&crowded,size),"cell size %v",size)
        same:=crowded.info==held.info && len(crowded.cells)==len(held.cells)
        for &cell,k in crowded.cells {
            if !same {break}
            same=cell.coord==held.cells[k].coord && slice.equal(cell.points[:],held.cells[k].points[:])
        }
        testing.expectf(t,same && source_valid(&crowded),"cell size %v leaves the source as it was",size)
    }

    // Removing the layer removes its authored points and prunes the empty cell.
    testing.expect(t,source_layer_remove(&rechunk,l.id))
    testing.expect_value(t,source_point_count(&rechunk),0)
    testing.expect(t,len(rechunk.cells)==1 && rechunk.cells[0].coord=={5,5},"only the painted cell is left")

    // Runtime with a probe that returns .None everywhere: authored point still emits,
    // and its radius (2.5 * 1.5 = 3.75m at x=31) occupies cell (1,0) across the border!
    f:=new(Pcg_Test);defer free(f)
    if !test_init(t,f) {return}
    defer test_destroy(f)
    test_world_info(&f.w).ground_query_open=no_ground_open
    graph:=test_graph(f,&read,{0x55,0x66})
    core.add(&f.volumes,graph,volume.box({64,20,64}))
    test_world_settle(&f.w)
    for _ in 0..<8 {test_step(f)}
    placed0,_,ok_c0:=pcg_cell(&f.generated,graph,{0,0})
    testing.expect(t,ok_c0 && len(placed0)==1 && placed0[0].id==id0 && placed0[0].position=={31.0,4.5,16.0})
    cell1:=generated_cell(generated_graph(&f.generated,graph),{1,0})
    if testing.expect(t,cell1!=nil,"neighbour cell (1,0) exists") {
        // Cell (1,0) has no ground so it skipped cell_generate without points; test cell_generate directly on (1,0) with ground to verify 3x3 micro occupancy.
        g_cell:=Pcg_Ground_Cell{cell_size=32,samples=2}
        scratch:Pcg_Scratch
        testing.expect(t,scratch_init(&scratch))
        defer scratch_destroy(&scratch)
        out:=make([dynamic]Placed)
        defer delete(out)
        entry:=data_find(&f.data,{0x55,0x66})
        cin:=Pcg_Cell_Input{source=&entry.source,coord={1,0},ground=g_cell,frame=1}
        testing.expect(t,cell_generate(&cin,&scratch,&out))
        testing.expect(t,occupied_at(&scratch.occupied,32,0.5,16.0),"authored point at x=31 in cell (0,0) with radius 3.75 occupies x=0.5 in cell (1,0)")
    }
    // Play suppression still hides authored points cleanly.
    pcg_suppress_request(&f.suppress,{graph=graph,coord={0,0},id=id0})
    test_step(f);test_step(f)
    placed_after,_,_:=pcg_cell(&f.generated,graph,{0,0})
    testing.expect_value(t,len(placed_after),0)

    // An Authored-only graph needs NO Volume (unbounded) and runs ZERO ground probes.
    ao_src:Pcg_Source
    source_init(&ao_src)
    defer source_destroy(&ao_src)
    ao_layer:=source_layer_add(&ao_src,.Authored,.Macro)
    ao_layer.asset={0xee,0xff}
    ac0,aid0,aok0:=source_point_add(&ao_src,ao_layer.id,{4,2,5},1,{1,1,1})
    ac1,aid1,aok1:=source_point_add(&ao_src,ao_layer.id,{96,3,-40},1,{1,2,1})
    testing.expect(t,aok0 && aok1 && source_compile(&ao_src).kind==.None && !source_uses_ground(&ao_src))
    fa:=new(Pcg_Test);defer free(fa)
    if !test_init(t,fa) {return}
    defer test_destroy(fa)
    test_world_info(&fa.w).ground_query_open=hills_open
    ao_graph:=test_graph(fa,&ao_src,{0x77,0x88}) // NO Volume component!
    test_world_settle(&fa.w)
    for _ in 0..<4 {test_step(fa)}
    testing.expect_value(t,fa.probes,0)
    p0,_,ok_p0:=pcg_cell(&fa.generated,ao_graph,ac0)
    p1,_,ok_p1:=pcg_cell(&fa.generated,ao_graph,ac1)
    testing.expect(t,ok_p0 && len(p0)==1 && p0[0].id==aid0)
    testing.expect(t,ok_p1 && len(p1)==1 && p1[0].id==aid1)
}

@(test)
a_whole_rule_stands_at_every_chance_past_its_weight_and_a_weighed_one_as_much_as_it_weighs :: proc(t:^testing.T) {
    grass:=base.Asset_Id{3,7}
    // Every sample is 60% grass.
    heights:=[4]f32{}
    weights:=[4]Layer_Weights{}
    for &w in weights {w={weights={153,102,0,0},layers=0}}
    layers:=[1]Ground_Layers{{grass,{9,9},{},{}}}
    cin:=Pcg_Cell_Input{ground={cell_size=32,samples=2,heights=heights[:],weights=weights[:],layers=layers[:]}}
    cases:=[?]struct{whole:bool,weight,chance:f32,takes:bool}{
        {false,0.5,0.3,true},  // the chance under what they weigh
        {false,0.5,0.9,false}, // past what they weigh: they stand as densely as they weigh
        {true,0.5,0.9,true},   // whole: every chance past the weight
        {true,0.7,0.1,false},  // under the weight, none
    }
    for tc in cases {
        l:Pcg_Layer
        l.ground_rule={enabled=true,slope={0,math.PI/2},height={-10,10},layers={0=grass},weight=tc.weight,whole=tc.whole}
        mask:=rule_mask(&cin,&l)
        p:=Point{at={16,16},chance=tc.chance,normal={0,1,0}}
        testing.expectf(t,rule_takes(&cin,&l,&mask,p)==tc.takes,"%v: takes %v",tc,!tc.takes)
    }
}

@(test)
ground_layers_canonical_and_reporting :: proc(t:^testing.T) {
    a,b,c:=base.Asset_Id{1,1},base.Asset_Id{1,2},base.Asset_Id{2,1}
    w1,l1:=ground_layers_canonical({200,55,0,0},{b,a,c,{}})
    w2,l2:=ground_layers_canonical({55,200,0,0},{a,b,{},{}})
    testing.expect_value(t,l1,Ground_Layers{a,b,{},{}})
    testing.expect_value(t,l1,l2)
    testing.expect_value(t,w1,[4]u8{55,200,0,0})
    testing.expect_value(t,w2,[4]u8{55,200,0,0})

    // A probe returning >TILE_LAYERS distinct canonical sets in one cell reports pcg.layers
    // only when the graph actually uses ground-layer rules.
    many_layers_probe :: proc(user:rawptr,origins:[][3]f32,down:[3]f32,hits:[]core.Ground_Hit,found:[]core.Ground_Found) {
        for at,k in origins {
            ix:=u64(int(at.x*4)+1000)
            iz:=u64(int(at.z*4)+1000)
            hits[k],found[k]={point={at.x,0,at.z},normal={0,1,0},weights={255,0,0,0},layers={0={9,ix*10000+iz+1}}},.Ground
        }
    }
    many_layers_open :: proc(w:core.World_Read) -> (core.Ground_Query,bool) {
        return {probe=many_layers_probe,spacing=1},true
    }
    Case :: struct {name:string,with_rule:bool,expect_problem:bool}
    cases:=[?]Case{
        {"authored/no ground layer rule stays quiet",false,false},
        {"active ground layer rule reports overflow",true,true},
    }
    for tc in cases {
        f:=new(Pcg_Test);defer free(f)
        if !test_init(t,f) {return}
        defer test_destroy(f)
        test_world_info(&f.w).ground_query_open=many_layers_open
        src:Pcg_Source
        source_init(&src);defer source_destroy(&src)
        l:=source_layer_add(&src,.Scatter,.Macro)
        testing.expect(t,l!=nil)
        l.params.density=0.02
        if tc.with_rule {l.ground_rule={enabled=true,slope={0,1.5},height={-10,10},layers={0={9,1}},weight=0.5}}
        testing.expect_value(t,source_compile(&src),Pcg_Issue{})
        graph:=test_graph(f,&src,{0x77,tc.with_rule?1:2})
        core.add(&f.volumes,graph,volume.box({64,20,64}))
        test_world_settle(&f.w)
        before:=f.problems.count
        for _ in 0..<8 {test_step(f)}
        reported:=f.problems.count>before
        testing.expectf(t,reported==tc.expect_problem,"%s: pcg.layers reported=%v expected=%v",tc.name,reported,tc.expect_problem)
    }
}

// Rollback attribution alternates two tick entries after each step. Both
// have run pcg_bind before either gets to pcg_update on the shared driver.
@(test)
each_parked_tick_spends_its_own_placement_budget :: proc(t:^testing.T) {
    f:Pcg_Test
    if !test_init(t,&f) {return}
    defer test_destroy(&f)
    s:Pcg_Source
    forest(&s)
    if !testing.expect_value(t,source_compile(&s).kind,Pcg_Issue_Kind.None) {source_destroy(&s);return}
    graph:=test_graph(&f,&s,{8,8})
    core.add(&f.volumes,graph,volume.box({35,10,35}))
    test_world_settle(&f.w)
    test_step(&f,.Fixed)
    if !testing.expect(t,len(f.selection.cells)>0) {return}
    first:=f.selection.graphs[0]
    for replay in ([]bool{false,true}) {
        parked:=Pcg_Selection{epoch=f.generated.epoch+1}
        defer pcg_selection_free(&parked)
        pcg_update(&f.generated,&parked,core.ref(&f.data),core.ref(&f.ground),
            core.ref(&f.suppressions),core.read(&f.graphs),core.read(&f.zones),core.read(&f.ids),
            test_where(&f.w),{resimulating=replay},{phase=.Fixed},nil,context.allocator,&f.problems)
        if testing.expect_value(t,len(parked.graphs),1) {
            testing.expect_value(t,parked.graphs[0],first)
            testing.expect_value(t,len(parked.cells),first.count)
        }
    }
}

// The corrected terrain announces the same region at the same revision,
// with different samples. The original placement is in the cache throughout.
@(test)
a_corrected_dig_moves_the_trees_before_foliage_builds_their_colliders :: proc(t:^testing.T) {
    f:Pcg_Test
    if !test_init(t,&f) {return}
    defer test_destroy(&f)
    test_world_info(&f.w).ground_query_open=test_open
    s:Pcg_Source
    tree,_,_:=forest(&s)
    if !testing.expect_value(t,source_compile(&s).kind,Pcg_Issue_Kind.None) {source_destroy(&s);return}
    graph:=test_graph(&f,&s,{8,8})
    core.add(&f.volumes,graph,volume.box({35,10,35}))
    test_world_settle(&f.w)
    test_step(&f,.Fixed)
    saved,first:Pcg_World
    if !test_world_init(t,&saved) {return}
    defer test_world_destroy(&saved)
    if !test_world_init(t,&first) {return}
    defer test_world_destroy(&first)
    if !testing.expect(t,test_world_copy(&saved,&f.w)) {return}
    content:u64
    for height,k in ([3]f32{-1,-4,-1}) {
        if k>0 && !testing.expect(t,test_world_copy(&f.w,&saved)) {return}
        f.height=height
        append(&f.queries.changed.items,mm.Aabb{{-35,-10,-35},{35,10,35}})
        builds:=f.generated.stats.builds
        test_step(&f,.Fixed,{playing=true,resimulating=k>0})
        cell:=generated_cell(generated_graph(&f.generated,graph),{0,0})
        if !testing.expect(t,cell!=nil) {return}
        plants:=of_layer(cell.placed[:],tree)
        if !testing.expect(t,len(plants)>0) {return}
        for p in plants {testing.expect(t,p.collides && abs(p.position.y-height)<1e-4)}
        if k==0 {
            testing.expect(t,test_world_copy(&first,&f.w))
            content=cell.content
        } else if k==1 {testing.expect(t,cell.content!=content)} else {
            testing.expect_value(t,cell.content,content)
            testing.expect_value(t,f.generated.stats.builds,builds)
        }
    }
}

@(test)
a_failed_rebind_preserves_every_cell_and_its_owner :: proc(t:^testing.T) {
    g:Pcg_Generated
    defer pcg_generated_free(&g)
    append(&g.graphs,Generated_Graph{entity=7})
    g.graphs[0].cells=make([dynamic]Generated_Cell,mem.nil_allocator())
    s:=Pcg_Selection{epoch=1}
    defer pcg_selection_free(&s)
    append(&s.graphs,Graph_Selection{state={entity=8},count=2})
    append(&s.cells,Cell_Selection{},Cell_Selection{})
    pcg_bind(&g,core.ref(&s),mem.nil_allocator())
    testing.expect(t,len(g.graphs)==1 && g.graphs[0].entity==7 && g.epoch==0)
    for k in 0..<16 {
        b:=Build{}
        testing.expect(t,build_key(u64(k),&b)&1==1,"zero is reserved for cells without a shared result")
    }
}

@(test)
a_failed_cell_cache_insert_does_not_take_a_hold :: proc(t:^testing.T) {
    g:Pcg_Generated
    defer pcg_generated_free(&g)
    append(&g.graphs,Generated_Graph{entity=7})
    append(&g.graphs[0].cells,Generated_Cell{})
    s:=Pcg_Selection{epoch=1}
    defer pcg_selection_free(&s)
    result:=new(Result)
    result^={holders=1,allocator=context.allocator}
    append(&s.graphs,Graph_Selection{state={entity=8},count=1})
    append(&s.cells,Cell_Selection{content=1,result=result})
    pcg_bind(&g,core.ref(&s),mem.nil_allocator())
    testing.expect(t,g.epoch==0 && result.holders==1 && len(g.cache)==0)
}

@(test)
moving_sources_reorder_work_without_changing_cell_membership :: proc(t:^testing.T) {
    f:=new(Pcg_Test);defer free(f)
    if !test_init(t,f) {return}
    defer test_destroy(f)
    s:Pcg_Source
    source_init(&s)
    defer source_destroy(&s)
    layer:=source_layer_add(&s,.Authored,.Macro)
    layer.asset={4,5}
    for x in ([3]f32{1,65,161}) {
        _,_,ok:=source_point_add(&s,layer.id,{x,0,1},1,{1,1,1})
        testing.expect(t,ok)
    }
    if !testing.expect(t,source_compile(&s).kind==.None) {return}
    e:=test_graph(f,&s,{1,2})
    revision:u32
    for c in ([]struct{x:f32,first,nearest:i32,count:int,changed:bool}{
        {16,0,0,2,true}, {72,0,2,2,false}, {74,0,2,2,false},
        {131,2,5,2,true}, {200,5,5,1,true},
    }) {
        f.streaming.count=1
        f.streaming.items[0]={position={c.x,0,1},ahead={c.x,0,1},distance=64}
        f.streaming.revision+=1
        builds:=f.generated.stats.builds
        test_step(f)
        graph:=generated_graph(&f.generated,e)
        owner:=ground_owner(&f.ground,e)
        if !testing.expect(t,graph!=nil && len(graph.cells)==c.count) {return}
        testing.expect_value(t,graph.cells[0].coord.x,c.first)
        testing.expect_value(t,graph.wants,owner.cells_revision)
        testing.expect_value(t,graph.wants!=revision,c.changed)
        revision=graph.wants
        if !c.changed {testing.expect_value(t,f.generated.stats.builds,builds)}
        wants:=ground_wanted(owner)
        nearest:=wants[0]
        for want in wants {if want.near<nearest.near {nearest=want}}
        testing.expect_value(t,nearest.coord.x,c.nearest)
    }
}

@(test)
bench_moving_zone :: proc(t:^testing.T) {
    if !#config(SPATIAL_CPU_BENCH,false) {return}
    f:Pcg_Test
    if !test_init(t,&f) {return}
    defer test_destroy(&f)
    s:Pcg_Source
    source_init(&s)
    l:=source_layer_add(&s,.Scatter)
    l.density,l.radius=0.125,0
    testing.expect(t,source_layer_texts(&s,l.id,"mask(0)"))
    if !testing.expect(t,source_compile(&s).kind==.None) {source_destroy(&s);return}
    graph:=test_graph(&f,&s,{9,9})
    core.add(&f.volumes,graph,volume.box({127,8,127}))
    moving:core.Entity
    for i in 0..<500 {
        e:=core.create(&f.entities)
        if i==0 {moving=e}
        core.add(&f.zones,e,Pcg_Zone{weight=1})
        core.add(&f.volumes,e,volume.box({12,4,12}))
        p:=[3]f32{16+32*f32(i%25),0,16+32*f32(i/25)}
        core.add(&f.worlds,e,core.World_Transform{transform={position=p,rotation=1,scale=1}})
    }
    test_world_settle(&f.w)
    for _ in 0..<4 {test_step(&f)}
    testing.expect_value(t,len(f.generated.graphs[0].cells),64)
    samples:[31]f64
    before:=f.generated.stats.builds
    for &sample,i in samples {
        core.edit(&f.worlds,moving).position.x=16-32*f32((i+1)%2)
        _=core.edit(&f.zones,moving) // a no-op edit settles away
        start:=time.tick_now()
        test_step(&f)
        sample=time.duration_milliseconds(time.tick_since(start))
    }
    slice.sort(samples[:])
    fmt.printfln("BENCH PCG 1/500 zones %.4f ms, %d builds",samples[len(samples)/2],
        f.generated.stats.builds-before)
}

@(test)
moving_a_mask_rebuilds_only_its_old_and_new_cells_in_blend_order :: proc(t:^testing.T) {
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    context.allocator=mem.tracking_allocator(&tracker)
    f:Pcg_Test
    if !test_init(t,&f) {return}
    defer test_destroy(&f)
    s:Pcg_Source
    source_init(&s)
    l:=source_layer_add(&s,.Scatter)
    l.density,l.radius=0.25,0
    testing.expect(t,source_layer_texts(&s,l.id,"mask(0) + mask(2)"))
    if !testing.expect(t,source_compile(&s).kind==.None) {source_destroy(&s);return}
    graph:=test_graph(&f,&s,{3,8})
    core.add(&f.volumes,graph,volume.box({90,10,90}))
    moving:core.Entity
    for zone,i in ([]Pcg_Zone{
        {zone={priority=1,blend=3},weight=0.2},
        {zone={priority=2,blend=2,mode=.Add},weight=0.7},
        {channel=2,weight=0.1},
        {channel=7,weight=1},
        {zone={priority=-1},weight=0.15},
    }) {
        e:=core.create(&f.entities)
        if i==1 {moving=e}
        core.add(&f.zones,e,zone)
        if i==4 {continue}
        core.add(&f.volumes,e,volume.box({12,5,12}))
        pose:=mm.Transform{position={16,0,16},rotation=1,scale=1}
        core.add(&f.worlds,e,core.World_Transform{transform=pose})
    }
    test_world_settle(&f.w)
    test_step(&f)
    test_step(&f)
    for expected,stage in ([4]u64{2,1,1,0}) {
        before:=f.generated.stats.builds
        switch stage {
        case 0: core.edit(&f.worlds,moving).position.x=-16
        case 1: core.edit(&f.volumes,moving).extents.x=9
        case 2: core.edit(&f.zones,moving).channel=7
        case 3: core.remove(&f.zones,moving)
        }
        test_step(&f)
        testing.expect_value(t,f.generated.stats.builds-before,expected)
        z:=zone_inputs(&f.zones,test_where(&f.w),&f.ids,&f.problems)
        for coord in ([3][2]i32{{0,0},{-1,0},{1,1}}) {
            want:=place(t,&f.data.entries[0].source,coord,zones=z.zones[:])
            got,_,ok:=pcg_cell(&f.generated,graph,coord)
            testing.expect(t,ok && slice.equal(got,want[:]))
        }
    }
    before:=tracker.total_allocation_count
    {
        context.temp_allocator=context.allocator
        pcg_update(&f.generated,&f.selection,core.ref(&f.data),core.ref(&f.ground),
            core.ref(&f.suppressions),core.read(&f.graphs),core.read(&f.zones),core.read(&f.ids),
            test_where(&f.w),{},{},nil,context.allocator,&f.problems)
    }
    testing.expect_value(t,tracker.total_allocation_count,before)
}

// What a layer leaves automatic follows the size of what it places: trees get
// an impostor where its frames are as sharp as the mesh, groundcover is
// scattered on the GPU and thinned first, and a value given by hand, never
// gone and no impostor included, stays as it is.
@(test)
automatic_values_follow_the_size_and_given_ones_stay :: proc(t:^testing.T) {
    box :: proc(diagonal:f32,mesh:=true,opaque:=true) -> Measure {return {known=diagonal>0,mesh=mesh,opaque=opaque,high={diagonal,0,0}}}
    Case :: struct {
        name:string,
        kind:Pcg_Layer_Kind,
        auto:Pcg_Auto_Set,
        measure:Measure,
        density,radius,cull,impostor:f32, // what the layer has before
        collides,child:bool,
        want:Pcg_Layer_Params, // tier, filler, cull_distance and impostor_distance
    }
    ALL :: PCG_AUTO_ALL
    cases:=[?]Case{
        {name="a tree",auto=ALL,measure=box(8),density=0.05,want={tier=.Macro,cull_distance=640,impostor_distance=156}},
        {name="a giant",auto=ALL,measure=box(40),density=0.05,want={tier=.Macro,cull_distance=CULL_AUTO_MAX,impostor_distance=781}},
        {name="glass",auto=ALL,measure=box(8,opaque=false),density=0.05,want={tier=.Macro,cull_distance=400}},
        {name="grass",auto=ALL,measure=box(0.5),density=16,want={tier=.Micro,filler=true,cull_distance=25}},
        {name="sparse flowers",auto=ALL,measure=box(0.5),density=0.2,want={tier=.Macro,filler=true,cull_distance=25}},
        {name="pebbles that collide",auto=ALL,measure=box(0.5),density=16,collides=true,want={tier=.Macro,cull_distance=25}},
        {name="a small prefab",auto=ALL,measure=box(0.5,mesh=false),density=16,want={tier=.Macro,cull_distance=25}},
        {name="spaced",auto=ALL,measure=box(0.5),density=16,radius=0.2,want={tier=.Macro,filler=true,cull_distance=25}},
        {name="the parent of a cascade",auto=ALL,measure=box(0.5),density=16,child=true,want={tier=.Macro,filler=true,cull_distance=25}},
        {name="a crumb",auto=ALL,measure=box(0.1),density=0.5,want={tier=.Macro,filler=true,cull_distance=CULL_AUTO_MIN}},
        {name="nothing measured",auto=ALL,density=16,want={tier=.Macro,cull_distance=CULL_UNMEASURED}},
        {name="never, by hand",auto=ALL-{.Cull,.Impostor},measure=box(8),density=0.05,want={tier=.Macro}},
        {name="gone before its impostor",auto=ALL-{.Cull},measure=box(8),density=0.05,cull=100,want={tier=.Macro,cull_distance=100}},
        {name="an impostor by hand",auto=ALL-{.Impostor},measure=box(8),density=0.05,impostor=500,want={tier=.Macro,cull_distance=1000,impostor_distance=500}},
        {name="all by hand",measure=box(0.5),density=16,cull=77,impostor=33,want={tier=.Macro,cull_distance=77,impostor_distance=33}},
        {name="a module of a fence",kind=.Grammar,auto=ALL,measure=box(4),want={tier=.Macro,cull_distance=200}},
    }
    for c in cases {
        s:Pcg_Source
        source_init(&s)
        defer source_destroy(&s)
        l:=source_layer_add(&s,c.kind)
        testing.expect_value(t,l.auto,PCG_AUTO_ALL)
        l.auto,l.density,l.radius,l.cull_distance,l.impostor_distance,l.collides,l.scale=c.auto,c.density,c.radius,c.cull,c.impostor,c.collides,{1,1}
        if c.child {
            source_layer_add(&s,.Cascade).parent_layer=s.layers[0].id
            l=&s.layers[0]
        }
        layer_derive(&s,l,c.measure)
        testing.expectf(t,l.tier==c.want.tier && l.filler==c.want.filler && l.cull_distance==c.want.cull_distance && l.impostor_distance==c.want.impostor_distance,"%s: %v filler %v cull %v impostor %v",c.name,l.tier,l.filler,l.cull_distance,l.impostor_distance)
    }
    given:Pcg_Source
    source_init(&given)
    defer source_destroy(&given)
    testing.expect(t,.Tier not_in source_layer_add(&given,.Scatter,.Meso).auto,"a tier asked for is not chosen again")
}

// A chosen cell size keeps about CELL_POINTS a cell, stays a power of two and
// leaves room for the widest radius.
@(test)
the_cell_size_follows_the_density_and_the_radius_of_the_layers :: proc(t:^testing.T) {
    Case :: struct {density,radius:f32,tier:Pcg_Tier,want:f32}
    for c in ([?]Case{{0.05,0,.Macro,32},{0.001,0,.Macro,64},{2,0,.Macro,16},{0,0,.Macro,32},{2,6,.Macro,32},{0.001,40,.Macro,256},{8,0,.Micro,32},{100,0,.Micro,16}}) {
        s:Pcg_Source
        source_init(&s)
        defer source_destroy(&s)
        l:=source_layer_add(&s,.Scatter,c.tier)
        l.density,l.radius,l.scale=c.density,c.radius,{1,1}
        size:=cell_size_derive(&s)
        testing.expectf(t,size==c.want,"%v: %v",c,size)
        s.info.cell_size=size
        testing.expectf(t,source_valid(&s),"%v is a valid source",c)
    }
}

// The room of the requests follows the cells the graphs want, settles between
// powers of two and stops at REQUESTS_MAX; a room given by hand stays.
@(test)
the_room_of_the_requests_follows_the_wanted_cells :: proc(t:^testing.T) {
    ground:Pcg_Ground
    defer core.value_free(&ground,type_info_of(Pcg_Ground))
    append(&ground.owners,Ground_Row{})
    testing.expect(t,requests_room(0,nil,8,1024)==1024 && requests_room(0,&ground,8,1024)==1024 && requests_room(7,&ground,8,1024)==7)
    for k in 0..<200 {core.pool_append(&ground.wants,&ground.owners[0].cell_group,Ground_Want{coord={i32(k),0}})}
    testing.expect_value(t,requests_room(0,&ground,8,1024),2048)
    testing.expect_value(t,requests_room(0,&ground,1<<20,1024),REQUESTS_MAX)
}
