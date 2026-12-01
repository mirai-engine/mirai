package shapes

import "core:fmt"
import "core:math/linalg"
import "core:path/filepath"
import "core:testing"
import "mirai:core"
import render "mirai:engine/render"
import "mirai:host"
import gpu "mirai:render"
import "mirai:rhi"
import "mirai:rhi/shared_device"
import "mirai:std/base"
import mm "mirai:std/math"

@(private="file")
ROOT :: #directory+"/../../.."

@(private)
@(test_world)
Bend_Gpu_World :: struct {
    using world:Test_World,
    bends:core.Table(Bend),
    shapes:core.Table(Shape),
    meshes:core.Table(render.Mesh_Renderer),
    worlds:core.Table(core.World_Transform),
    parents:core.Table(core.Parent),
    hidden:core.Table(render.Hidden),
}

// The copy the stage shapes_bend writes of a mesh with a Bend holds every
// vertex where bend_place puts it, with the normal of the bent surface
// there, as two steps across the surface at rest bent by bend_place find it,
// and a tangent across that normal. A change of the Bend writes it again;
// the entity draws it as its posed mesh until the Bend goes.
@(test)
the_gpu_bends_the_shared_mesh_where_the_cpu_curve_puts_it :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    root,_:=filepath.clean(ROOT,context.temp_allocator)
    loaded,problem:=gpu.shader_assets_load(fmt.tprintf("%s/.mirai/test-shaders/shapes",root))
    if !testing.expect(t,problem=="",problem) {return}
    device:=shared_device.take_or_skip(t)
    if device==nil {
        gpu.shader_assets_destroy(&loaded)
        return
    }
    renderer:gpu.Renderer
    settings:=gpu.DEFAULT_SETTINGS
    settings.taa=false
    if !testing.expect(t,gpu.renderer_init(&renderer,{device=device,width=64,height=48,settings=settings,shaders=&loaded}),renderer.error) {return}
    defer gpu.renderer_destroy(&renderer)
    assets:host.Assets
    folder:=base.test_folder(t,"shapes-bend-gpu")
    if folder=="" || !testing.expect(t,host.assets_init(&assets,{root=folder,renderer=&renderer})) {return}
    defer host.assets_destroy(&assets)
    app:=host.App{allocator=context.allocator,renderer=&renderer,assets=&assets,device=device}
    gpu.scene_world(&renderer,1)
    w:Bend_Gpu_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    state:Bend_Gpu
    poses:render.Posed_Meshes
    defer render.posed_free(&poses)
    defer shapes_bend_release(&state,&renderer)

    quarter:=BEND_DEFAULT
    quarter.end,quarter.start_tangent,quarter.end_tangent={2,0,-2},{0,0,-3.3137},{3.3137,0,0}
    quarter.end_roll,quarter.end_scale,quarter.smooth=0.8,{1.5,0.5},true
    e:=core.create(&w.entities)
    core.add(&w.meshes,e,render.Mesh_Renderer{shape=.Cube,shadows=true})
    core.add(&w.worlds,e,core.World_Transform{transform=mm.TRANSFORM_IDENTITY,previous=mm.TRANSFORM_IDENTITY})
    core.add(&w.bends,e,quarter)
    id:=core.World_Id{index=1}
    frame :: proc(t:^testing.T,w:^Bend_Gpu_World,state:^Bend_Gpu,app:^host.App,poses:^render.Posed_Meshes,id:core.World_Id) {
        test_world_settle(w)
        shapes_bend_render(state,core.read(&w.bends),core.read(&w.shapes),core.read(&w.meshes),core.read(&w.worlds),core.read(&w.parents),core.read(&w.hidden),app,id,poses)
        host.assets_commit(app.assets)
        camera:=gpu.Camera{position={0,3,4},forward=linalg.normalize([3]f32{0,-0.6,-1}),up={0,1,0},fov_y=60,near=0.05,far=100,exposure=gpu.UNIT_EXPOSURE}
        testing.expect(t,gpu.scene_update(app.renderer,0,nil,true),app.renderer.error)
        testing.expect(t,gpu.renderer_frame(app.renderer,{camera=camera}),app.renderer.error)
    }
    check :: proc(t:^testing.T,r:^gpu.Renderer,device:^rhi.Device,bent:^Bent,bend:Bend,what:string) {
        rhi.device_wait_idle(device)
        written,rest,count,_,known:=gpu.deformable_vertices(r,bent.mesh)
        if !testing.expectf(t,known && count>0,"%s: a deformable",what) {return}
        now:=make([]gpu.Gpu_Posed_Vertex,count,context.temp_allocator)
        at_rest:=make([]gpu.Gpu_Posed_Vertex,count,context.temp_allocator)
        words:=r.scene.geometry.words.buffer
        if !testing.expect(t,rhi.buffer_read_slice(device,words,u64(written)*4,now) && rhi.buffer_read_slice(device,words,u64(rest)*4,at_rest)) {return}
        bounds:=mm.Aabb{bent.rest_min,bent.rest_max}
        worst_place,worst_normal,worst_tangent:=f32(0),f32(1),f32(0)
        for v,i in now {
            p:=at_rest[i].position
            worst_place=max(worst_place,linalg.length(v.position-bend_place(bend,bounds,p)))
            n:=mm.normal_unpack(at_rest[i].normal)
            along,_:=mm.tangent_unpack(at_rest[i].tangent)
            along=linalg.normalize0(along-n*linalg.dot(n,along))
            STEP :: f32(1e-3)
            here:=bend_place(bend,bounds,p)
            expected:=linalg.normalize0(linalg.cross(bend_place(bend,bounds,p+along*STEP)-here,bend_place(bend,bounds,p+linalg.cross(n,along)*STEP)-here))
            normal:=mm.normal_unpack(v.normal)
            worst_normal=min(worst_normal,linalg.dot(normal,expected))
            tangent,_:=mm.tangent_unpack(v.tangent)
            worst_tangent=max(worst_tangent,abs(linalg.dot(tangent,normal)))
        }
        testing.expectf(t,worst_place<1e-3,"%s: a vertex %.5f m from where bend_place puts it",what,worst_place)
        testing.expectf(t,worst_normal>0.99,"%s: a normal %.4f from that of the bent surface",what,worst_normal)
        testing.expectf(t,worst_tangent<0.02,"%s: a tangent %.4f along its normal",what,worst_tangent)
        low,high:=bend_bounds(bend,bent.rest_min,bent.rest_max)
        for v in now {
            p:=v.position
            if p.x<low.x || p.y<low.y || p.z<low.z || p.x>high.x || p.y>high.y || p.z>high.z {
                testing.expectf(t,false,"%s: %v out of the box of the copy %v %v",what,p,low,high)
                break
            }
        }
    }
    // The levels of its source arrive first.
    for _ in 0..<3 {frame(t,&w,&state,&app,&poses,id)}
    if !testing.expect(t,state.bent[0].valid && state.bent[0].entity==e,"the entity has a copy") {return}
    pose:=core.entity_map_get(&poses.poses,e)
    testing.expect(t,pose!=nil && pose.mesh==state.bent[0].mesh,"and draws it")
    check(t,&renderer,device,&state.bent[0],quarter,"quarter")
    // Once the vertex buffer of the scene stays, nothing changed: no job. Another Bend: written again where it
    // puts the vertices.
    frame(t,&w,&state,&app,&poses,id)
    frame(t,&w,&state,&app,&poses,id)
    testing.expect_value(t,state.job_count,0)
    ranged:=quarter
    ranged.range,ranged.start_offset={-1,0.25},{0.2,-0.1}
    core.edit(&w.bends,e)^=ranged
    frame(t,&w,&state,&app,&poses,id)
    testing.expect_value(t,state.job_count,1)
    check(t,&renderer,device,&state.bent[0],ranged,"ranged")
    // Without the Bend, the entity draws its own mesh and the copy goes.
    core.remove(&w.bends,e)
    frame(t,&w,&state,&app,&poses,id)
    testing.expect(t,!state.bent[0].valid && core.entity_map_get(&poses.poses,e)==nil,"the copy goes with its Bend")
}
