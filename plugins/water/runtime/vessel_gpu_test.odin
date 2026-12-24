package water

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:path/filepath"
import "core:testing"
import erender "mirai:engine/render"
import "mirai:host"
import gpu "mirai:render"
import "mirai:rhi"
import "mirai:rhi/shared_device"
import "mirai:std/base"
import geom "mirai:std/geom"
import mm "mirai:std/math"
import phys "plugins:physics/runtime"

@(private="file")
ROOT :: #directory+"/../../.."

// The copy the stage water_vessel_slosh writes of the liquid of a vessel that sloshes holds every vertex where its
// twin slosh_vertex puts it, with the normal it gives it: in a profile that widens, the surface takes the wave,
// the floor stays and the rim slides along the wall. A wave that does not change writes nothing; once it
// settles, the copy goes.
@(test)
the_gpu_sloshes_the_liquid_where_its_twin_puts_it :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    root,_:=filepath.clean(ROOT,context.temp_allocator)
    loaded,problem:=gpu.shader_assets_load(fmt.tprintf("%s/.mirai/test-shaders/water",root))
    if !testing.expect(t,problem=="",problem) {return}
    device:=shared_device.take_or_skip(t)
    if device==nil {
        gpu.shader_assets_destroy(&loaded)
        return
    }
    renderer:gpu.Renderer
    settings:=gpu.DEFAULT_SETTINGS
    settings.taa,settings.gi_enabled=false,false
    if !testing.expect(t,gpu.renderer_init(&renderer,{device=device,width=64,height=48,settings=settings,shaders=&loaded}),renderer.error) {return}
    defer gpu.renderer_destroy(&renderer)
    assets:host.Assets
    folder:=base.test_folder(t,"water-vessel-slosh")
    if folder=="" || !testing.expect(t,host.assets_init(&assets,{root=folder,renderer=&renderer})) {return}
    defer host.assets_destroy(&assets)
    app:=host.App{allocator=context.allocator,renderer=&renderer,assets=&assets,device=device}
    defer delete(app.extras.instances)
    gpu.scene_world(&renderer,1)
    state:Vessel_Gpu
    defer vessel_gpu_free(&state)
    // A bowl that widens, filled to 12 cm, its floor at the origin.
    made:Vessel_Made
    for p,i in ([][2]f32{{0.03,0},{0.1,0.1},{0.12,0.2}}) {made.points[i].position={p.x,p.y,0}}
    made.count,made.level=3,0.12
    s:Vessel_Solid
    solid_mesh(&assets,&s.liquid,&s.liquid_key,1,"vessel liquid",proc(data:rawptr,out:^geom.Mesh_Buffer,tangents:^[dynamic][4]f32) -> bool {
        m:=(^Vessel_Made)(data)
        return vessel_build(m.points[:m.count],m.level,out,tangents,VESSEL_INSET)
    },&made)
    defer {
        if s.pose!=0 {erender.pose_remove(&renderer,s.pose)}
        host.assets_mesh_release(&assets,s.liquid)
    }
    info:phys.Fluid_Info
    info.slosh,info.slosh_radius=[2]f32{0.012,-0.005},profile_radius(made.points[:made.count],made.level)
    draw :: proc(t:^testing.T,state:^Vessel_Gpu,app:^host.App,s:^Vessel_Solid,pose:erender.Pose_Handle) {
        if state.slosh_count>0 {erender.frame_node(app.renderer,{stage=.Geometry,name="vessel slosh",record=slosh_record,user=state})}
        host.assets_commit(app.assets)
        instance,usable:=erender.mesh_instance(app.assets,{mesh=s.liquid},mm.transform_matrix(mm.Transform{{0,0,0},1,1}))
        instances:[]gpu.Instance_Desc
        if usable {
            instance.pose=pose
            instances={instance}
        }
        camera:=gpu.Camera{position={0,0.5,0.6},forward=linalg.normalize([3]f32{0,-0.6,-0.7}),up={0,1,0},fov_y=60,near=0.05,far=100,exposure=gpu.UNIT_EXPOSURE}
        testing.expect(t,gpu.scene_update(app.renderer,0,instances,true),app.renderer.error)
        testing.expect(t,gpu.renderer_frame(app.renderer,{camera=camera}),app.renderer.error)
    }
    frame :: proc(t:^testing.T,state:^Vessel_Gpu,app:^host.App,s:^Vessel_Solid,info:phys.Fluid_Info,made:^Vessel_Made) {
        state.slosh_count=0
        draw(t,state,app,s,slosh_place(state,app,s,info,made,{}))
    }
    // Every vertex of the copy where slosh_vertex puts it, with its normal; the floor where it was.
    check :: proc(t:^testing.T,renderer:^gpu.Renderer,device:^rhi.Device,pose:erender.Pose_Handle,params:Gpu_Slosh,sheet:^Slosh_Sheet,what:string) -> (raised,slid:bool) {
        rhi.device_wait_idle(device)
        written,rest,count,_,known:=gpu.deformable_vertices(renderer,pose)
        if !testing.expectf(t,known && count>0,"%s: a deformable",what) {return}
        now:=make([]gpu.Gpu_Posed_Vertex,count,context.temp_allocator)
        if !testing.expect(t,rhi.buffer_read_slice(device,renderer.scene.vertex_buffer,u64(written)*4,now)) {return}
        at_rest:=([^]gpu.Gpu_Posed_Vertex)(&renderer.scene.vertices[rest])[:count]
        worst_place,worst_normal:=f32(0),f32(1)
        for v,i in now {
            p:=at_rest[i].position
            want,normal:=slosh_vertex(params,sheet,p,mm.normal_unpack(at_rest[i].normal))
            worst_place=max(worst_place,linalg.length(v.position-want))
            worst_normal=min(worst_normal,linalg.dot(mm.normal_unpack(v.normal),normal))
            if p.y==0 {testing.expectf(t,v.position==p,"%s: the floor stays: %v went to %v",what,p,v.position)}
            raised||=abs(v.position.y-p.y)>0.005
            slid||=linalg.length(v.position.xz)>linalg.length(p.xz)+1e-3
        }
        testing.expectf(t,worst_place<1e-5,"%s: a vertex %v m from where slosh_vertex puts it",what,worst_place)
        testing.expectf(t,worst_normal>0.999,"%s: a normal %v from the one slosh_vertex gives",what,worst_normal)
        return
    }
    for _ in 0..<4 {frame(t,&state,&app,&s,info,&made)}
    if !testing.expect(t,s.pose!=0,"the liquid that sloshes has a copy") {return}
    params:=Gpu_Slosh{wave=info.slosh,radius=info.slosh_radius,level=made.level,inset=VESSEL_INSET,points=3}
    for p,i in made.points[:made.count] {params.profile[i]={p.position.x,p.position.y}}
    raised,slid:=check(t,&renderer,device,s.pose,params,nil,"the first mode")
    testing.expect(t,raised && slid,"the surface takes the wave and the rim slides out along the widening wall")
    // A sheet: a wave along z and a bump, between the middles of its cells.
    N::phys.SHALLOW_CELLS
    sheet:Slosh_Sheet
    for k in 0..<N {
        for j in 0..<N {
            x,z:=-0.12+(f32(j)+0.5)*0.24/N,-0.12+(f32(k)+0.5)*0.24/N
            sheet[k*N+j]=0.1*z+0.01*f32(math.cos(f64(30*x)))
        }
    }
    params.half,params.cells=0.12,N
    state.slosh_count=1
    state.slosh_jobs[0]={pose=s.pose,params=params,sheet=sheet}
    draw(t,&state,&app,&s,s.pose)
    raised,slid=check(t,&renderer,device,s.pose,params,&sheet,"a sheet")
    testing.expect(t,raised,"the surface takes the sheet")
    // Back to the first mode: written again once, then nothing while it does not change; a wave under
    // VESSEL_SLOSH_STILL draws the solid again.
    s.wave=0
    frame(t,&state,&app,&s,info,&made)
    testing.expect_value(t,state.slosh_count,1)
    frame(t,&state,&app,&s,info,&made)
    testing.expect_value(t,state.slosh_count,0)
    info.slosh={}
    frame(t,&state,&app,&s,info,&made)
    testing.expect_value(t,s.pose,erender.Pose_Handle(0))
}
