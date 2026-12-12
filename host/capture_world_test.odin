package host

import "core:fmt"
import "core:testing"
import "core:time"
import "mirai:asset"
import render "mirai:render"
import "mirai:rhi"
import "mirai:rhi/shared_device"
import "mirai:std/base"
import mm "mirai:std/math"

@(private="file")
Capture_Seen :: struct {
    using clock:Clock_Test_World,
    scene:[4]f32,player:[4]i32,ran:bool,
    sample:f32,
}

@(private="file")
capture_seen_ui :: proc(world,shared,editor,app:rawptr) {
    seen:=cast(^Capture_Seen)world
    a:=cast(^App)app
    seen.scene,seen.player,seen.ran=app_scene_points(a),app_player_rect(a,0,1),true
}

// A world drawn off the window has the whole image for its UI and its
// players, not the part of the window that the view of the editor takes; the
// window keeps its part.
@(test)
a_world_drawn_off_the_window_fills_the_image :: proc(t:^testing.T) {
    shared_device.hold(t)
    app,error,_:=app_create({gpu=true,window=true,window_desc={size={64,48},hidden=true},fixed_dt=1.0/60,threads=1})
    if app==nil {
        testing.expectf(t,rhi.gpu_skip_allowed(),"no application with a GPU: %v (set MIRAI_ALLOW_GPU_SKIP=1 to skip)",error)
        return
    }
    defer app_destroy(app)
    seen:Capture_Seen
    if !test_world_init(t,&seen.clock) {return}
    defer test_world_destroy(&seen.clock)
    info:=test_world_info(&seen.clock)
    info.loops[.Game][.Ui]=capture_seen_ui
    info.loops[.Game][.Render]=proc(data,_,_,_:rawptr) {
        w:=cast(^Capture_Seen)data
        w.sample=w.frame_time.alpha
    }
    app.info=info
    defer app.info=nil
    rail:=[4]i32{8,0,app.drawable.x-8,app.drawable.y}
    app.scene,app.scene_shift=rail,{0.1,0}
    seen.frame_time.alpha=0.25
    pixels,width,height,ok:=app_capture_world(app,&seen,1)
    defer delete(pixels,app.allocator)
    if !testing.expect(t,ok && seen.ran,app_draw_problem(app)) {return}
    testing.expect_value(t,[2]i32{i32(width),i32(height)},app.drawable)
    testing.expect_value(t,seen.scene,[4]f32{})
    testing.expect_value(t,seen.player,[4]i32{0,0,app.drawable.x,app.drawable.y})
    testing.expect(t,app.scene==rail && app.scene_shift==[2]f32{0.1,0},"the window keeps the part of its view")
    testing.expect_value(t,seen.sample,f32(0.25))
    lines:[1]render.Debug_Lines
    for overlay in ([2]bool{false,true}) {
        debug:=lines[:1] if overlay else nil
        shot,_,_,drawn:=app_capture_world(app,&seen,2,debug=debug,at_tick=!overlay)
        delete(shot,app.allocator)
        testing.expect(t,drawn,app_draw_problem(app))
        testing.expect_value(t,seen.sample,f32(1))
        testing.expect_value(t,seen.frame_time.alpha,f32(0.25))
    }

    vertices:=[3]asset.Vertex{{position={0,0,0}},{position={1,0,0}},{position={0,0,1}}}
    indices:=[3]u32{0,2,1}
    mesh:asset.Mesh_Geometry
    if !testing.expect(t,asset.mesh_build({vertices=vertices[:]},indices[:],&mesh,context.temp_allocator)) {return}
    handle,request,queued:=render.mesh_add_over_frames(app.renderer,mesh,nil)
    if !testing.expect(t,queued && render.mesh_upload_pending(app.renderer,request)) {return}
    defer render.mesh_remove(app.renderer,handle)
    defer app_assets_releases_stop(app)
    app.asset_releases.queued=make([dynamic]Assets_Prepared,app.allocator)
    append(&app.asset_releases.uploading,Assets_Prepared{kind=.Mesh,mesh_upload=request})
    before:=app.stats.frames
    after,_,_,complete:=app_capture_world(app,&seen,1,wait=5*time.Second)
    defer delete(after,app.allocator)
    testing.expect(t,complete && app.stats.frames>before+1,"the capture settles after the upload")
    testing.expect(t,!app_assets_uploading(app) && !render.mesh_upload_pending(app.renderer,request))
}

