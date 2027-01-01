package editor

import "core:testing"
import "mirai:core"
import erender "mirai:engine/render"
import "mirai:host"
import gpu "mirai:render"
import "mirai:rhi"
import "mirai:rhi/shared_device"
import mm "mirai:std/math"

@(private) @(test_world) Recorded_World :: struct {using world:Test_World}

// A recording reads the image of its view wide: after the tonemap, the
// window's image without its 8-bit steps; before it, the exposed linear light
// beyond 1. GPU and validation.
@(test)
a_recording_reads_its_frames_wide_before_and_after_the_tonemap :: proc(t:^testing.T) {
    shared_device.hold(t)
    world:Recorded_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    settings:=gpu.DEFAULT_SETTINGS
    settings.probe_budget,settings.probe_rays=64,32
    app,error,_:=host.app_create({gpu=true,gpu_validation=true,assets_root="assets",window_desc={size={96,64}},threads=1,render_settings=settings})
    if app==nil {
        testing.expectf(t,rhi.gpu_skip_allowed(),"no application with a GPU: %v (set MIRAI_ALLOW_GPU_SKIP=1 to skip)",error)
        return
    }
    defer host.app_destroy(app)
    if !testing.expect_value(t,error,host.App_Error.None) {return}
    app.info=test_world_info(&world)
    cube,made:=erender.mesh_instance(app.assets,{shape=.Cube},mm.transform_matrix({position={0,0.5,0},rotation=1,scale={1,1,1}}),{color={0.2,0.9,0.5,1},emission={2,6,3}})
    if !testing.expect(t,made) {return}
    host.assets_commit(app.assets)
    gpu.scene_set_environment(app.renderer,{},{background={0.3,0.05,0.02},use_background=true})
    gpu.scene_update(app.renderer,0,{cube},true)
    host.app_camera_set(app,{position={0,1.2,4},forward={0,-0.7,-4},up={0,1,0},fov_y=40,near=0.05,far=100,exposure=gpu.UNIT_EXPOSURE},true)
    size:=[2]i32{64,48}
    images:[2][]f32
    eight:[]u8
    for wide,i in ([2]gpu.View_Wide{.Display,.Scene}) {
        rec:host.World_Recording
        if !testing.expect(t,host.app_recording_begin(app,&rec,size,wide,false)) {return}
        images[i]=make([]f32,int(size.x*size.y*4))
        for frame in 0..<3 {
            // At 30 Hz two 60 Hz ticks divide consecutive recording draws.
            before:=rhi.frame_number(app.device)
            for _ in 0..<2 {
                testing.expect(t,host.app_frame_begin(app))
                host.app_frame_end(app,draw=false)
            }
            testing.expect_value(t,rhi.frame_number(app.device),before)
            light_frame:=app.renderer.light_frame
            if !testing.expect(t,host.app_recording_frame(app,&rec,&world,images[i]),app.renderer.error) {host.app_recording_end(app,&rec);return}
            testing.expect_value(t,app.renderer.light_frame,light_frame+1)
            turn:u64
            for &view in app.renderer.texture_views {
                if view.texture==rec.texture {turn=view.turn}
            }
            testing.expect_value(t,turn,u64(frame+1))
        }
        if wide==.Display {
            width,height:int
            ok:bool
            eight,width,height,ok=gpu.view_texture_capture(app.renderer,rec.texture,context.allocator)
            testing.expect(t,ok && width==int(size.x) && height==int(size.y))
        }
        host.app_recording_end(app,&rec)
    }
    defer {delete(images[0]);delete(images[1]);delete(eight)}
    // The display image is the 8-bit one less its steps and its dither.
    far,beyond:=0,0
    for value,i in images[0] {
        if i%4==3 {continue}
        testing.expect(t,value>=0 && value<=1)
        if abs(value*255-f32(eight[i]))>2 {far+=1}
    }
    for value,i in images[1] {
        if i%4!=3 && value>1 {beyond+=1}
    }
    testing.expectf(t,far==0,"%d channels of the display image differ from the 8-bit one by more than two steps",far)
    testing.expectf(t,beyond>0,"the linear image keeps the light beyond 1 of the emissive cube")
    testing.expect_value(t,rhi.device_validation_errors(app.device),0)
}
