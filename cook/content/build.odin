package content

import "base:runtime"
import "core:fmt"
import "core:strings"
import "mirai:asset"
import "mirai:cook/author"
import "mirai:std/base"

// Scenes, prefabs, materials and the documents of plugins built from the Odin values of the game,
// with no JSON and no ids picked by hand:
//
//   d:content.Scene_Doc
//   content.scene_begin(&w,&d,"arena/crates.scene")
//   room:=content.entity_add(&d,"Room")
//   crate:=content.entity_prefab(room,"Crate","props/crate.prefab")
//   content.entity_component(crate,core.Transform{position={2,0,0},rotation=1,scale=1})
//   content.entity_component(content.entity_child(room,"Lamp"),game.Lamp{range=6})
//   content.scene_save(&d)
//
// An entity's id comes from the id of the scene and its path in the hierarchy (Room/Lamp): the
// same on every run, and only a renamed or moved branch takes new ones. Members of a placed
// prefab take the ids the scene gives in order. A file keeps the id it has; a new one takes the
// id of its path in the project.

Scene_Doc :: struct {
    w:^Writer,
    path:string, // under the assets folder
    scene:asset.Scene,
    failed:bool, // something was refused, said where: scene_save writes nothing
}

// An entity of a Scene_Doc being built. The zero value is what a refused call gives: what is
// asked of it does nothing, the refusal having been said.
Entity_Builder :: struct {
    doc:^Scene_Doc,
    id:base.Entity_Id,
    path:string, // in the hierarchy, from the root: Room/Lamp
}

// Starts the scene or the prefab at path under the assets folder, empty: what scene_save writes
// replaces the file. False, said with the line of the caller, without memory.
scene_begin :: proc(w:^Writer,d:^Scene_Doc,path:string,loc:=#caller_location) -> bool {
    path:=author.asset_path(path)
    d^={w=w,path=strings.clone(path)}
    if error:=asset.scene_init(&d.scene,&w.types,asset_id(w,"scene",path));error!=.None {return doc_fail(d,loc,asset.error_text(error))}
    return true
}

// An entity named name at the root of the scene.
entity_add :: proc(d:^Scene_Doc,name:string,loc:=#caller_location) -> Entity_Builder {
    return entity_make(d,0,"",name,loc)
}

// An entity named name under parent. Siblings have names of their own.
entity_child :: proc(parent:Entity_Builder,name:string,loc:=#caller_location) -> Entity_Builder {
    if parent.doc==nil {return {}}
    return entity_make(parent.doc,parent.id,parent.path,name,loc)
}

// The prefab at prefab (a path under the assets folder) placed at the root of the scene, its root
// named name. Its members follow the prefab; entity_component on one of them (entity_find)
// overrides it.
scene_prefab :: proc(d:^Scene_Doc,name,prefab:string,loc:=#caller_location) -> Entity_Builder {
    return prefab_place(d,0,"",name,prefab,loc)
}

// The prefab at prefab placed under parent, its root named name, as scene_prefab places it.
entity_prefab :: proc(parent:Entity_Builder,name,prefab:string,loc:=#caller_location) -> Entity_Builder {
    if parent.doc==nil || parent.id==0 {return {}}
    return prefab_place(parent.doc,parent.id,parent.path,name,prefab,loc)
}

// The entity at path (Lid, or Lid/Hinge: names of children, one under the other) under parent,
// as the scene holds it now: a member of a prefab placed, whose components entity_component
// overrides. A path no entity has is refused.
entity_find :: proc(parent:Entity_Builder,path:string,loc:=#caller_location) -> Entity_Builder {
    d:=parent.doc
    if d==nil || parent.id==0 {return {}}
    at,rest:=parent.id,path
    for {
        slash:=strings.index_byte(rest,'/')
        name:=rest if slash<0 else rest[:slash]
        next:=base.Entity_Id(0)
        if name!="" {
            for id,row in asset.scene_ids(&d.scene) {
                if asset.scene_parents(&d.scene)[row]==at && asset.scene_entity(&d.scene,row).name==name {next=id;break}
            }
        }
        if next==0 {
            doc_fail(d,loc,fmt.tprintf("%s: no entity %q under it; give the names of its children, one under the other (Lid/Hinge)",parent.path,path))
            return {}
        }
        at=next
        if slash<0 {break}
        rest=rest[slash+1:]
    }
    return {d,at,entity_path(parent.path,path)}
}

