package host

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"
import "mirai:asset"
import "mirai:core"
import "mirai:project"
import "mirai:render"
import "mirai:std/base"
import "mirai:std/jobs"
import mm "mirai:std/math"

// Three loads share a frame: each gets a part of what the ones before it
// left; one whose next asset does not fit its part, having taken nothing,
// gets the next frame alone, and the others wait it out.
@(test)
loads_share_each_frame_and_one_that_does_not_fit_gets_the_next_alone :: proc(t:^testing.T) {
    a:Assets
    loads:[3]u64
    for &load in loads {load=assets_load_open(&a)}
    first:=assets_load_share(&a,1,loads[0])
    testing.expect_value(t,first.bytes,LOAD_FRAME_BYTES/3)
    assets_load_spend(&a,0,first.bytes/2)
    second:=assets_load_share(&a,1,loads[1])
    testing.expect_value(t,second.bytes,(LOAD_FRAME_BYTES-first.bytes/2)/2)
    // The third takes nothing: its next asset is larger than its part.
    third:=assets_load_share(&a,1,loads[2])
    testing.expect(t,!third.alone && third.bytes<LOAD_FRAME_BYTES)
    assets_load_alone(&a,loads[2])
    assets_load_alone(&a,loads[0])
    testing.expect_value(t,a.loads.alone,loads[2])

    // The next frame is the third's: the others get nothing before it.
    testing.expect_value(t,assets_load_share(&a,2,loads[0]),Load_Share{})
    alone:=assets_load_share(&a,2,loads[2])
    testing.expect(t,alone.alone && alone.bytes==LOAD_FRAME_BYTES)
    assets_load_spend(&a,0,LOAD_FRAME_BYTES*2)
    testing.expect_value(t,assets_load_share(&a,2,loads[1]).bytes,0)
    // And the frame after is shared again.
    testing.expect_value(t,assets_load_share(&a,3,loads[1]).bytes,LOAD_FRAME_BYTES/3)
    for load in loads {assets_load_close(&a,load)}
    testing.expect_value(t,a.loads.loads,0)
}

// An oversized first asset needs the reserved turn even while its own
// section has the larger time budget. Others must still get their turns.
@(test)
an_urgent_section_cannot_swallow_a_reserved_turn :: proc(t:^testing.T) {
    a:Assets
    urgent,other:=assets_load_open(&a),assets_load_open(&a)
    assets_load_whole(&a,urgent)
    defer assets_load_close(&a,urgent)
    defer assets_load_close(&a,other)
    for owner,i in ([4]u64{urgent,other,urgent,other}) {
        frame:=u64(i+1)
        assets_load_alone(&a,owner)
        if owner==other {testing.expect_value(t,assets_load_share(&a,frame,urgent),Load_Share{})}
        turn:=assets_load_share(&a,frame,owner)
        testing.expect(t,turn.alone && turn.bytes==LOAD_FRAME_BYTES)
        testing.expect_value(t,a.loads.alone,u64(0))
        assets_load_spend(&a,0,LOAD_FRAME_BYTES+1)
    }
}

// A load with nothing on the screen to keep smooth takes far more of each
// frame than the part of any other, and gives it back when it closes.
@(test)
a_load_with_the_whole_frame_takes_more_than_a_shared_part :: proc(t:^testing.T) {
    a:Assets
    load:=assets_load_open(&a)
    shared:=assets_load_share(&a,1,load)
    testing.expect(t,!assets_load_urgent(&a) && !assets_load_urgent(nil))
    assets_load_whole(&a,load)
    whole:=assets_load_share(&a,2,load)
    testing.expect(t,assets_load_urgent(&a) && whole.seconds>shared.seconds*10 && whole.bytes==LOAD_FRAME_BYTES)
    // What it took of the frame counts.
    assets_load_spend(&a,LOAD_WHOLE_FRAME_SECONDS,0)
    testing.expect_value(t,assets_load_share(&a,2,load).seconds,0)
    assets_load_close(&a,load)
    testing.expect(t,!assets_load_urgent(&a))
    testing.expect_value(t,a.loads.whole,0)
}

