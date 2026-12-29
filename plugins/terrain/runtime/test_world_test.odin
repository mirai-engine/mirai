package terrain

import "base:runtime"
import "mirai:core"
import "mirai:std/base"
import camera "mirai:engine/camera"
import render "mirai:engine/render"
import scene "mirai:engine/scene"
import "mirai:host"
import phys "plugins:physics/runtime"

// The tables and the storages of a World that terrain_update runs on, after
// those of physics, which its chunks collide in. The test world of a library
// that uses terrain holds them after its header with
// `using terrain:terrain.Test_Terrain` and steps with terrain.test_step.
// The Terrain_Resident of the world is of its application: the test holds it.
Test_Terrain :: struct {
    using physics:phys.Test_Physics,
    ids:core.Table(core.Id),
    terrains:core.Table(Terrain),
    chunks:core.Table(Terrain_Chunk),
    grounds:core.Table(Terrain_Collider),
    looks:core.Table(render.Material_Values),
    generated:core.Table(render.Generated_Mesh),
    references:core.Table(scene.Scene_Reference),
    streaming:scene.Streaming_Sources,
    simulation:scene.Simulation_Sources,
    data:Terrain_Data,
    terrain_requests:Terrain_Requests,
    digs:Terrain_Digs,
    ground_queries:core.Ground_Queries,
    terrain_ground:Terrain_Ground,
}

// An editor update by default, or a simulation tick with its fixture
// assets loaded before the tick unless cold. Commands are those of the
// world that holds the tables; meshes, those of the physics step that
// follows, which without them builds every tree a Volume collides with.
test_step :: proc(g:^Test_Terrain,commands:core.Commands,resident:^Terrain_Resident,app:^host.App,problems:^core.Problems,settings:=Terrain_Settings{},time:=core.Time{},frame:=core.Frame_Time{phase=.Fixed},view:=core.View{},locals:=core.Ref(camera.Camera_Views){},meshes:^phys.Collider_Meshes=nil,cold:=false,loads:=core.Ref(scene.Section_Loads){},waits:^scene.Load_Waits=nil) {
    if time.playing && !cold && !g.data.ready && data_ready(&g.data,settings,app.allocator) {
        for row in 0..<core.count(&g.terrains) {
            id:=core.at(&g.terrains,row).source
            if id!={} && data_find(&g.data,id)==nil {data_load(&g.data,app.assets,id,problems,core.entity_at(&g.terrains,row))}
        }
    }
    terrain_update(
        commands,&g.terrains,&g.chunks,core.read(&g.transforms),core.read(&g.parents),core.read(&g.ids),&g.colliders,
        &g.statics,&g.looks,&g.generated,&g.data,resident,&g.terrain_requests,&g.digs,settings,app,time,frame,
        view,locals,core.read(&g.worlds),core.ref(&g.streaming),core.ref(&g.simulation),{},g.settings,loads,waits,problems,{},&g.ground_queries,&g.terrain_ground,core.read(&g.rigids),core.read(&g.characters),core.read(&g.references),&g.grounds,&g.collider_fields,meshes,
    )
}

// The chunks that show the table of the layers of Terrain_Layers over their material.
@(private)
layered_chunks :: proc(g:^Test_Terrain) -> (count:int) {
    for &piece in g.looks.values[:core.count(&g.looks)] {
        if table,has:=render.material_texture_of(&piece,0,base.name_hash("layers"));has && table!={} {count+=1}
    }
    return
}

// The chunks whose material may show stylized layers.
@(private)
stylized_chunks :: proc(g:^Test_Terrain) -> (count:int) {
    for &piece in g.looks.values[:core.count(&g.looks)] {
        for name,i in piece.names[:piece.count] {
            if name==base.name_hash("stylized") && piece.values[i].x==1 {count+=1}
        }
    }
    return
}

// An allocator that serves remaining allocations of owner and then fails; below 0, all.
@(private)
Failing_Allocator :: struct {owner:runtime.Allocator,remaining:int}

@(private)
failing_allocator :: proc(data:rawptr,mode:runtime.Allocator_Mode,size,alignment:int,old_memory:rawptr,old_size:int,loc:=#caller_location) -> ([]byte,runtime.Allocator_Error) {
    state:=(^Failing_Allocator)(data)
    if mode==.Alloc || mode==.Alloc_Non_Zeroed || mode==.Resize || mode==.Resize_Non_Zeroed {
        if state.remaining==0 {return nil,.Out_Of_Memory}
        state.remaining-=1
    }
    return state.owner.procedure(state.owner.data,mode,size,alignment,old_memory,old_size,loc)
}

@(private)
test_visual :: proc(v:^Terrain_Visual,w:^Terrain_Test_World,app:^host.App,settings:=Terrain_Settings{},view:=core.View{}) -> bool {
    return visual_prepare(v,core.ref(&w.data),app,settings,core.read(&w.terrains),core.read(&w.ids),
        core.read(&w.transforms),core.read(&w.worlds),nil,core.ref(&w.streaming),core.ref(&w.simulation),view,{},w.settings,&w.problems)
}