// Sets a component of the game on the entity, a value of the Odin type its table stores: a
// field out of its range fails, saying which.
entity_component :: proc(e:Entity_Builder,value:$T,loc:=#caller_location) -> bool {
    if e.doc==nil || e.id==0 {return false}
    if error:=scene_patch_set(e.doc.w,&e.doc.scene,e.id,value);error!=.None {
        return doc_fail(e.doc,loc,fmt.tprintf("%s: %v %s",e.path,typeid_of(T),"is no stored component of the world the tool was built with" if patch_component(e.doc.w,T)=="" else asset.error_text(error)))
    }
    return true
}

// Writes the scene unless its file holds those bytes already, and frees it. False when something
// was refused since scene_begin or the scene does not verify.
scene_save :: proc(d:^Scene_Doc,loc:=#caller_location) -> bool {
    defer doc_destroy(d)
    if d.failed {return false}
    return doc_write(d,loc)
}

// Writes the scene as a prefab, which other scenes place: it has one root.
prefab_save :: proc(d:^Scene_Doc,loc:=#caller_location) -> bool {
    defer doc_destroy(d)
    if d.failed {return false}
    if refused:=asset.prefab_refused(&d.scene);refused!="" {return doc_fail(d,loc,refused)}
    d.scene.doc.kind=asset.KIND_PREFAB
    return doc_write(d,loc)
}

// ---------------------------------------------------------------- materials

// Writes the material at path under the assets folder, of info as a .mat holds it
// (asset.MATERIAL_DEFAULTS and the fields that change), with the Surface program named program
// ("" keeps info.program) and the values of its parameters, as render.procedural_material makes
// one at run time (render.procedural_parameter, render.procedural_parameter_texture). Its id,
// for slots of meshes and Mesh_Renderers; zero, said with the line of the caller, for values a
// material refuses.
material_write :: proc(w:^Writer,path:string,info:asset.Material_Info,parameters:[]asset.Material_Parameter=nil,program:="",loc:=#caller_location) -> base.Asset_Id {
    path:=author.asset_path(path)
    values:=info
    if program!="" && !base.text_set(values.program[:],program) {fail(w,loc,fmt.tprintf("%s: the program name %s is too long",path,program));return {}}
    if problem:=asset.material_problem({info=&values,parameters=parameters});problem!="" {fail(w,loc,fmt.tprintf("%s: %s",path,problem));return {}}
    made:=asset_id(w,"mat",path)
    desc:=asset.Material_Desc{id=made,info=values,parameters=parameters}
    // One an import wrote stays its part, and what is given here is what changed after it.
    previous:asset.Asset
    if asset.asset_load(&previous,asset_file(w,path),context.temp_allocator)==.None {
        defer asset.asset_close(&previous)
        if held,read:=asset.material_view(&previous,&w.types);read==.None && held.source!=nil {
            desc.owner,desc.source=previous.blob.header.owner,held.source
            desc.imported,desc.imported_parameters=held.imported,held.imported_parameters
        }
    }
    bytes,error:=asset.material_bytes(&w.types,desc,context.temp_allocator)
    if error!=.None {fail(w,loc,fmt.tprintf("%s: %s",path,asset.error_text(error)));return {}}
    if !file_write(w,path,asset_file(w,path),bytes,loc) {return {}}
    return made
}

// ---------------------------------------------------------------- documents of plugins

// Writes the asset of a kind a plugin defines at path under the assets folder, made of value by
// build, which this library does not know:
//
//   set,_:=anim.character_calibrate(skeleton,clips,library,&w.world)
//   content.document_write(&w,"characters/hero.character",set,anim.character_document)
//
// Its id is the one the file has, or the one of its path in the project. Zero, said with the line
// of the caller, for a value build refuses or a document that does not verify.
document_write :: proc(w:^Writer,path:string,value:$T,build:proc(^asset.Document,^asset.Types,base.Asset_Id,T,runtime.Allocator) -> asset.Error,loc:=#caller_location) -> base.Asset_Id {
    path:=author.asset_path(path)
    extension:=path[strings.last_index_byte(path,'.')+1:] if strings.last_index_byte(path,'.')>=0 else ""
    made:=asset_id(w,extension,path)
    doc:asset.Document
    if error:=build(&doc,&w.types,made,value,context.temp_allocator);error!=.None {fail(w,loc,fmt.tprintf("%s: %s",path,asset.error_text(error)));return {}}
    defer asset.document_destroy(&doc)
    bytes,error:=asset.document_bytes(&doc,context.temp_allocator)
    if error!=.None {fail(w,loc,fmt.tprintf("%s: %s",path,asset.error_text(error)));return {}}
    if !verified(w,path,bytes,loc) || !file_write(w,path,asset_file(w,path),bytes,loc) {return {}}
    return made
}

// ---------------------------------------------------------------- private

// The id an asset at path under the assets folder keeps: the one its file has, else the one of
// its path in the project.
@(private)
asset_id :: proc(w:^Writer,kind,path:string) -> base.Asset_Id {
    if file,found:=asset.registry_find_path(&w.registry,path);found && file.id!={} {return file.id}
    return id(w,kind,path)
}