// What arrives while a scene is not resident has the frames, as a load with
// nothing on the screen does, unless another load has them; it gives them
// back once the scene is.
@(test)
what_arrives_for_a_scene_not_resident_has_the_frames :: proc(t:^testing.T) {
    a:Assets
    stream,other:=assets_load_open(&a),assets_load_open(&a)
    shared:=assets_load_share(&a,1,stream)
    assets_load_follow(&a,stream,true)
    testing.expect(t,assets_load_urgent(&a))
    whole:=assets_load_share(&a,2,stream)
    testing.expect(t,whole.seconds>shared.seconds*10,"a scene that waits takes far more than its part")
    assets_load_follow(&a,stream,false)
    testing.expect(t,!assets_load_urgent(&a))
    testing.expect_value(t,assets_load_share(&a,3,stream).seconds,shared.seconds)
    // Another load that has them keeps them.
    assets_load_whole(&a,other)
    assets_load_follow(&a,stream,true)
    testing.expect_value(t,a.loads.whole,other)
    assets_load_close(&a,other)
    assets_load_close(&a,stream)
}

// A mesh larger than the bytes of a frame, read and checked on another
// thread and given to the assets on this one, loads as asking for it would;
// one whose file changed after it was read is left to whoever asks for it.
// Taken over frames it costs its frame nothing: the renderer sends its
// geometry with the frames that follow.
@(test)
a_mesh_prepared_on_another_thread_loads_as_asking_for_it :: proc(t:^testing.T) {
    root:=base.test_folder(t,"prepared")
    if root=="" {return}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    COUNT :: LOAD_FRAME_BYTES/size_of(asset.Cluster_Vertex)+1024
    vertices:=make([]asset.Vertex,COUNT)
    defer delete(vertices)
    indices:=make([]u32,COUNT-COUNT%3)
    defer delete(indices)
    for &v,i in vertices {v={position={f32(i%1000),f32(i/1000),0},normal=mm.normal_pack({0,0,1})}}
    for &index,i in indices {index=u32(i)}
    BIG :: base.Asset_Id{0x6c6f6164,1}
    SMALL :: base.Asset_Id{0x6c6f6164,2}
    testing.expect_value(t,mesh_save_test(fmt.tprintf("%s/big.mesh",root),&types,BIG,vertices,indices),asset.Error.None)
    testing.expect_value(t,mesh_save_test(fmt.tprintf("%s/small.mesh",root),&types,SMALL,vertices[:3],indices[:3]),asset.Error.None)
    a:Assets
    if !testing.expect(t,assets_init(&a,{root=root,capacity=8})) {return}
    defer assets_destroy(&a)

    Work :: struct {prepared:[2]Assets_Prepared,limits:Assets_Limits}
    work:Work
    for &prepared,i in work.prepared {
        source,found:=assets_source(&a,i==0?BIG:SMALL,runtime.heap_allocator())
        if !testing.expect(t,found) {return}
        prepared.source=source
    }
    work.limits=assets_limits(&a)
    worker:=thread.create_and_start_with_poly_data(&work,proc(work:^Work) {
        types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
        for &prepared in work.prepared {assets_prepare(&prepared,work.limits,&types)}
    })
    thread.join(worker)
    thread.destroy(worker)
    defer {for &prepared in work.prepared {assets_prepared_free(&prepared)}}
    big:=&work.prepared[0]
    testing.expect(t,big.ok && big.cost>LOAD_FRAME_BYTES)
    testing.expect(t,!assets_prepared_split(big),"read for no renderer, it goes whole")
    big.renderer=true
    testing.expect(t,assets_prepared_split(big) && assets_prepared_cost(big)==big.cost)
    testing.expect_value(t,assets_prepared_cost(big,over_frames=true),0)
    big.renderer=false
    small:=&work.prepared[1]
    small.renderer=true
    testing.expect(t,assets_prepared_split(small) && assets_prepared_cost(small,over_frames=true)==0)
    assets_take(&a,big)
    testing.expect(t,assets_loaded(&a,BIG))
    mesh:=assets_mesh(&a,BIG)
    testing.expect(t,mesh!=nil && !mesh.failed && mesh.vertex_count==COUNT-COUNT%3)
    testing.expect_value(t,a.stats.loads,1)

    // The file changed after the job read it: what is taken is not that.
    testing.expect_value(t,mesh_save_test(fmt.tprintf("%s/small.mesh",root),&types,SMALL,vertices[3:6],indices[:3]),asset.Error.None)
    testing.expect(t,assets_refresh(&a,{"small.mesh"}))
    assets_take(&a,&work.prepared[1])
    testing.expect(t,!assets_loaded(&a,SMALL))
}

