package physics_editor

import "core:encoding/base64"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:cook/prefab"
import render "mirai:engine/render"
import importer "mirai:cook/import"
import "mirai:cook/import/gltf"
import "mirai:std/base"
import "mirai:core"
import phys "plugins:physics/runtime"

// An entity of the prefab of a model collides only when its mesh has
// colliders of its source: an Auto Collider, which takes them. A mesh
// without them gives its entity no Collider.
@(test)
only_a_mesh_with_colliders_of_its_source_gives_its_entity_a_collider :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"prefab-colliders")
    if folder=="" {return}
    source:=fmt.tprintf("%s/props.gltf",folder)
    path:=fmt.tprintf("%s/props.prefab",folder)
    positions:=[9]f32{0,0,0,1,0,0,0,1,0}
    encoded,_:=base64.encode(mem.slice_to_bytes(positions[:]),allocator=context.temp_allocator)
    text:=strings.concatenate({`{"asset":{"version":"2.0"},"scene":0,"scenes":[{"nodes":[0,1]}],"meshes":[{"name":"Crate","primitives":[{"attributes":{"POSITION":0}}]},{"name":"Rug","primitives":[{"attributes":{"POSITION":0}}]}],"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3","min":[0,0,0],"max":[1,1,0]}],"bufferViews":[{"buffer":0,"byteLength":36}],"buffers":[{"byteLength":36,"uri":"data:application/octet-stream;base64,`,encoded,`"}],
        "nodes":[{"name":"Crate","mesh":0},{"name":"Rug","mesh":1}]}`},context.temp_allocator)
    if !testing.expect(t,os.write_entire_file(source,transmute([]u8)text)==nil) {return}
    formats:=[1]importer.Format{gltf.FORMAT}
    model,error:=importer.import_model(source,formats[:])
    if !testing.expectf(t,error.code==.None,"%v: %s",error.code,error.message) {return}
    defer importer.model_destroy(&model)
    if !testing.expect_value(t,len(model.meshes),2) {return}
    crate:=0 if model.meshes[0].name=="Crate" else 1
    box:=[1]asset.Collider{{kind=.Box,rotation=1,size={0.5,0.5,0.5}}}
    model.meshes[crate].collision.colliders=box[:]
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    assets:=importer.Import_Report{allocator=context.allocator}
    defer importer.report_destroy(&assets)
    assets.mesh_ids=make([]base.Asset_Id,2)
    assets.mesh_ids[0],assets.mesh_ids[1]={3,4},{5,6}
    _,write_error:=prefab.model_prefab(&model,&assets,&types,import_world(t),{1,2},"props",path)
    if !testing.expect_value(t,write_error,prefab.Error.None) {return}
    scene:asset.Scene
    if !testing.expect_value(t,asset.scene_load(&scene,&types,path),asset.Error.None) {return}
    defer asset.scene_destroy(&scene)
    entity_of :: proc(scene:^asset.Scene,name:string) -> base.Entity_Id {
        for i in 0..<asset.scene_entity_count(scene) {if record:=asset.scene_entity(scene,i);record.name==name {return record.id}}
        return 0
    }
    collider,collides:=asset.scene_get(&scene,entity_of(&scene,"Crate"),"Collider",phys.Collider)
    testing.expectf(t,collides && collider.kind==.Auto && collider.friction==phys.COLLIDER_DEFAULT.friction,"the crate collides as the colliders of its mesh: %v",collider)
    _,rug_collides:=asset.scene_get(&scene,entity_of(&scene,"Rug"),"Collider",phys.Collider)
    testing.expect(t,!rug_collides,"the rug, whose mesh has none, does not collide")
}

@(private)
@(test_world,editor="Prefab_Editor")
Prefab_World :: struct {
    using world:Test_World,
    ids:core.Table(core.Id),
    names:core.Table(core.Name),
    parents:core.Table(core.Parent),
    hierarchy:core.Hierarchy,
    disabled:core.Table(core.Disabled),
    transforms:core.Table(core.Transform),
    meshes:core.Table(render.Mesh_Renderer),
    hidden:core.Table(render.Hidden),
    colliders:core.Table(phys.Collider),
}

@(private)
Prefab_Editor :: struct {decorator:Physics_Prefab}

@(private)
import_world :: proc(t:^testing.T) -> ^core.World_Info {
    info:=new(core.World_Info,context.temp_allocator)
    ok:bool
    info^,ok=test_info(t,Prefab_World,context.temp_allocator)
    return info if ok else nil
}

@(test)
scene_check_counts_shared_mesh_colliders_once :: proc(t:^testing.T) {
    types:asset.Types
    asset.types_init(&types,context.temp_allocator)
    scene:asset.Scene
    asset.scene_init(&scene,&types,{1,1},context.temp_allocator)
    collider:=phys.Collider{kind=.Mesh}
    mesh:=render.Mesh_Renderer{mesh={1,2}}
    settings:=phys.Physics_Settings{meshes=1}
    said:=strings.builder_make(context.temp_allocator)
    asset.scene_entity_add(&scene,4,0,"Parent")
    parent:=core.TRANSFORM_IDENTITY
    parent.scale={2,2,2}
    asset.scene_set(&scene,4,"Transform",&parent)
    for id in 1..=3 {
        e:=base.Entity_Id(id)
        asset.scene_entity_add(&scene,e,id==3?4:0,"Floor")
        asset.scene_set(&scene,e,"Collider",&collider)
        asset.scene_set(&scene,e,"Mesh_Renderer",&mesh)
        testing.expect_value(t,check_mesh_budget(&scene,{{info=type_info_of(phys.Physics_Settings),value=&settings}},"level",&said),int(id==3))
    }
}
