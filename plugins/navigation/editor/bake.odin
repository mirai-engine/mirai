package navigation_editor

import "core:fmt"
import "core:strings"
import "mirai:asset"
import "mirai:core"
import "mirai:editor"
import "mirai:editor/api"
import scene "mirai:engine/scene"
import "mirai:std/base"
import mm "mirai:std/math"
import nav "plugins:navigation/runtime"

@(storage)
Nav_Bake_Kept :: struct {
    world:rawptr,
    revision,registry:u64,
    references:core.Seen,
}

// Whether no tile waits for a build or for its links; those that wait for
// their collision to load keep what they have, and that is what is baked.
@(private)
settled :: proc(n:^nav.Navigation) -> bool {
    for i in 0..<n.count {
        it:=base.hash_map_iterator(&n.classes[i].marks)
        for _,mark in base.hash_map_iterate(&it) {
            if mark.dirty && !mark.unloaded || mark.building || mark.links {return false}
        }
    }
    return true
}

// The box of the section of a reference in the edited world; empty without one.
@(private)
section_box :: proc(w:core.World_Ref,reference:core.Entity) -> mm.Aabb {
    value,found:=editor.entity_get(w,reference,scene.Scene_Reference)
    pose,placed:=editor.entity_get(w,reference,core.World_Transform)
    if !found || !placed {return mm.AABB_EMPTY}
    return scene.section_bounds(value,pose.transform)
}

// The root keeps the graph and the tiles outside its sections.
@(private)
bake_filter :: proc(w:core.World_Ref,section:core.Entity) -> nav.Bake_Filter {
    if section!=core.NONE {return {within=true,inside=section_box(w,section)}}
    outside:=make([dynamic]mm.Aabb,context.temp_allocator)
    if references:=core.world_table_of(w,scene.Scene_Reference);references!=nil {
        for row in 0..<core.raw_count(core.raw(references)) {
            if box:=section_box(w,references.entities[row]);!mm.aabb_is_empty(box) {append(&outside,box)}
        }
    }
    return {outside=outside[:],coarse=true}
}

@(private)
bake_path :: proc(s:^editor.Session,section:core.Entity) -> (id:base.Asset_Id,path,file:string) {
    if s.app==nil || s.app.assets==nil || s.document==nil {return}
    registry:=&s.app.assets.registry
    owner,beside:=s.document.id,editor.document_path(s.document)
    if section!=core.NONE {
        reference,_:=editor.entity_get(editor.edited_world(s),section,scene.Scene_Reference)
        found,ok:=asset.registry_find(registry,reference.scene)
        if !ok {return}
        owner,beside=reference.scene,found.path
    }
    if owner=={} || !strings.has_suffix(beside,asset.SCENE_EXTENSION) {return}
    path=fmt.tprintf("%s%s",strings.trim_suffix(beside,asset.SCENE_EXTENSION),nav.NAVMESH_EXTENSION)
    return nav.navmesh_id(owner),path,asset.registry_file_path(registry,path,context.temp_allocator)
}

@(step="frame")
navigation_bake_keep :: proc(s:^editor.Session,kept:^Nav_Bake_Kept) {
    if editor.playing(s) || editor.document_is_prefab(s) || s.app==nil ||
       s.app.assets==nil || s.document==nil {return}
    w:=editor.edited_world(s)
    if w.data==nil {return}
    n:=core.world_storage_of(w,nav.Navigation)
    if n==nil || !n.ready {return}
    registry:=&s.app.assets.registry
    references:=core.world_table_of(w,scene.Scene_Reference)
    seen:=kept.references
    if (references==nil || !core.touched(references,&seen)) && kept.world==w.data &&
       kept.revision==n.revision && kept.registry==registry.revision {return}
    count:=0
    if references!=nil {count=core.count(references)}
    checked:=false
    for row in -1..<count {
        owner,section:=s.document.id,core.NONE
        if row>=0 {
            reference:=core.at(references,row)
            if reference.loaded=={} || scene.section_state(reference)!=.Active {continue}
            owner,section=reference.loaded,core.entity_at(references,row)
        }
        if owner=={} {continue}
        id:=nav.navmesh_id(owner)
        found,ok:=asset.registry_find(registry,id)
        if !ok || found.kind!=nav.NAVMESH_KIND {continue}
        if !checked {
            if !settled(n) {want(s,w);return}
            checked=true
        }
        file:=asset.registry_file_path(registry,found.path,context.temp_allocator)
        bytes,error:=nav.bake_bytes(n,id,&s.app.assets.types,bake_filter(w,section),context.temp_allocator)
        if error!=.None || !editor.file_set(s,file,bytes) {return}
    }
    kept^={w.data,n.revision,registry.revision,seen}
}

@(private)
bake_call :: proc(s:^editor.Session,call:^api.Call) {
    if editor.document_is_prefab(s) {api.call_fail(call,api.INVALID_PARAMS,"nav.bake works on a scene: open one");return}
    w:=editor.edited_world(s)
    n:=core.world_storage_of(w,nav.Navigation)
    if n==nil {api.call_fail(call,api.INVALID_PARAMS,"The scene has no navigation: activate the plugin navigation in project.mirai");return}
    want(s,w)
    if !n.ready {api.call_fail(call,api.INVALID_PARAMS,"The navigation meshes are not made yet: they begin now, once the physics of the scene is ready; call again in a moment");return}
    if s.document==nil || editor.document_path(s.document)=="" {api.call_fail(call,api.INVALID_PARAMS,"The scene has no file, and its .navmesh goes beside it: give it one (File > Keep in a file, or scene.new with a path)");return}
    section:=editor.section_editing(s)
    id,path,file:=bake_path(s,section)
    if file=="" {api.call_fail(call,api.SERVER_ERROR,"There is no asset registry to write the .navmesh to, or the scene of the section is not in it");return}
    filter:=bake_filter(w,section)
    counts:nav.Bake_Counts
    bytes,error:=nav.bake_bytes(n,id,&s.app.assets.types,filter,context.temp_allocator,&counts)
    if error!=.None {api.call_failf(call,api.SERVER_ERROR,"The meshes cannot be written: %v",error);return}
    if !editor.api_edit_begin(s,call,"Bake navigation") {return}
    written:=editor.file_write(s,file,bytes,"Bake navigation")
    if !editor.api_edit_end(s,call,written) {return}
    api.call_result(call,Nav_Bake_Result)^={id,path,counts.tiles,counts.zones,settled(n)}
}