@(test)
missing_and_wrong_kind_meshes_report_even_after_another_error :: proc(t:^testing.T) {
    root:=base.test_folder(t,"mesh-reference")
    if root=="" {return}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    material:=base.Asset_Id{1,2}
    missing:=base.Asset_Id{3,4}
    if !testing.expect_value(t,asset.material_save(fmt.tprintf("%s/stone.mat",root),&types,
        {id=material,info=asset.MATERIAL_DEFAULTS}),asset.Error.None) {return}
    report :: proc(data:rawptr,level:log.Level,text:string,options:log.Options,location:=#caller_location) {
        if level==.Warning {base.text_set((^[512]u8)(data)[:],text)}
    }
    for id in ([2]base.Asset_Id{missing,material}) {
        a:Assets
        if !testing.expect(t,assets_init(&a,{root=root,capacity=8,error_capacity=2})) {return}
        defer assets_destroy(&a)
        testing.expect(t,assets_mesh_shown(&a,{})==nil)
        if id==material {testing.expect(t,!assets_material(&a,material).failed)}
        testing.expect_value(t,assets_load_problem(&a),"")
        append(&a.errors,Assets_Error{id={7,8},kind=.Texture,problem=.Corrupt,detail=.Hash})
        testing.expect(t,assets_material(&a,{5,6}).failed)
        testing.expect(t,strings.contains(assets_load_problem(&a),"1 invalid asset"))
        buffer:[512]u8
        context.logger=log.Logger{report,&buffer,.Debug,nil}
        mesh:=assets_mesh_shown(&a,id)
        testing.expect(t,mesh!=nil && mesh.failed)
        expected:="stone.mat is not a mesh" if id==material else "Missing mesh"
        problem:=assets_load_problem(&a)
        testing.expect(t,strings.contains(problem,expected),problem)
        testing.expect(t,strings.contains(base.text_get(buffer[:]),expected))
        testing.expect_value(t,a.errors[0].id,id)
        testing.expect_value(t,a.stats.errors_dropped,1)
        testing.expect(t,strings.contains(problem,"2 invalid assets"),problem)
        if id==missing {
            vertices:=[3]asset.Vertex{{position={0,0,0}},{position={1,0,0}},{position={0,0,1}}}
            testing.expect_value(t,mesh_save_test(fmt.tprintf("%s/repaired.mesh",root),&types,id,
                vertices[:],{0,2,1}),asset.Error.None)
            testing.expect(t,assets_refresh(&a,{"repaired.mesh"}) && assets_reload(&a,id))
            testing.expect(t,!assets_mesh_shown(&a,id).failed)
            testing.expect(t,strings.contains(assets_load_problem(&a),"hash"))
        }
    }
}

@(test)
mesh_failures_survive_a_full_log_until_each_reference_recovers :: proc(t:^testing.T) {
    root:=base.test_folder(t,"mesh-errors")
    if root=="" {return}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    first,second,third:=base.Asset_Id{2,3},base.Asset_Id{3,4},base.Asset_Id{4,5}
    vertices:=[3]asset.Vertex{{position={0,0,0}},{position={1,0,0}},{position={0,0,1}}}
    testing.expect_value(t,mesh_save_test(fmt.tprintf("%s/third.mesh",root),&types,third,vertices[:],{0,2,1}),asset.Error.None)
    a:Assets
    if !testing.expect(t,assets_init(&a,{root=root,capacity=2,error_capacity=1})) {return}
    defer assets_destroy(&a)
    testing.expect(t,assets_mesh(&a,first).failed && assets_mesh(&a,second).failed)
    testing.expect(t,strings.contains(assets_load_problem(&a),"2 invalid assets"))
    testing.expect_value(t,mesh_save_test(fmt.tprintf("%s/first.mesh",root),&types,first,vertices[:],{0,2,1}),asset.Error.None)
    testing.expect(t,assets_refresh(&a,{"first.mesh"}) && assets_reload(&a,first))
    testing.expect(t,assets_mesh(&a,second).failed && strings.contains(assets_load_problem(&a),"Missing mesh"))
    testing.expect(t,assets_mesh(&a,third).failed && !assets_loaded(&a,third))
    scope:=assets_scope_create(&a)
    testing.expect(t,assets_scope_set(&a,scope,{third}))
    testing.expect_value(t,assets_collect(&a),2)
    testing.expect(t,strings.contains(assets_load_problem(&a),"No room to load mesh third.mesh"))
    testing.expect(t,!assets_mesh(&a,third).failed)
    testing.expect_value(t,assets_load_problem(&a),"")
    testing.expect(t,!assets_mesh(&a,first).failed && assets_mesh(&a,second).failed)
    testing.expect(t,strings.contains(assets_load_problem(&a),"No room"))
    testing.expect_value(t,assets_collect(&a),1)
    testing.expect_value(t,assets_load_problem(&a),"")
    assets_scope_destroy(&a,scope)
}

