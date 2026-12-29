package content

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"
import "mirai:asset"
import importer "mirai:cook/import"
import "mirai:cook/records"
import "mirai:core"
import "mirai:std/base"
import "mirai:std/geom"
import "mirai:store"

// A writer with the types alone, as a test makes one: no project.
@(private="file")
writer_test :: proc(w:^Writer,name:string) {
    w.name,w.started=name,time.now()
    asset.types_init(&w.types)
}

@(test)
a_mesh_buffer_is_written_as_a_mesh_with_the_colors_of_its_parts :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"content-mesh")
    w:Writer
    writer_test(&w,"content_test")
    defer asset.types_destroy(&w.types)
    m:geom.Mesh_Buffer
    geom.mesh_buffer_init(&m,context.temp_allocator)
    trunk:=[2]geom.Vec3{{0,0,0},{0,2,0}}
    geom.tube_build(&m,trunk[:],{0.2,0.1})
    geom.mesh_buffer_paint(&m,{0.4,0.2,0.1,1})
    geom.fan_build(&m,{0,2,0},5,{length=1,width=0.3,rise=0.2,droop=0.5,belly=0.3})
    path:=fmt.tprintf("%s/woods/palm.mesh",folder)
    made:=mesh(&w,path,&m)
    testing.expect(t,!w.failed && w.written==1)
    testing.expect_value(t,made,asset.content_id("content_test","mesh",path))
    data,error:=os.read_entire_file(path,context.temp_allocator)
    if !testing.expect_value(t,error,nil) {return}
    file:asset.Asset
    if !testing.expect_value(t,asset.asset_open(&file,data),asset.Error.None) {return}
    defer asset.asset_close(&file)
    view,viewed:=asset.mesh_view(&file,&w.types)
    if !testing.expect_value(t,viewed,asset.Error.None) {return}
    testing.expect(t,.Has_Colors in view.flags,"the paint of a part keeps the colors of its vertices")
    testing.expect(t,view.info.triangle_count>=cast(u32)(len(m.indices)/3),"the mesh keeps its triangles")

    // The same mesh again leaves its file as it is.
    w.started=time.now()
    mesh(&w,path,&m)
    testing.expect(t,!w.failed && w.written==1 && w.unchanged==1,"a file that holds its bytes is not written")

    // What is not a mesh says so and writes nothing.
    empty:geom.Mesh_Buffer
    geom.mesh_buffer_init(&empty,context.temp_allocator)
    other:=fmt.tprintf("%s/woods/none.mesh",folder)
    mesh(&w,other,&empty)
    testing.expect(t,w.failed && !os.exists(other))
}

@(test)
the_triangles_of_a_mesh_buffer_keep_their_materials_at_shared_corners :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"mesh-slots")
    w:Writer
    writer_test(&w,"content_test")
    defer asset.types_destroy(&w.types)
    m:geom.Mesh_Buffer
    geom.mesh_buffer_init(&m,context.temp_allocator)
    append(&m.positions,{0,0,0},{1,0,0},{1,1,0},{0,1,0})
    append(&m.uvs,{0,0},{1,0},{1,1},{0,1})
    for _ in 0..<4 {append(&m.normals,{0,0,1})}
    append(&m.indices,0,1,2,0,2,3)
    append(&m.materials,1,0)
    path:=fmt.tprintf("%s/sheet.mesh",folder)
    mesh(&w,path,&m,{1,1},{2,2})
    if !testing.expect(t,!w.failed) {return}
    data,error:=os.read_entire_file(path,context.temp_allocator)
    if !testing.expect_value(t,error,nil) {return}
    file:asset.Asset
    if !testing.expect_value(t,asset.asset_open(&file,data),asset.Error.None) {return}
    defer asset.asset_close(&file)
    view,viewed:=asset.mesh_view(&file,&w.types)
    if !testing.expect_value(t,viewed,asset.Error.None) {return}
    counts:[2]u32
    for c in view.geometry.clusters[:view.geometry.levels[0].cluster_count] {
        if !testing.expect(t,asset.cluster_slot(c)<2) {return}
        counts[asset.cluster_slot(c)]+=asset.cluster_triangle_count(c)
    }
    testing.expect_value(t,counts,[2]u32{1,1})
    m.materials[1]=2
    other:=fmt.tprintf("%s/bad.mesh",folder)
    mesh(&w,other,&m,{1,1},{2,2})
    testing.expect(t,w.failed && !os.exists(other))
}

