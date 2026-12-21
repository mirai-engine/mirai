package host

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:testing"
import "core:thread"
import "mirai:asset"
import "mirai:host/uitree"
import "mirai:std/base"
import mm "mirai:std/math"
import "mirai:std/serial"
import "mirai:store"
import "mirai:ui"

@(private="file")
store_put_doc :: proc(t:^testing.T,s:^store.Store,doc:^asset.Document) -> store.Hash {
    defer asset.document_destroy(doc)
    addr,err:=asset.object_put_document(s,doc)
    testing.expect_value(t,err,asset.Error.None)
    return addr
}

@(private="file")
material_bytes_store_test :: proc(t:^testing.T,types:^asset.Types,id,tex:base.Asset_Id,roughness:f32) -> []u8 {
    info:=asset.MATERIAL_DEFAULTS
    info.roughness=roughness
    info.maps.base_color.texture=tex
    doc:asset.Document
    testing.expect_value(t,asset.material_document(&doc,types,{id=id,info=info}),asset.Error.None)
    defer asset.document_destroy(&doc)
    bytes,err:=asset.document_bytes(&doc,context.temp_allocator)
    testing.expect_value(t,err,asset.Error.None)
    return bytes
}

@(test)
host_assets_load_and_stream_from_virtual_store_without_disk_folder :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"host-assets-store")
    if folder=="" {return}
    s,open_err:=store.open(fmt.tprintf("%s/store",folder),context.temp_allocator)
    if !testing.expect_value(t,open_err,store.Error.None) {return}
    defer store.close(&s)

    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    tex_id:=base.Asset_Id{0x5374,1}
    mat_id:=base.Asset_Id{0x5374,2}
    mesh_id:=base.Asset_Id{0x5374,3}
    scene_id:=base.Asset_Id{0x5374,4}
    ui_id:=base.Asset_Id{0x5374,5}
    strings_id:=base.Asset_Id{0x5374,6}
    records_id:=base.Asset_Id{0x5374,7}

    // Texture
    SIDE :: 16
    mips:=make([][]u8,asset.texture_mip_count(SIDE,SIDE),context.temp_allocator)
    for &lvl,i in mips {
        dim:=max(SIDE>>uint(i),1)
        lvl=make([]u8,asset.texture_level_size(.RGBA8,dim,dim),context.temp_allocator)
        for &b in lvl {b=0x7F}
    }
    tex_doc:asset.Document
    testing.expect_value(t,asset.texture_document(&tex_doc,&types,{id=tex_id,width=SIDE,height=SIDE,format=.RGBA8,mips=mips},context.temp_allocator),asset.Error.None)
    tex_addr:=store_put_doc(t,&s,&tex_doc)

    // Material referencing texture
    mat_info:=asset.MATERIAL_DEFAULTS
    mat_info.roughness=0.3
    mat_info.maps.base_color.texture=tex_id
    mat_doc:asset.Document
    testing.expect_value(t,asset.material_document(&mat_doc,&types,{id=mat_id,info=mat_info}),asset.Error.None)
    mat_addr:=store_put_doc(t,&s,&mat_doc)

    // Mesh referencing material
    vertices:=[3]asset.Vertex{
        {position={0,0,0},normal=mm.normal_pack({0,1,0})},
        {position={1,0,0},normal=mm.normal_pack({0,1,0})},
        {position={0,0,1},normal=mm.normal_pack({0,1,0})},
    }
    indices:=[3]u32{0,2,1}
    slots:=[1]asset.Material_Slot{{material=mat_id}}
    geometry:asset.Mesh_Geometry
    testing.expect(t,asset.mesh_chains_make({vertices=vertices[:]},indices[:],false,&geometry,context.temp_allocator))
    defer asset.mesh_geometry_delete(&geometry,context.temp_allocator)
    mesh_doc:asset.Document
    testing.expect_value(t,asset.mesh_document(&mesh_doc,&types,{
        id=mesh_id,
        geometry=geometry,
        slots=slots[:],
    },context.temp_allocator),asset.Error.None)
    mesh_addr:=store_put_doc(t,&s,&mesh_doc)

    // Scene
    sc:asset.Scene
    testing.expect_value(t,asset.scene_init(&sc,&types,scene_id),asset.Error.None)
    asset.scene_entity_add(&sc,1,0,"Hero")
    sc_bytes,sc_err:=asset.scene_bytes(&sc,context.temp_allocator)
    asset.scene_destroy(&sc)
    testing.expect_value(t,sc_err,asset.Error.None)
    scene_addr,scene_put_err:=asset.object_put(&s,sc_bytes)
    testing.expect_value(t,scene_put_err,asset.Error.None)

    // UI
    ui_doc:asset.Document
    ui_nodes:=[1]ui.Tree_Node{{kind=.Box,parent=-1,style=0}}
    ui_styles:=[1]ui.Node_Style{{}}
    asset.document_init(&ui_doc,asset.KIND_UI,ui_id)
    ui_doc.kind_version=asset.UI_VERSION
    _,ne:=asset.document_put(&ui_doc,&types,asset.UI_TABLE_NODES,ui_nodes[:])
    _,se:=asset.document_put(&ui_doc,&types,asset.UI_TABLE_STYLES,ui_styles[:])
    testing.expect(t,ne==.None && se==.None)
    ui_addr:=store_put_doc(t,&s,&ui_doc)

    // Strings
    lang:asset.String_Language
    base.text_set(lang.code[:],"en")
    key:asset.String_Key
    base.text_set(key.name[:],"greet")
    text:=transmute([]u8)string("hello")
    str_entries:=[1]asset.String_Entry{{key=0,language=0,offset=0,length=u32(len(text))}}
    str_doc:asset.Document
    testing.expect_value(t,asset.strings_document(&str_doc,&types,{
        id=strings_id,
        languages={lang},
        keys={key},
        entries=str_entries[:],
        text=text,
    }),asset.Error.None)
    strings_addr:=store_put_doc(t,&s,&str_doc)

    // Records
    Row :: struct {value:i32}
    row_type,row_ok:=serial.schema_add(&types.schema,Row)
    testing.expect(t,row_ok)
    rec_info:asset.Records_Info
    base.text_set(rec_info.type[:],"Row")
    rec_name:asset.Records_Name
    base.text_set(rec_name[:],"first")
    row_val:=Row{value=42}
    rec_doc:asset.Document
    testing.expect_value(t,asset.records_document(&rec_doc,&types,{
        id=records_id,
        info=rec_info,
        ids={1},
        names={rec_name},
        schema=&types.schema,
        value_type=row_type,
        images=mem.ptr_to_bytes(&row_val),
    }),asset.Error.None)
    records_addr:=store_put_doc(t,&s,&rec_doc)

    testing.expect_value(t,store.commit(&s),store.Error.None)

    missing_root:=fmt.tprintf("%s/no-assets-dir",folder)
    entries:=[]asset.Registry_Store_Entry{
        {path="textures/albedo.tex",address=tex_addr},
        {path="materials/rock.mat",address=mat_addr},
        {path="meshes/tri.mesh",address=mesh_addr},
        {path="scenes/main.scene",address=scene_addr},
        {path="ui/hud.ui",address=ui_addr},
        {path="texts.strings",address=strings_addr},
        {path="data/items.records",address=records_addr},
    }

    a:Assets
    if !testing.expect(t,assets_init(&a,{root=missing_root,capacity=16,storage=&s,store_entries=entries})) {return}
    defer assets_destroy(&a)
    testing.expect(t,!os.exists(missing_root),"no assets folder created on disk")
    testing.expect(t,assets_scan(&a) && assets_refresh(&a,{"materials/rock.mat"}))

    // assets_file opens directly via store object and validates kind.
    opened:asset.Asset
    testing.expect_value(t,assets_file(&a,mat_id,asset.KIND_MATERIAL,&opened),asset.Error.None)
    testing.expect(t,opened.file==nil,"opened from store without full file copy")
    asset.asset_close(&opened)
    testing.expect_value(t,assets_file(&a,mat_id,asset.KIND_MESH,&opened),asset.Error.Invalid)

    // assets_source + background-thread assets_prepare + assets_take for all 4 streamable kinds.
    Work :: struct {prepared:[4]Assets_Prepared,limits:Assets_Limits}
    work:Work
    work.limits=assets_limits(&a)
    ids:=[4]base.Asset_Id{mesh_id,tex_id,mat_id,scene_id}
    addrs:=[4]store.Hash{mesh_addr,tex_addr,mat_addr,scene_addr}
    for &p,i in work.prepared {
        src,found:=assets_source(&a,ids[i],runtime.heap_allocator())
        if !testing.expect(t,found && src.storage==&s && src.address==addrs[i] && src.path=="" && src.data==nil) {return}
        p.source=src
    }
    worker:=thread.create_and_start_with_poly_data(&work,proc(w:^Work) {
        local_types:asset.Types;asset.types_init(&local_types);defer asset.types_destroy(&local_types)
        for &p in w.prepared {assets_prepare(&p,w.limits,&local_types)}
    })
    thread.join(worker)
    thread.destroy(worker)
    defer for &p in work.prepared {assets_prepared_free(&p)}

    for &p,i in work.prepared {
        testing.expectf(t,p.ok && p.detail==.None,"prepared[%d] ok=%v detail=%v",i,p.ok,p.detail)
        testing.expect_value(t,assets_take(&a,&p),Assets_Take.Taken)
    }

    mesh:=assets_mesh(&a,mesh_id)
    tex:=assets_texture(&a,tex_id)
    mat:=assets_material(&a,mat_id)
    sc_file:=assets_scene(&a,scene_id)
    testing.expect(t,mesh!=nil && !mesh.failed && mesh.vertex_count==3)
    testing.expect(t,tex!=nil && !tex.failed && tex.width==SIDE && tex.height==SIDE)
    testing.expect(t,mat!=nil && !mat.failed && mat.info.roughness==0.3)
    testing.expect(t,sc_file!=nil && sc_file.blob.header.id==scene_id)

    // UI, Strings and Records load transparently via registry_read.
    ui_bytes,ui_err:=asset.registry_read(&a.registry,"ui/hud.ui",context.temp_allocator)
    testing.expect_value(t,ui_err,asset.Error.None)
    ui_asset:asset.Asset
    testing.expect_value(t,asset.asset_open(&ui_asset,ui_bytes,context.temp_allocator),asset.Error.None)
    ui_view,ui_view_err:=uitree.view(&ui_asset,&types)
    testing.expect(t,ui_view_err==.None && len(ui_view.nodes)==1)
    asset.asset_close(&ui_asset)

    str_bytes,str_err:=asset.registry_read(&a.registry,"texts.strings",context.temp_allocator)
    testing.expect_value(t,str_err,asset.Error.None)
    str_asset:asset.Asset
    testing.expect_value(t,asset.asset_open(&str_asset,str_bytes,context.temp_allocator),asset.Error.None)
    str_view,str_view_err:=asset.strings_view(&str_asset,&types)
    testing.expect(t,str_view_err==.None && len(str_view.entries)==1)
    asset.asset_close(&str_asset)

    rec_bytes,rec_err:=asset.registry_read(&a.registry,"data/items.records",context.temp_allocator)
    testing.expect_value(t,rec_err,asset.Error.None)
    rec_asset:asset.Asset
    testing.expect_value(t,asset.asset_open(&rec_asset,rec_bytes,context.temp_allocator),asset.Error.None)
    rec_view,rec_view_err:=asset.records_view(&rec_asset,&types)
    testing.expect(t,rec_view_err==.None && len(rec_view.ids)==1)
    asset.asset_close(&rec_asset)

    // registry_memory_set overrides store immediately in assets_source and assets_reload.
    edited:=material_bytes_store_test(t,&types,mat_id,tex_id,0.85)
    testing.expect_value(t,asset.registry_memory_set(&a.registry,"materials/rock.mat",edited),asset.Error.None)
    mem_src,mem_found:=assets_source(&a,mat_id,runtime.heap_allocator())
    testing.expect(t,mem_found && mem_src.data!=nil && mem_src.storage==nil)
    assets_source_free(&mem_src)
    testing.expect(t,assets_reload(&a,mat_id))
    testing.expect_value(t,assets_material(&a,mat_id).info.roughness,f32(0.85))

    // Dropping memory override restores the store-backed material.
    dropped,drop_err:=asset.registry_memory_drop(&a.registry,"materials/rock.mat")
    testing.expect(t,dropped && drop_err==.None)
    restored_src,restored_found:=assets_source(&a,mat_id,runtime.heap_allocator())
    testing.expect(t,restored_found && restored_src.storage==&s && restored_src.data==nil)
    assets_source_free(&restored_src)
    testing.expect(t,assets_reload(&a,mat_id))
    testing.expect_value(t,assets_material(&a,mat_id).info.roughness,f32(0.3))

    // app_assets_create with a virtual store root skips disk watching and runs cleanly.
    app:=App{allocator=context.allocator}
    app_err,cause:=app_assets_create(&app,{assets_root=missing_root,assets_store=&s,assets_store_entries=entries})
    defer app_assets_destroy(&app)
    testing.expectf(t,app_err==.None,"app_assets_create: %v (%s)",app_err,cause)
    testing.expect_value(t,app.assets_watch.watch,0)
    app_assets_watch(&app,0.016)
    app_assets_watch_now(&app)
    testing.expect(t,assets_material(app.assets,mat_id)!=nil && !assets_material(app.assets,mat_id).failed)

    // Opening a source whose store object is missing fails cleanly with Not_Here.
    missing_src:=Assets_Source{
        id={0x5374,99},
        kind=asset.KIND_MATERIAL,
        storage=&s,
        address=store.address_of_bytes(transmute([]u8)string("absent-object")),
        allocator=context.temp_allocator,
    }
    missing_asset:asset.Asset
    testing.expect_value(t,assets_source_open(&missing_src,&missing_asset),asset.Error.Not_Here)
    asset.asset_close(&missing_asset)
}