@(test)
outdated_mesh_loads_report_the_path_count_and_versions :: proc(t:^testing.T) {
    root:=base.test_folder(t,"stale-mesh")
    if root=="" {return}
    ids:=[2]base.Asset_Id{{1,3},{4,5}}
    for id,i in ids {
        doc:asset.Document
        asset.document_init(&doc,asset.KIND_MESH,id)
        defer asset.document_destroy(&doc)
        doc.kind_version=asset.MESH_VERSION-1
        path:=fmt.tprintf("%s/model%d.mesh",root,i)
        if !testing.expect_value(t,asset.document_save(&doc,path),asset.Error.None) {return}
    }
    a:Assets
    if !testing.expect(t,assets_init(&a,{root=root,capacity=8})) {return}
    defer assets_destroy(&a)
    prepared:Assets_Prepared
    found:bool
    prepared.source,found=assets_source(&a,ids[0],context.allocator)
    if !testing.expect(t,found) {return}
    defer assets_prepared_free(&prepared)
    assets_prepare(&prepared,assets_limits(&a),&a.types)
    testing.expect_value(t,assets_load_problem(&a),"")
    testing.expect_value(t,assets_take(&a,&prepared),Assets_Take.Taken)
    testing.expect(t,strings.contains(assets_load_problem(&a),"1 invalid asset"))
    for id in ids {
        mesh:=assets_mesh(&a,id)
        if !testing.expect(t,mesh!=nil && mesh.failed) {return}
    }
    problem:=assets_load_problem(&a)
    expected:=fmt.tprintf("mesh version mismatch: expected v%d, got v%d",asset.MESH_VERSION,asset.MESH_VERSION-1)
    for part in ([]string{"2 invalid assets","model0.mesh",expected,"mirai migrate"}) {
        testing.expect(t,strings.contains(problem,part),problem)
    }
    // A stale file copied over a packed game can disagree with its current index.
    record,listed:=asset.registry_find(&a.registry,ids[0])
    if !testing.expect(t,listed) {return}
    record.kind_version=asset.MESH_VERSION
    a.indexed=true
    packed:=assets_load_problem(&a)
    for part in ([]string{"model0.mesh",expected,"Rebuild the game"}) {
        testing.expect(t,strings.contains(packed,part),packed)
    }
}

// A load waits while the geometry of a mesh it took over frames goes to the
// GPU, and what it read stays for the renderer to copy from; what the
// renderer no longer sends, or a renderer that is not there, leaves it.
@(test)
a_load_waits_for_the_geometry_of_the_meshes_it_took_over_frames :: proc(t:^testing.T) {
    app:=App{allocator=context.allocator}
    defer app_assets_releases_stop(&app)
    testing.expect(t,!app_assets_uploading(&app))
    app.asset_releases.uploading=make([dynamic]Assets_Prepared)
    append(&app.asset_releases.uploading,Assets_Prepared{kind=.Mesh,mesh_upload={mesh=1,serial=1}})
    testing.expect(t,app_assets_uploading(&app))
    app_assets_releases_step(&app)
    testing.expect(t,!app_assets_uploading(&app) && len(app.asset_releases.uploading)==0)
}

@(private) Building_Model :: struct {mesh:base.Asset_Id}
@(test_world) @(private) Building_World :: struct {using world:Test_World,models:core.Table(Building_Model),plain:core.Table(core.Name)}