// The file on disk of a path under the assets folder.
@(private)
asset_file :: proc(w:^Writer,path:string) -> string {
    if _,found:=asset.registry_find_path(&w.registry,path);found {return asset.registry_file_path(&w.registry,path,context.temp_allocator)}
    return fmt.tprintf("%s/%s",w.assets_root,path)
}

// Whether bytes open and verify as the file of an asset; fails saying why when not.
@(private)
verified :: proc(w:^Writer,path:string,bytes:[]u8,loc:runtime.Source_Code_Location) -> bool {
    checked:asset.Asset
    if error:=asset.asset_open(&checked,bytes,context.temp_allocator);error!=.None {return fail(w,loc,fmt.tprintf("%s: %s",path,asset.error_text(error)))}
    defer asset.asset_close(&checked)
    if reason:=asset.verify(&checked,&w.types,"");reason!="" {return fail(w,loc,fmt.tprintf("%s: %s",path,reason))}
    return true
}

@(private)
entity_path :: proc(parent,name:string) -> string {
    return name if parent=="" else fmt.tprintf("%s/%s",parent,name)
}

@(private)
prefab_place :: proc(d:^Scene_Doc,parent:base.Entity_Id,parent_path,name,prefab:string,loc:runtime.Source_Code_Location) -> Entity_Builder {
    if len(d.scene.doc.tables)==0 {return {}} // scene_begin failed
    w:=d.w
    path:=author.asset_path(prefab)
    found,listed:=asset.registry_find_path(&w.registry,path)
    if !listed || !asset.registry_prefab(found) {doc_fail(d,loc,fmt.tprintf("%s is no .prefab of the project: write it first (prefab_save)",path));return {}}
    source:asset.Scene
    if error:=asset.scene_load(&source,&w.types,asset.registry_file_path(&w.registry,path,context.temp_allocator),context.temp_allocator);error!=.None {
        doc_fail(d,loc,fmt.tprintf("%s: %s",path,asset.error_text(error)))
        return {}
    }
    defer asset.scene_destroy(&source)
    root,error:=asset.scene_instantiate(&d.scene,&source,found.id,parent)
    if error==.None {error=asset.scene_entity_rename(&d.scene,root,name)}
    if error!=.None {doc_fail(d,loc,fmt.tprintf("%s placed as %s: %s",path,name,asset.error_text(error)));return {}}
    return {d,root,entity_path(parent_path,name)}
}

@(private)
entity_make :: proc(d:^Scene_Doc,parent:base.Entity_Id,parent_path,name:string,loc:runtime.Source_Code_Location) -> Entity_Builder {
    if len(d.scene.doc.tables)==0 {return {}} // scene_begin failed
    if name=="" || len(name)>=len(asset.Entity_Name) {doc_fail(d,loc,fmt.tprintf("%q: an entity has a name of 1 to %d bytes",name,len(asset.Entity_Name)-1));return {}}
    path:=entity_path(parent_path,name)
    // The path, apart from that of another scene.
    seed:=d.scene.doc.id[0]~(d.scene.doc.id[1]*0x9e3779b97f4a7c15)
    made:=base.Entity_Id(base.name_hash(path,seed)) | 1
    if _,error:=asset.scene_entity_add(&d.scene,made,parent,name);error!=.None {
        doc_fail(d,loc,fmt.tprintf("%s: %s",path,"another entity has this path: give siblings names of their own" if made in d.scene.index else asset.error_text(error)))
        return {}
    }
    return {d,made,path}
}

@(private)
doc_write :: proc(d:^Scene_Doc,loc:runtime.Source_Code_Location) -> bool {
    if asset.scene_path_kind(d.path)!=d.scene.doc.kind {
        info,_:=asset.kind_info(d.scene.doc.kind)
        return doc_fail(d,loc,fmt.tprintf("%s: expected a %s path",d.path,info.extension))
    }
    bytes,error:=asset.scene_bytes(&d.scene,context.temp_allocator)
    if error!=.None {return doc_fail(d,loc,asset.error_text(error))}
    if !verified(d.w,d.path,bytes,loc) {return false}
    return file_write(d.w,d.path,asset_file(d.w,d.path),bytes,loc)
}

@(private)
doc_destroy :: proc(d:^Scene_Doc) {
    asset.scene_destroy(&d.scene)
    delete(d.path)
    d.path=""
}

@(private)
doc_fail :: proc(d:^Scene_Doc,loc:runtime.Source_Code_Location,message:string) -> bool {
    d.failed=true
    return fail(d.w,loc,fmt.tprintf("%s: %s",d.path,message))
}