// What the writer writes with the codecs of a project is the file the cook's
// repack writes of it, the same chunks compressed the same way: a mesh and a
// table of game data.
@(test)
what_the_writer_writes_is_what_the_repack_of_the_cook_writes :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    folder:=base.test_folder(t,"content-repack")
    w:Writer
    writer_test(&w,"content_test")
    defer asset.types_destroy(&w.types)
    w.types.codecs=.Compressed
    m:geom.Mesh_Buffer
    geom.mesh_buffer_init(&m)
    // Enough clusters that the tables of the mesh shrink when compressed.
    geom.icosphere_build(&m,1,5)
    path:=fmt.tprintf("%s/ball.mesh",folder)
    mesh(&w,path,&m)
    if !testing.expect(t,!w.failed) {return}
    e:records.Edit
    if !testing.expect_value(t,records.create({7,7},fmt.tprintf("%s/items.records",folder),"","Item",&e),"") {return}
    defer records.destroy(&e)
    column:asset.Records_Column
    base.text_set(column.name[:],"stack")
    column.kind=.Int
    if !testing.expect_value(t,records.column_add(&e,nil,column),"") {return}
    for name in ([]string{"sword","shield","potion"}) {
        row:=make([]u8,records.row_size(&e))
        copy(row,e.defaults)
        testing.expect(t,records.row_put(&e,records.id_of_name(name,e.ids[:]),name,row))
    }
    table,problem:=records.file_bytes(&e,&w.types)
    if !testing.expect_value(t,problem,"") {return}
    saved,_:=os.read_entire_file(path,context.temp_allocator)
    for bytes,what in ([2][]u8{saved,table}) {
        repacked,error:=asset.document_repack(bytes,.Fast,.Compressed)
        testing.expect_value(t,error,asset.Error.None)
        testing.expectf(t,string(bytes)==string(repacked),"%s: the writer and a repack write other bytes (%d and %d)",what==0?"mesh":"records",len(bytes),len(repacked))
    }
}

// A transform goes to the document of a scene as the keys of its entity, its
// rotation whole.
@(test)
a_transform_is_written_as_the_keys_of_its_entity :: proc(t:^testing.T) {
    testing.expect_value(t,transform(core.Transform{position={1,2.5,-3},rotation=quaternion(w=0.5,x=0.5,y=-0.5,z=0.5),scale={1,1,2}}),`"position":[1,2.5,-3],"rotation":[0.5,-0.5,0.5,0.5],"scale":[1,1,2]`)
}