// A World a job builds is not read by the marks: what only it names unloads,
// and what it names counts once it is done. A table that never changed and
// one that holds no asset ids are not marked again.
@(test)
the_marks_leave_out_a_world_a_job_builds :: proc(t:^testing.T) {
    root:=base.test_folder(t,"building")
    if root=="" {return}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    vertices:=[3]asset.Vertex{{position={0,0,0},normal=mm.normal_pack({0,1,0})},{position={1,0,0},normal=mm.normal_pack({0,1,0})},{position={0,0,1},normal=mm.normal_pack({0,1,0})}}
    meshes:=[2]base.Asset_Id{{0x6275696c,1},{0x6275696c,2}}
    for id,i in meshes {
        testing.expect_value(t,mesh_save_test(fmt.tprintf("%s/m%d.mesh",root,i),&types,id,vertices[:],{0,2,1}),asset.Error.None)
    }
    assets:Assets
    if !testing.expect(t,assets_init(&assets,{root=root,capacity=8})) {return}
    defer assets_destroy(&assets)

    info,described:=test_info(t,Building_World)
    if !described {return}
    defer test_info_destroy(&info)
    app:=App{info=&info,assets=&assets,allocator=context.allocator}
    app.worlds=make([dynamic]World_Slot)
    defer delete(app.worlds)
    defer assets_marks_free(&app.asset_marks)
    live:=cast(^Building_World)app_world_create(&app)
    built:=cast(^Building_World)app_world_create(&app)
    if !testing.expect(t,live!=nil && built!=nil) {return}
    defer {app_world_free(&app,live);app_world_free(&app,built)}
    for pair in ([2]struct{w:^Building_World,mesh:base.Asset_Id}{{live,meshes[0]},{built,meshes[1]}}) {
        e:=core.create(&pair.w.entities)
        core.add(&pair.w.models,e,Building_Model{pair.mesh})
        core.table_settle(&pair.w.models,&pair.w.entities)
        _=assets_mesh(&assets,pair.mesh)
    }
    app_assets_building(&app,built,true)
    app.seconds=1
    testing.expect_value(t,app_assets_mark(&app),1)
    testing.expect(t,assets_loaded(&assets,meshes[0]) && !assets_loaded(&assets,meshes[1]),"what only the World being built names goes")
    marks:=&app.asset_marks.worlds[0]
    testing.expect(t,marks.columns[0].marked && !marks.columns[1].marked,"a table without asset ids is not marked")
    _=assets_mesh(&assets,meshes[1])
    app_assets_building(&app,built,false)
    app.seconds+=ASSETS_MARK_SECONDS
    testing.expect_value(t,app_assets_mark(&app),0)
    testing.expect(t,assets_loaded(&assets,meshes[1]),"done, what it names counts")
    testing.expect_value(t,len(app.asset_marks.building),0)
}

// Saves a mesh of one level of vertices and indices, as an importer writes it.
@(private)
mesh_save_test :: proc(path:string,types:^asset.Types,id:base.Asset_Id,vertices:[]asset.Vertex,indices:[]u32,slots:[]asset.Material_Slot=nil,flags:asset.Mesh_Flags={}) -> asset.Error {
    g:asset.Mesh_Geometry
    if !asset.mesh_build({vertices=vertices,flags=flags},indices,&g,context.temp_allocator) {return .Invalid}
    return asset.mesh_save(path,types,{id=id,geometry=g,slots=slots})
}

// A job reads the levels of a texture from the one asked for, and names the
// file as their source; what loads far away (tail) reads only the small ones.
@(test)
a_texture_is_read_from_the_level_asked_for :: proc(t:^testing.T) {
    root:=base.test_folder(t,"levels")
    if root=="" {return}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    SIZE :: 512
    mips:=make([dynamic][]u8,context.temp_allocator)
    for side:=SIZE;;side/=2 {
        append(&mips,make([]u8,asset.texture_level_size(.BC5,side,side),context.temp_allocator))
        if side==1 {break}
    }
    ID :: base.Asset_Id{0x6c6576,1}
    testing.expect_value(t,asset.texture_save(fmt.tprintf("%s/stone.tex",root),&types,
        {id=ID,width=SIZE,height=SIZE,format=.BC5,mips=mips[:]}),asset.Error.None)
    a:Assets
    if !testing.expect(t,assets_init(&a,{root=root,capacity=8})) {return}
    defer assets_destroy(&a)
    read :: proc(t:^testing.T,a:^Assets,types:^asset.Types,level:int,tail:bool,
        held:=-1) -> (first,levels:int,source:[2]int) {
        prepared:=Assets_Prepared{level=level}
        found:bool
        prepared.source,found=assets_source(a,ID,runtime.heap_allocator())
        if !testing.expect(t,found) {return}
        // As a renderer that takes every size, without blocks.
        assets_prepare(&prepared,{renderer=true,texture={max_size=4096},tail=tail},types,held=held)
        defer assets_prepared_free(&prepared)
        testing.expect(t,prepared.ok)
        data:=prepared.levels.data
        if len(data.levels)>0 {
            testing.expect(t,data.format==.RGBA8_Unorm &&
                len(data.levels[0])==data.width*data.height*4)
        }
        testing.expect_value(t,prepared.cost,len(prepared.levels.decoded))
        return data.level,len(data.levels),data.source
    }
    first,levels,source:=read(t,&a,&types,0,false)
    testing.expect(t,first==0 && levels==len(mips) && source=={SIZE,SIZE},"every level")
    first,levels,_=read(t,&a,&types,3,false)
    testing.expect(t,first==3 && levels==len(mips)-3,"from the one asked for")
    first,levels,_=read(t,&a,&types,1,false,held=3)
    testing.expect(t,first==1 && levels==2,"only the levels missing from the resident texture")
    first,_,source=read(t,&a,&types,0,true)
    testing.expect(t,SIZE>>uint(first)==render.TEXTURE_TAIL && source=={SIZE,SIZE},"far away, from the side of the tail")
    for i in first-1..=first {
        prepared:=Assets_Prepared{level=i}
        found:bool
        prepared.source,found=assets_source(&a,ID,context.allocator)
        if !testing.expect(t,found) {return}
        defer assets_prepared_free(&prepared)
        assets_prepare(&prepared,{renderer=true,texture={max_size=4096,blocks=true}},&types)
        if !testing.expect(t,prepared.ok) {return}
        data:=prepared.levels.data
        testing.expect_value(t,data.fields,i<first && .Fields in prepared.texture.flags)
        testing.expect_value(t,len(data.levels),len(mips)-i)
    }
}