@(test)
opening_waits_for_the_arriving_mesh_and_its_first_glass_pass :: proc(t:^testing.T) {
    shared_device.hold(t)
    root:=base.test_folder(t,"opening-glass")
    if root=="" {return}
    pane:=base.Asset_Id{9,1}
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    points:=[3][3]f32{{-2,0,-2},{2,0,-2},{0,0,2}}
    vertices:[3]asset.Vertex
    for p,i in points {vertices[i]={position=p,normal=mm.normal_pack({0,1,0}),color=0xffffffff}}
    if !testing.expect_value(t,mesh_save_test(fmt.tprintf("%s/pane.mesh",root),&types,pane,vertices[:],{0,2,1}),asset.Error.None) {return}
    info,ok:=test_info(t,Input_Test_World)
    if !ok {return}
    defer test_info_destroy(&info)
    info.loops[.Game][.Render]=proc(_,_,_,_:rawptr) {}
    app,error,cause:=app_create({info=&info,window=true,window_desc={size={96,64},hidden=true},
        fixed_dt=1.0/60,threads=1,assets_root=root,render_later={.Glass}})
    if app==nil {
        testing.expectf(t,rhi.gpu_skip_allowed(),"GPU application: %v %s",error,cause)
        return
    }
    defer app_destroy(app)
    app.world=app_world_create(app)
    if !testing.expect(t,app.world!=nil) {return}
    w:=cast(^Input_Test_World)app.world
    r:=app.renderer
    app.camera={position={0,5,0},forward={0,-1,0},up={0,0,-1},fov_y=60,near=0.05,far=100,exposure=CAMERA_DEFAULT.exposure}
    before:=render.renderer_pipelines_asked(r)
    glass:=render.DEFAULT_MATERIAL
    glass.opacity,glass.alpha_mode,glass.transmission=0.6,.Blend,1
    if !testing.expect(t,render.materials_set(r,{glass}) && r.pipelines_async && app.assets.arrive) {return}
    render.scene_set_environment(r,{},{})
    start:=time.tick_now()
    shown:=false
    for !w.frame.view_ready && time.tick_since(start)<60*time.Second {
        if !testing.expect(t,app_frame_begin(app)) {return}
        app_game_frame(app,app.world)
        arrived:=false
        if !shown {
            if mesh:=assets_mesh_shown(app.assets,pane);mesh!=nil {
                if !testing.expect(t,app_assets_uploading(app) && render.mesh_uploading(r,mesh.handle)) {return}
                arrived=true
                shown=render.scene_update(r,0,{{object_id=1,mesh=mesh.handle,transform=1,material=1,tint=1}},true)
            }
        }
        app_frame_end(app)
        if arrived {
            testing.expect(t,shown && r.scene.hidden_count==0 && len(r.scene.translucent)==1)
            testing.expect(t,!render.mesh_uploading(r,assets_mesh(app.assets,pane).handle))
        }
        if !testing.expect(t,app.stats.ticks==0 && (!w.frame.view_ready || shown && app_pending(app)=={})) {return}
    }
    if !testing.expect(t,w.frame.view_ready,app_draw_problem(app)) {return}
    records:[64]render.Pipeline_Record
    n,lost:=render.renderer_pipeline_records(r,before,render.renderer_pipelines_asked(r),records[:])
    bound:=false
    for record in records[:n] {
        if record.featured && record.feature==.Glass && record.used!={} {bound=true}
    }
    testing.expect(t,bound && lost==0,"the first complete draw bound glass before accepting input")
    testing.expect(t,app_frame(app) && app.stats.ticks==1 && !w.input.awaiting_view)
    testing.expectf(t,rhi.device_validation_errors(app.device)==0,"%s",rhi.device_validation_message(app.device))
}
