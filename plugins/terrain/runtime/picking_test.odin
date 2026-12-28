package terrain

import "core:fmt"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import render "mirai:engine/render"
import phys "plugins:physics/runtime"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/geom"

@(test)
chunks_without_a_collider_keep_their_triangles_on_the_cpu_only_while_the_world_does_not_play :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    source:Source;defer source_destroy(&source)
    testing.expect(t,source_make(&source,.Heightfield,{65,1,65},1,16))
    source.revision=1
    id:=base.Asset_Id{93,1}
    testing.expect_value(t,source_save(&source,fmt.tprintf("%s/ground.terrain",root),id,&types),asset.Error.None)
    for playing in ([]bool{true,false}) {
        assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=256}));defer host.assets_destroy(&assets)
        app:=host.App{assets=&assets,allocator=context.allocator}
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        // One slot for a heightfield: one chunk collides, the others do not.
        w.settings=phys.Physics_Settings{bodies=8,shapes=8,contacts=8,joints=1,characters=1,hulls=1,volumes=1,heightfields=1}
        resident:Terrain_Resident;defer terrain_resident_free(&resident)
        owner:=core.create(&w.entities)
        core.add(&w.transforms,owner,core.TRANSFORM_IDENTITY)
        core.add(&w.terrains,owner,Terrain{source=id,solid=true})
        test_world_settle(&w.w)
        for _ in 0..<3 {
            test_step(&w.terrain,core.commands_of(test_world_ref(&w.w)),&resident,&app,&w.problems,time={playing=playing},view=core.VIEW_DEFAULT)
            test_world_settle(&w.w)
            if work_busy(&w.data) {work_wait(&w.data)}
        }
        held,bare:=0,0
        if playing {
            visual:Terrain_Visual
            defer terrain_visual_free(&visual)
            for _ in 0..<3 {testing.expect(t,test_visual(&visual,&w,&app,view=core.VIEW_DEFAULT))}
            testing.expect(t,core.count(&w.chunks)==0 && core.count(&w.generated)==0)
            for &source in visual.resident.sources {for chunk in test_rows(&source.chunks) {
                if chunk.mesh=={} {continue}
                geometry:geom.Mesh_Buffer
                geom.mesh_buffer_init(&geometry,context.temp_allocator)
                host.assets_geometry(&assets,chunk.mesh,.None,&geometry)
                if len(geometry.indices)>0 {held+=1} else {bare+=1}
            }}
            testing.expect(t,bare>0 && held==0)
            core.disable(&w.terrains,owner)
            test_world_settle(&w.w)
            testing.expect(t,test_visual(&visual,&w,&app))
            testing.expect_value(t,len(visual.resident.owners),0)
            continue
        }
        for row in 0..<core.count(&w.chunks) {
            e:=core.entity_at(&w.chunks,row)
            renderer,shown:=render.mesh_of(&w.statics,&w.generated,e)
            testing.expect_value(t,core.has(&w.generated,e),playing)
            testing.expect_value(t,core.has(&w.statics,e),!playing)
            testing.expect_value(t,core.has(&w.looks,e),!playing)
            if !shown || core.has(&w.colliders,e) {continue}
            geometry:geom.Mesh_Buffer
            geom.mesh_buffer_init(&geometry,context.temp_allocator)
            host.assets_geometry(&assets,renderer.mesh,.None,&geometry)
            if len(geometry.indices)>0 {held+=1} else {bare+=1}
        }
        testing.expectf(t,held+bare>0,"playing %v: chunks without a collider show",playing)
        if playing {testing.expect_value(t,held,0)} else {testing.expect_value(t,bare,0)}
        if core.count(&w.chunks)==0 {return}
        e:=core.entity_at(&w.chunks,0)
        shown,_:=render.mesh_of(&w.statics,&w.generated,e)
        core.add(&w.disabled,owner,core.Disabled{})
        test_world_settle(&w.w)
        _,active:=render.mesh_of(&w.statics,&w.generated,e)
        inactive,found:=render.mesh_of(&w.statics,&w.generated,e,include_inactive=true)
        testing.expect(t,!active && found && inactive==shown)
        if playing {core.disable(&w.generated,e)} else {core.disable(&w.statics,e)}
        test_world_settle(&w.w)
        _,off:=render.mesh_of(&w.statics,&w.generated,e,include_inactive=true)
        testing.expect(t,!off)
        if playing {core.enable(&w.generated,e)} else {core.enable(&w.statics,e)}
        test_world_settle(&w.w)
        test_step(&w.terrain,core.commands_of(test_world_ref(&w.w)),&resident,&app,&w.problems,time={playing=playing},view=core.VIEW_DEFAULT)
        test_world_settle(&w.w)
        inactive,found=render.mesh_of(&w.statics,&w.generated,e,include_inactive=true)
        testing.expect(t,found && inactive==shown,"an inactive parent keeps the drawing for inspection")
        core.remove(&w.disabled,owner)
        test_world_settle(&w.w)
        for _ in 0..<3 {
            test_step(&w.terrain,core.commands_of(test_world_ref(&w.w)),&resident,&app,&w.problems,time={playing=playing},view=core.VIEW_DEFAULT)
            test_world_settle(&w.w)
            if work_busy(&w.data) {work_wait(&w.data)}
        }
        testing.expect_value(t,len(w.chunks.values),16)
        testing.expect(t,core.count(&w.chunks)>0)
        for row in 0..<core.count(&w.chunks) {
            mesh,visible:=render.mesh_of(&w.statics,&w.generated,core.entity_at(&w.chunks,row))
            testing.expect(t,visible && host.assets_mesh_generated(&assets,mesh.mesh))
        }
        for remove in ([]bool{false,true}) {
            if remove {core.remove(&w.terrains,owner)} else {core.add(&w.disabled,owner,core.Disabled{})}
            test_world_settle(&w.w)
            test_step(&w.terrain,core.commands_of(test_world_ref(&w.w)),&resident,&app,&w.problems,time={playing=playing},view=core.VIEW_DEFAULT)
            test_world_settle(&w.w)
        }
        testing.expect_value(t,len(w.chunks.values),0)
        testing.expect_value(t,len(w.grounds.values),0)
    }
}