@(test)
without_a_renderer_texture_jobs_release_their_bytes_before_take :: proc(t:^testing.T) {
    root:=base.test_folder(t,"texture-metadata")
    if root=="" {return}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    GOOD :: base.Asset_Id{0x746578,1}
    SHORT :: base.Asset_Id{0x746578,2}
    pixels:[64*32*4]u8
    doc:asset.Document
    if !testing.expect_value(t,asset.texture_document(&doc,&types,
        {id=GOOD,width=64,height=32,format=.RGBA8,flags={.Srgb},mips={pixels[:]}}),asset.Error.None) {return}
    defer asset.document_destroy(&doc)
    if !testing.expect_value(t,asset.document_save(&doc,fmt.tprintf("%s/good.tex",root)),asset.Error.None) {return}
    // A valid hash and mip directory, with too few texels to decode the level.
    doc.id=SHORT
    table,found:=asset.document_table(&doc,"texels")
    if !testing.expect(t,found) {return}
    if !testing.expect_value(t,asset.document_resize(&doc,table,len(pixels)-1),asset.Error.None) {return}
    if !testing.expect_value(t,asset.document_save(&doc,fmt.tprintf("%s/short.tex",root)),asset.Error.None) {return}

    a:Assets
    if !testing.expect(t,assets_init(&a,{root=root,capacity=8})) {return}
    defer assets_destroy(&a)
    decoder:asset.Decoder
    if !testing.expect_value(t,asset.decoder_init(&decoder),asset.Error.None) {return}
    defer asset.decoder_destroy(&decoder)
    for id,i in ([2]base.Asset_Id{GOOD,SHORT}) {
        prepared:Assets_Prepared
        prepared.source,found=assets_source(&a,id,context.allocator)
        if !testing.expect(t,found) {return}
        defer assets_prepared_free(&prepared)
        assets_prepare(&prepared,assets_limits(&a),&types,&decoder)
        testing.expect(t,prepared.opened && prepared.ok==(id==GOOD))
        testing.expect(t,prepared.file.file==nil && len(prepared.file.owned)==0)
        testing.expect_value(t,assets_take(&a,&prepared),Assets_Take.Taken)
        testing.expect_value(t,a.stats.loads,i+1)
        entry:=assets_texture(&a,id)
        if !testing.expect(t,entry!=nil && entry.failed==(id==SHORT)) {return}
        if id==GOOD {
            testing.expect_value(t,prepared.cost,len(pixels))
            testing.expect(t,entry.width==64 && entry.height==32 && entry.flags=={.Srgb})
        } else if testing.expect_value(t,len(a.errors),1) {
            testing.expect_value(t,a.errors[0],Assets_Error{id=SHORT,kind=.Texture,problem=.Corrupt,detail=.Corrupt})
        }
    }
}

