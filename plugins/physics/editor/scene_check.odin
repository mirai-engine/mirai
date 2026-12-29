package physics_editor

import "core:fmt"
import "core:strings"
import "mirai:asset"
import "mirai:cook/author"
import "mirai:core"
import render "mirai:engine/render"
import "mirai:host"
import "mirai:project"
import "mirai:std/base"
import phys "plugins:physics/runtime"

@(storage)
Physics_Check :: struct {provider:author.Scene_Check_Provider}
PHYSICS_CHECK_DEFAULT :: Physics_Check{provider={check=check_mesh_budget}}

check_mesh_budget :: proc(scene:^asset.Scene,settings:[]project.Setting,path:string,out:^strings.Builder) -> int {
    if _,ok:=asset.scene_component(scene,"Collider");!ok {return 0}
    configured:phys.Physics_Settings
    for s in settings {
        if s.info==type_info_of(phys.Physics_Settings) {configured=(^phys.Physics_Settings)(s.value)^}
    }
    limit:=phys.settings_capacities(configured).meshes
    Key :: struct {mesh:base.Asset_Id,shape:host.Shape,scale:[3]f32}
    unique:=make(map[Key]bool,context.temp_allocator)
    parents:=asset.scene_parents(scene)
    identity:=core.TRANSFORM_IDENTITY
    for id,row in asset.scene_ids(scene) {
        collider,has:=asset.scene_get(scene,id,"Collider",phys.Collider)
        if !has || collider.kind!=.Mesh || asset.scene_component_off(scene,id,base.name_hash("Collider")) {continue}
        mesh,shown:=asset.scene_get(scene,id,"Mesh_Renderer",render.Mesh_Renderer)
        if !shown {continue}
        if mesh.mesh!={} {mesh.shape=.None}
        scale:=[3]f32{1,1,1}
        at:=row
        for _ in 0..<len(parents) {
            local,ok:=asset.scene_get(scene,asset.scene_ids(scene)[at],"Transform",core.Transform,&identity)
            if ok {scale*=local.scale}
            if parents[at]==0 {break}
            at,ok=asset.scene_entity_find(scene,parents[at])
            if !ok {break}
        }
        unique[{mesh.mesh,mesh.shape,scale}]=true
    }
    if len(unique)<=int(limit) {return 0}
    fmt.sbprintfln(out,"%s: %d unique mesh colliders exceed Physics_Settings.meshes (%d) in settings.mirai",path,len(unique),limit)
    return 1
}