// Images of one name in two folders, imported by a tool in one run: each is
// written as a texture of its own beside its source, and the registry of the
// tool lists both.
@(test)
a_tool_imports_images_of_one_name_in_two_folders_as_two_textures :: proc(t:^testing.T) {
    root:=base.test_folder(t,"content-import")
    if root=="" {return}
    w:Writer
    writer_test(&w,"content_test")
    defer asset.types_destroy(&w.types)
    w.root,w.assets_root=root,fmt.tprintf("%s/assets",root)
    os.make_directory_all(w.assets_root)
    asset.registry_init(&w.registry,w.assets_root)
    defer asset.registry_destroy(&w.registry)
    data,_:=os.read_entire_file(#directory+"/../../demo/assets/surfaces/bricks/bricks_color.png",context.temp_allocator)
    if !testing.expect(t,len(data)>0) {return}
    for folder in ([]string{"fx_a","fx_b"}) {
        path:=fmt.tprintf("%s/%s/spark.png",w.assets_root,folder)
        testing.expect(t,source_write(&w,path,data))
        report,imported:=import_source(&w,path)
        if !testing.expectf(t,imported,"%s imports",path) {return}
        importer.report_destroy(&report)
    }
    testing.expect(t,!w.failed)
    ids:[2]base.Asset_Id
    for path,i in ([]string{"fx_a/spark.tex","fx_b/spark.tex"}) {
        found,listed:=asset.registry_find_path(&w.registry,path)
        testing.expectf(t,listed && found.state==.Asset,"the registry of the tool lists %s",path)
        ids[i]=found.id
    }
    testing.expect(t,ids[0]!={} && ids[0]!=ids[1],"each is an asset of its own")
}

@(test)
typed_patches_preserve_other_rows_and_discard_failed_edits :: proc(t:^testing.T) {
    Patch_Value :: struct {weight:i32}
    root:=base.test_folder(t,"content-patch")
    if root=="" {return}
    w:Writer
    writer_test(&w,"content_test")
    defer asset.types_destroy(&w.types)
    asset.registry_init(&w.registry,root)
    defer asset.registry_destroy(&w.registry)
    tables:=[1]core.Table_Info{{name="Patch_Value",type=Patch_Value}}
    w.world.tables=tables[:]
    path:=fmt.tprintf("%s/room.scene",root)
    scene:asset.Scene
    id:=base.Asset_Id{3,1}
    if !testing.expect_value(t,asset.scene_init(&scene,&w.types,id),asset.Error.None) {return}
    defer asset.scene_destroy(&scene)
    for entity in ([2]base.Entity_Id{1,2}) {
        asset.scene_entity_add(&scene,entity,0,"Prop")
        if !testing.expect_value(t,scene_patch_set(&w,&scene,entity,Patch_Value{3}),asset.Error.None) {return}
    }
    if !testing.expect_value(t,asset.scene_save(&scene,path),asset.Error.None) {return}
    if !testing.expect_value(t,asset.registry_scan(&w.registry),asset.Error.None) {return}

    patch :: proc(w:^Writer,s:^asset.Scene,_:rawptr) -> asset.Error {
        value,found:=scene_patch_get(w,s,1,Patch_Value)
        if !found {return .Not_Found}
        value.weight=11
        asset.scene_entity_rename(s,1,"Heavy Prop") or_return
        return scene_patch_set(w,s,1,value)
    }
    testing.expect(t,scene_patch(&w,"assets/room.scene",patch))
    testing.expect(t,scene_patch(&w,"room.scene",patch))
    testing.expect_value(t,w.written,1)
    testing.expect_value(t,w.unchanged,1)
    before,_:=os.read_entire_file(path,context.temp_allocator)
    testing.expect(t,!scene_patch(&w,"room.scene",proc(w:^Writer,s:^asset.Scene,_:rawptr) -> asset.Error {
        scene_patch_set(w,s,1,Patch_Value{50}) or_return
        return .Invalid
    }))
    after,_:=os.read_entire_file(path,context.temp_allocator)
    testing.expect(t,string(before)==string(after))
    loaded:asset.Scene
    if !testing.expect_value(t,asset.scene_load(&loaded,&w.types,path),asset.Error.None) {return}
    defer asset.scene_destroy(&loaded)
    testing.expect_value(t,loaded.doc.id,id)
    testing.expect_value(t,asset.scene_entity(&loaded,0).name,"Heavy Prop")
    for entity in ([2]base.Entity_Id{1,2}) {
        value,found:=scene_patch_get(&w,&loaded,entity,Patch_Value)
        testing.expect(t,found)
        testing.expect_value(t,value.weight,i32(11 if entity==1 else 3))
    }
    // The game gave the component a field after the file was written: it is kept too.
    Grown :: struct {weight:i32,height:f32}
    tables[0]={name="Patch_Value",type=Grown,default=proc(dst:rawptr) {(^Grown)(dst)^={height=2}}}
    testing.expect_value(t,scene_patch_set(&w,&loaded,1,Grown{5,7}),asset.Error.None)
    for want,i in ([2]Grown{{5,7},{3,2}}) {
        value,found:=scene_patch_get(&w,&loaded,base.Entity_Id(i+1),Grown)
        testing.expect(t,found && value==want)
    }
}

Build_Lamp :: struct {range:f32,on:bool}

// A writer over a folder of assets with the stored component Build_Lamp.
@(private="file")
writer_assets :: proc(t:^testing.T,w:^Writer,name:string) -> bool {
    root:=base.test_folder(t,name)
    if root=="" {return false}
    writer_test(w,"content_test")
    w.root,w.assets_root=root,root
    asset.registry_init(&w.registry,root)
    tables:=new([1]core.Table_Info,context.temp_allocator)
    tables[0]={name="Build_Lamp",type=Build_Lamp}
    w.world.tables=tables[:]
    return true
}

// A prefab and a scene that places it, built from typed values: written once, the same bytes
// again on a second run (ids follow the paths of the entities), and read back with their
// hierarchy, components, instance and override.
@(test)
typed_scenes_and_prefabs_round_trip_with_ids_from_their_paths :: proc(t:^testing.T) {
    w:Writer
    if !writer_assets(t,&w,"content-build-scene") {return}
    defer asset.types_destroy(&w.types)
    defer asset.registry_destroy(&w.registry)
    build :: proc(w:^Writer,range:f32) -> bool {
        p:Scene_Doc
        scene_begin(w,&p,"assets/props/crate.prefab")
        crate:=entity_add(&p,"Crate")
        entity_component(crate,Build_Lamp{range=0.5})
        entity_component(entity_child(crate,"Lid"),Build_Lamp{range=1})
        if !prefab_save(&p) {return false}
        d:Scene_Doc
        scene_begin(w,&d,"arena/room.scene")
        room:=entity_add(&d,"Room")
        entity_component(entity_child(room,"Lamp"),Build_Lamp{range=range,on=true})
        placed:=entity_prefab(room,"Crate_1","props/crate.prefab")
        entity_component(placed,Build_Lamp{range=2})
        return scene_save(&d)
    }
    testing.expect(t,build(&w,6))
    testing.expect(t,!w.failed && w.written==2 && w.unchanged==0)
    testing.expect(t,build(&w,6))
    testing.expect_value(t,w.unchanged,2)

    crate,listed:=asset.registry_find_path(&w.registry,"props/crate.prefab")
    testing.expect(t,listed && asset.registry_prefab(crate) && crate.id==asset.content_id("content_test","scene","props/crate.prefab"))
    scene:asset.Scene
    if !testing.expect_value(t,asset.scene_load(&scene,&w.types,fmt.tprintf("%s/arena/room.scene",w.root),context.temp_allocator),asset.Error.None) {return}
    testing.expect_value(t,asset.scene_entity_count(&scene),4)
    names:=map[string]asset.Entity_Record{}
    defer delete(names)
    for row in 0..<asset.scene_entity_count(&scene) {record:=asset.scene_entity(&scene,row);names[record.name]=record}
    room,lamp,placed,lid:=names["Room"],names["Lamp"],names["Crate_1"],names["Lid"]
    testing.expect(t,room.id!=0 && lamp.parent==room.id && placed.parent==room.id && lid.parent==placed.id)
    value,found:=scene_patch_get(&w,&scene,lamp.id,Build_Lamp)
    testing.expect(t,found && value.range==6 && value.on)
    instance,placed_found:=asset.scene_instance(&scene,placed.id)
    testing.expect(t,placed_found && instance.prefab==crate.id)
    value,found=scene_patch_get(&w,&scene,placed.id,Build_Lamp)
    testing.expect(t,found && value.range==2 && asset.scene_overridden(&scene,placed.id,base.name_hash("Build_Lamp"),""))
    value,found=scene_patch_get(&w,&scene,lid.id,Build_Lamp)
    testing.expect(t,found && value.range==1,"a member keeps the values of its prefab")
    asset.scene_destroy(&scene)

    // A change rewrites the scene alone, with the same ids.
    testing.expect(t,build(&w,8))
    testing.expect_value(t,w.written,3)
    if !testing.expect_value(t,asset.scene_load(&scene,&w.types,fmt.tprintf("%s/arena/room.scene",w.root),context.temp_allocator),asset.Error.None) {return}
    _,kept:=asset.scene_entity_find(&scene,lamp.id)
    testing.expect(t,kept)
    asset.scene_destroy(&scene)

    // Siblings of one name, a prefab of two roots, an unknown prefab or component: nothing is written.
    written:=w.written
    d:Scene_Doc
    scene_begin(&w,&d,"arena/twins.scene")
    entity_add(&d,"Twin");entity_add(&d,"Twin")
    testing.expect(t,!scene_save(&d))
    scene_begin(&w,&d,"props/pair.prefab")
    entity_add(&d,"A");entity_add(&d,"B")
    testing.expect(t,!prefab_save(&d))
    scene_begin(&w,&d,"arena/other.scene")
    testing.expect(t,entity_prefab(entity_add(&d,"Root"),"X","props/none.prefab").id==0)
    testing.expect(t,!entity_component(entity_add(&d,"Odd"),core.Id{}))
    testing.expect(t,!scene_save(&d))
    testing.expect(t,w.failed && w.written==written && !os.exists(fmt.tprintf("%s/arena/twins.scene",w.root)) && !os.exists(fmt.tprintf("%s/props/pair.prefab",w.root)))
}

// A prefab placed at the root of a scene, and a member of it found by its path under the placed
// root, whose component entity_component overrides while the others keep the prefab's. A path no
// member has is refused, and nothing is written.
@(test)
a_prefab_placed_at_the_root_has_its_members_found_and_overridden :: proc(t:^testing.T) {
    w:Writer
    if !writer_assets(t,&w,"content-build-root-prefab") {return}
    defer asset.types_destroy(&w.types)
    defer asset.registry_destroy(&w.registry)
    p:Scene_Doc
    scene_begin(&w,&p,"props/crate.prefab")
    crate:=entity_add(&p,"Crate")
    lid:=entity_child(crate,"Lid")
    entity_component(lid,Build_Lamp{range=1})
    entity_component(entity_child(lid,"Hinge"),Build_Lamp{range=4})
    testing.expect(t,prefab_save(&p))
    d:Scene_Doc
    scene_begin(&w,&d,"arena/yard.scene")
    placed:=scene_prefab(&d,"Crate_0","props/crate.prefab")
    hinge:=entity_find(placed,"Lid/Hinge")
    testing.expect(t,hinge.id!=0 && hinge.path=="Crate_0/Lid/Hinge")
    testing.expect(t,entity_component(hinge,Build_Lamp{range=3,on=true}))
    testing.expect(t,scene_save(&d))

    scene:asset.Scene
    if !testing.expect_value(t,asset.scene_load(&scene,&w.types,fmt.tprintf("%s/arena/yard.scene",w.root),context.temp_allocator),asset.Error.None) {return}
    defer asset.scene_destroy(&scene)
    names:=map[string]asset.Entity_Record{}
    defer delete(names)
    for row in 0..<asset.scene_entity_count(&scene) {record:=asset.scene_entity(&scene,row);names[record.name]=record}
    root,inner,deepest:=names["Crate_0"],names["Lid"],names["Hinge"]
    testing.expect(t,root.id!=0 && root.parent==0 && inner.parent==root.id && deepest.parent==inner.id && deepest.id==hinge.id)
    instance,found:=asset.scene_instance(&scene,root.id)
    prefab,_:=asset.registry_find_path(&w.registry,"props/crate.prefab")
    testing.expect(t,found && instance.prefab==prefab.id)
    value,has:=scene_patch_get(&w,&scene,deepest.id,Build_Lamp)
    testing.expect(t,has && value.range==3 && value.on && asset.scene_overridden(&scene,deepest.id,base.name_hash("Build_Lamp"),""))
    value,has=scene_patch_get(&w,&scene,inner.id,Build_Lamp)
    testing.expect(t,has && value.range==1 && !asset.scene_overridden(&scene,inner.id,base.name_hash("Build_Lamp"),""),"the others keep the prefab's")

    written:=w.written
    for path in ([]string{"Hinge","Lid/","","Lid//Hinge","Lid/Hinge/Pin"}) {
        scene_begin(&w,&d,"arena/odd.scene")
        testing.expectf(t,entity_find(scene_prefab(&d,"Crate_0","props/crate.prefab"),path).id==0,"%q is refused",path)
        testing.expect(t,!scene_save(&d))
    }
    testing.expect(t,w.written==written && !os.exists(fmt.tprintf("%s/arena/odd.scene",w.root)))
}

// A material from its values and program, and the document of a kind the library does not know
// made by its build procedure: each with the id of its path, unchanged on a second run.
@(test)
materials_and_documents_are_written_from_typed_values :: proc(t:^testing.T) {
    w:Writer
    if !writer_assets(t,&w,"content-build-material") {return}
    defer asset.types_destroy(&w.types)
    defer asset.registry_destroy(&w.registry)
    info:=asset.MATERIAL_DEFAULTS
    info.base_color,info.roughness={0.8,0.2,0.1},0.3
    tint:asset.Material_Parameter
    base.text_set(tint.name[:],"tint");tint.kind,tint.components=.Float,3;tint.value={1,0.5,0.25,0}
    made:=material_write(&w,"assets/surfaces/rust.mat",info,{tint},"rust_surface")
    testing.expect(t,!w.failed && made==asset.content_id("content_test","mat","surfaces/rust.mat"))
    testing.expect(t,material_write(&w,"surfaces/rust.mat",info,{tint},"rust_surface")==made && w.unchanged==1)
    data,_:=os.read_entire_file(fmt.tprintf("%s/surfaces/rust.mat",w.root),context.temp_allocator)
    file:asset.Asset
    if testing.expect_value(t,asset.asset_open(&file,data,context.temp_allocator),asset.Error.None) {
        view,error:=asset.material_view(&file,&w.types)
        testing.expect(t,error==.None && view.info.roughness==0.3 && base.text_get(view.info.program[:])=="rust_surface" && len(view.parameters)==1 && view.parameters[0].value[1]==0.5)
        asset.asset_close(&file)
    }
    // One an import wrote stays its part: what the source gave, its origin and its owner.
    given,source:=asset.MATERIAL_DEFAULTS,asset.Import_Info{source_hash=42}
    base.text_set(source.name[:],"Chrome")
    chrome:=fmt.tprintf("%s/surfaces/chrome.mat",w.root)
    testing.expect_value(t,asset.material_save(chrome,&w.types,{id={3,4},owner={5,6},info=given,imported=&given,source=&source}),asset.Error.None)
    asset.registry_scan(&w.registry)
    testing.expect_value(t,material_write(&w,"surfaces/chrome.mat",info,{tint},"rust_surface"),base.Asset_Id{3,4})
    header,kept,imported,_:=asset.import_peek(chrome,&w.types)
    testing.expect(t,imported && kept==source && header.owner==base.Asset_Id{5,6})
    if testing.expect_value(t,asset.asset_load(&file,chrome,context.temp_allocator),asset.Error.None) {
        view,error:=asset.material_view(&file,&w.types)
        testing.expect(t,error==.None && view.info.roughness==0.3 && len(view.parameters)==1 && view.imported!=nil && view.imported^==given)
        asset.asset_close(&file)
    }
    info.roughness=2
    testing.expect(t,material_write(&w,"surfaces/bad.mat",info)=={} && w.failed)

    w.failed=false
    build :: proc(doc:^asset.Document,types:^asset.Types,id:base.Asset_Id,value:asset.Material_Info,allocator:runtime.Allocator) -> asset.Error {
        return asset.material_document(doc,types,{id=id,info=value},allocator)
    }
    info.roughness=0.5
    document:=document_write(&w,"surfaces/plain.mat",info,build)
    testing.expect(t,!w.failed && document==asset.content_id("content_test","mat","surfaces/plain.mat"))
    found,listed:=asset.registry_find_path(&w.registry,"surfaces/plain.mat")
    testing.expect(t,listed && found.id==document && found.kind==asset.KIND_MATERIAL)
    info.roughness=-1
    testing.expect(t,document_write(&w,"surfaces/worse.mat",info,build)=={} && w.failed)
}

// What the tool writes is found by its path for the rest of the run, whichever call wrote it.
@(test)
the_registry_lists_what_the_tool_just_wrote :: proc(t:^testing.T) {
    w:Writer
    if !writer_assets(t,&w,"content-listed") {return}
    defer asset.types_destroy(&w.types)
    defer asset.registry_destroy(&w.registry)
    Case :: struct {path:string,kind:asset.Fourcc,write:proc(w:^Writer,file:string) -> base.Asset_Id}
    for c in ([]Case{
        {"props/ball.mesh",asset.KIND_MESH,proc(w:^Writer,file:string) -> base.Asset_Id {
            m:geom.Mesh_Buffer
            geom.mesh_buffer_init(&m,context.temp_allocator)
            geom.icosphere_build(&m,1,1)
            return mesh(w,file,&m)
        }},
        {"hud/dot.tex",asset.KIND_TEXTURE,proc(w:^Writer,file:string) -> base.Asset_Id {
            made,pixels:=id(w,"texture","dot"),[4]u8{255,0,0,255}
            folder(file)
            check(w,file,asset.texture_save(file,&w.types,{id=made,width=1,height=1,format=.RGBA8,mips={pixels[:]}}))
            return made
        }},
        {"surfaces/dot.mat",asset.KIND_MATERIAL,proc(w:^Writer,file:string) -> base.Asset_Id {
            return material_write(w,"surfaces/dot.mat",asset.MATERIAL_DEFAULTS)
        }},
    }) {
        made:=c.write(&w,fmt.tprintf("%s/%s",w.assets_root,c.path))
        found,listed:=asset.registry_find_path(&w.registry,c.path)
        testing.expectf(t,!w.failed && listed && found.id==made && found.kind==c.kind,"%s is listed once written",c.path)
    }
    // A file of no registry is written all the same.
    outside:=base.test_folder(t,"content-outside")
    pixels:=[4]u8{0,0,0,255}
    file:=fmt.tprintf("%s/dot.tex",outside)
    testing.expect(t,check(&w,file,asset.texture_save(file,&w.types,{id={1,2},width=1,height=1,format=.RGBA8,mips={pixels[:]}})) && w.written==4)
}