// A texture whose levels take more than the bytes of a frame splits when a
// load takes it over frames: in its frame it costs only its levels of side
// render.TEXTURE_TAIL, which fit the share of a load among others; taken at
// once, or far away with only its small levels, it costs what it reads.
@(test)
a_texture_larger_than_a_frame_costs_its_small_levels_in_the_frame_it_is_taken :: proc(t:^testing.T) {
    root:=base.test_folder(t,"split")
    if root=="" {return}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    SIZE :: 2048
    mips:=make([dynamic][]u8,context.temp_allocator)
    for side:=SIZE;;side/=2 {
        append(&mips,make([]u8,side*side*4,context.temp_allocator))
        if side==1 {break}
    }
    ID :: base.Asset_Id{0x73706c74,1}
    testing.expect_value(t,asset.texture_save(fmt.tprintf("%s/wall.tex",root),&types,{id=ID,width=SIZE,height=SIZE,format=.RGBA8,mips=mips[:]}),asset.Error.None)
    a:Assets
    if !testing.expect(t,assets_init(&a,{root=root,capacity=8})) {return}
    defer assets_destroy(&a)
    prepare :: proc(t:^testing.T,a:^Assets,types:^asset.Types,tail:bool) -> (prepared:Assets_Prepared) {
        found:bool
        prepared.source,found=assets_source(a,ID,runtime.heap_allocator())
        testing.expect(t,found)
        assets_prepare(&prepared,{renderer=true,texture={max_size=4096},tail=tail},types)
        testing.expect(t,prepared.ok)
        return
    }
    near:=prepare(t,&a,&types,false)
    defer assets_prepared_free(&near)
    first:=render.texture_tail_first(near.levels.data)
    testing.expect_value(t,SIZE>>uint(first),render.TEXTURE_TAIL)
    small:=0
    for level in near.levels.data.levels[first:] {small+=len(level)}
    testing.expect(t,assets_prepared_split(&near) && near.cost>LOAD_FRAME_BYTES)
    testing.expect_value(t,assets_prepared_cost(&near),near.cost)
    testing.expect_value(t,assets_prepared_cost(&near,over_frames=true),small)
    // Among three loads its share holds it.
    loads:[3]u64
    for &load in loads {load=assets_load_open(&a)}
    share:=assets_load_share(&a,1,loads[0])
    testing.expect(t,assets_prepared_cost(&near,over_frames=true)<=share.bytes && near.cost>share.bytes)
    for load in loads {assets_load_close(&a,load)}

    far:=prepare(t,&a,&types,true)
    defer assets_prepared_free(&far)
    testing.expect(t,!assets_prepared_split(&far) && assets_prepared_cost(&far,over_frames=true)==far.cost,"its small levels alone go whole")
    // Data whose loader cannot read its levels again goes whole.
    plain:=near.levels.data
    plain.source={}
    testing.expect_value(t,render.texture_tail_first(plain),0)
    // Without a renderer there are no levels to give over frames.
    testing.expect_value(t,assets_take(&a,&near,over_frames=true),Assets_Take.Taken)
    testing.expect(t,assets_loaded(&a,ID))
}

// What a load takes leaves the caller, and a job frees what it read, between
// frames, one job at a time, with what a library hands it; levels that still
// go to the GPU wait for the renderer, and without job threads it is freed
// in the call.
@(test)
what_a_load_read_is_freed_in_a_job :: proc(t:^testing.T) {
    root:=base.test_folder(t,"release")
    if root=="" {return}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    vertices:=[3]asset.Vertex{{position={0,0,0},normal=mm.normal_pack({0,1,0})},{position={1,0,0},normal=mm.normal_pack({0,1,0})},{position={0,0,1},normal=mm.normal_pack({0,1,0})}}
    meshes:=[3]base.Asset_Id{{0x72656c65,1},{0x72656c65,2},{0x72656c65,3}}
    for id,i in meshes {
        testing.expect_value(t,mesh_save_test(fmt.tprintf("%s/m%d.mesh",root,i),&types,id,vertices[:],{0,2,1}),asset.Error.None)
    }
    a:Assets
    if !testing.expect(t,assets_init(&a,{root=root,capacity=8})) {return}
    defer assets_destroy(&a)
    prepare :: proc(t:^testing.T,a:^Assets,types:^asset.Types,id:base.Asset_Id) -> (prepared:Assets_Prepared) {
        found:bool
        prepared.source,found=assets_source(a,id,runtime.heap_allocator())
        testing.expect(t,found)
        assets_prepare(&prepared,{},types)
        testing.expect(t,prepared.ok && prepared.opened)
        return
    }
    app:=App{assets=&a,allocator=context.allocator}
    if !testing.expect(t,jobs.system_init(&app.jobs,{threads=1})) {return}
    defer jobs.system_destroy(&app.jobs)
    rel:=&app.asset_releases

    prepared:=prepare(t,&a,&types,meshes[0])
    testing.expect(t,app_assets_take(&app,&prepared))
    testing.expect(t,assets_loaded(&a,meshes[0]))
    testing.expect(t,prepared.source.id=={} && !prepared.opened,"the caller no longer holds it")
    testing.expect_value(t,len(rel.queued),1)
    // Levels that went, or a renderer that is not there, join the queue.
    append(&rel.uploading,prepare(t,&a,&types,meshes[1]))
    app_assets_releases_step(&app)
    testing.expect(t,len(rel.uploading)==0 && len(rel.queued)==0,"the job has them")
    // A job that frees takes no other until it is done.
    unused:=prepare(t,&a,&types,meshes[2])
    app_assets_release(&app,&unused)
    jobs.wait(&app.jobs,jobs.OWNER,&rel.counter)
    testing.expect_value(t,len(rel.freeing),0)
    testing.expect_value(t,len(rel.queued),1)
    // What a library read goes with the same job.
    freed:=0
    count :: proc(data:rawptr) {(^int)(data)^+=1}
    app_release(&app,{count,&freed})
    testing.expect(t,freed==0 && len(rel.calls)==1,"it waits for the job")
    app_assets_releases_step(&app)
    jobs.wait(&app.jobs,jobs.OWNER,&rel.counter)
    testing.expect_value(t,freed,1)
    app_release(&app,{count,&freed})
    app_assets_releases_stop(&app)
    testing.expect(t,freed==2,"what was left goes when it stops")
    testing.expect(t,rel.queued==nil && rel.freeing==nil && rel.calls==nil && !jobs.pending(&rel.counter))

    alone:=App{assets=&a,allocator=context.allocator}
    inline:=prepare(t,&a,&types,meshes[2])
    app_assets_release(&alone,&inline)
    testing.expect(t,alone.asset_releases.queued==nil && inline.source.id=={},"freed in the call")
    app_release(&alone,{count,&freed})
    testing.expect(t,freed==3 && alone.asset_releases.calls==nil,"called in the call")
}

// The dev player sets up the assets of a project with those of each active
// plugin mounted under its prefix: a mesh of the project and one of a plugin
// load from their files.
@(test)
the_assets_of_a_project_mount_those_of_its_plugins :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"host-plugin-assets")
    if folder=="" {return}
    root:=fmt.tprintf("%s/game",folder)
    plugin:=fmt.tprintf("%s/plugins/pack",root)
    for made in ([]string{fmt.tprintf("%s/assets/props",root),fmt.tprintf("%s/assets/props",plugin)}) {testing.expect(t,os.make_directory_all(made)==nil)}
    m:=project.manifest_default("Game")
    base.text_set(m.plugins[0][:],"pack")
    testing.expect(t,os.write_entire_file(fmt.tprintf("%s/%s",root,project.PROJECT_FILE),project.manifest_text(&m,context.temp_allocator))==nil)
    pm:project.Plugin_Manifest
    base.text_set(pm.name[:],"pack");base.text_set(pm.version[:],"1.0.0")
    pm.parts={.Assets}
    testing.expect(t,os.write_entire_file(fmt.tprintf("%s/%s",plugin,project.PLUGIN_FILE),project.plugin_text(&pm,context.temp_allocator))==nil)
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    crate,rock:=base.Asset_Id{0x7061636b,1},base.Asset_Id{0x7061636b,2}
    vertices:=[3]asset.Vertex{{position={0,0,0},normal=mm.normal_pack({0,1,0})},{position={1,0,0},normal=mm.normal_pack({0,1,0})},{position={0,0,1},normal=mm.normal_pack({0,1,0})}}
    testing.expect_value(t,mesh_save_test(fmt.tprintf("%s/assets/props/crate.mesh",root),&types,crate,vertices[:],{0,2,1}),asset.Error.None)
    testing.expect_value(t,mesh_save_test(fmt.tprintf("%s/assets/props/rock.mesh",plugin),&types,rock,vertices[:],{0,2,1}),asset.Error.None)

    p,error:=project.open(root,"",context.temp_allocator)
    if !testing.expect_value(t,error.code,project.Error_Code.None) {return}
    mounts,ok:=project_assets(&p,context.temp_allocator)
    if !testing.expect(t,ok && len(mounts)>=1) {return}
    testing.expect_value(t,mounts[0].prefix,"plugins/pack")
    a:Assets
    if !testing.expect(t,assets_init(&a,{root=fmt.tprintf("%s/assets",root),mounts=mounts,capacity=8})) {return}
    defer assets_destroy(&a)
    for id in ([2]base.Asset_Id{crate,rock}) {
        loaded:=assets_mesh(&a,id)
        testing.expect(t,loaded!=nil && !loaded.failed && loaded.vertex_count==3)
    }
    found,mounted:=asset.registry_find_path(&a.registry,"plugins/pack/props/rock.mesh")
    testing.expect(t,mounted && found.id==rock)
}
