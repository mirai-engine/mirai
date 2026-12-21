package metalfx

import "core:testing"
import render "mirai:engine/render"
import "mirai:host"
import gpu "mirai:render"
import "mirai:rhi"
import "mirai:rhi/shared_device"
import "mirai:std/base"

// Two equal-size views of different emissive surfaces. A failed scaler must
// show the current, unresolved scene in that same frame, even after success.
@(test)
metalfx_keeps_per_view_histories_and_shows_the_scene_when_creation_fails :: proc(t:^testing.T) {
    device:=shared_device.take_or_skip(t)
    if device==nil {return}
    r:=new(gpu.Renderer)
    defer free(r)
    settings:=gpu.DEFAULT_SETTINGS
    settings.gi_enabled,settings.sun_shadows,settings.taa=false,false,true
    settings.resolution=96
    if !testing.expect(t,gpu.renderer_init(r,{device=device,width=256,height=128,settings=settings}),r.error) {return}
    defer gpu.renderer_destroy(r)
    assets:host.Assets
    folder:=base.test_folder(t,"metalfx-views")
    if folder=="" || !testing.expect(t,host.assets_init(&assets,{root=folder,renderer=r,capacity=32})) {return}
    defer host.assets_destroy(&assets)
    cube:=host.assets_shape(&assets,.Cube)
    if !testing.expect(t,cube!=nil) {return}
    gpu.scene_world(r,1)
    views:[2]gpu.Frame_View
    boxes:[2]gpu.Instance_Desc
    for &view,i in views {
        x:=f32(i*6-3)
        view.rect={i32(i)*128,0,128,128}
        view.camera={
            position={x,0,4},forward={0,0,-1},up={0,1,0},fov_y=60,near=0.05,far=100,
            exposure=gpu.UNIT_EXPOSURE,slot=u8(i+1),
        }
        transform:matrix[4,4]f32=1
        transform[0,0],transform[1,1],transform[0,3]=3,3,x
        boxes[i]={object_id=u64(i+1),mesh=cube.handle,transform=transform}
        boxes[i].emission[i]=2
    }
    if !testing.expect(t,gpu.scene_update(r,0,boxes[:],true),r.error) {return}
    app:=host.App{allocator=context.allocator,renderer=r,assets=&assets,device=device}
    graphics:=render.GRAPHICS_SETTINGS_DEFAULT
    base.text_set(graphics.antialiasing[:],METALFX_NAME)
    state:=Metalfx_Runtime{checked=true,supported=true}
    defer {
        rhi.device_wait_idle(device)
        metalfx_release(&state)
        testing.expect(t,rhi.device_validation_errors(device)==0,rhi.device_validation_message(device))
    }

    expect_color :: proc(t:^testing.T,r:^gpu.Renderer,views:[]gpu.Frame_View) {
        rhi.device_wait_idle(r.device)
        pixels,w,_,ok:=gpu.renderer_capture(r,context.temp_allocator)
        if !testing.expect(t,ok,r.error) {return}
        for view in views {
            center:=(int(view.rect.x+view.rect.z/2)+int(view.rect.y+view.rect.w/2)*w)*4
            rgb:=pixels[center:][:3]
            channel:=int(view.camera.slot)-1
            testing.expectf(t,int(rgb[channel])>int(rgb[1-channel])+100,"slot %d shows %v",view.camera.slot,rgb)
        }
    }

    // Supply a nil native device without changing the actual renderer or textures.
    metalfx_render(&state,graphics,&app)
    if !testing.expect(t,gpu.renderer_frame(r,{camera=views[0].camera}),r.error) {return}
    testing.expect(t,state.views[0].next_frame==r.frame && !state.views[0].encoded)
    testing.expect(t,r.main.targets.height==96 && r.main.resources_frames==0 && !r.main.targets.taa_valid)
    single:=views[0]
    single.rect.z=256
    expect_color(t,r,{single})
    exposure,jitter:=r.main.exposure_generation,r.main.prev_jitter
    metalfx_render(&state,graphics,&app)
    if !testing.expect(t,gpu.renderer_frame(r,{camera=single.camera}),r.error) {return}
    testing.expect(t,r.main.has_previous && r.main.targets.hiz_valid && r.main.resources_frames==0)
    testing.expect(t,r.main.exposure_generation==exposure && r.main.prev_jitter==jitter)
    expect_color(t,r,{single})
    state.device=render.renderer_native_device(r)
    if !metalfx_supported(state.device) {return}
    settings.resolution=128
    if !testing.expect(t,gpu.renderer_apply_settings(r,settings),r.error) {return}

    handles:[2]rawptr
    for i in 0..<4 {
        if i==2 {views[0].camera,views[1].camera=views[1].camera,views[0].camera}
        metalfx_render(&state,graphics,&app)
        if !testing.expect(t,gpu.renderer_frame(r,{views=views[:]}),r.error) {return}
        for view,j in state.views[:2] {
            if !testing.expect(t,view.encoded && view.scaler.handle!=nil) {return}
            if i==0 {handles[j]=view.scaler.handle}
            testing.expect(t,view.scaler.handle==handles[j])
        }
        testing.expect(t,handles[0]!=handles[1])
        expect_color(t,r,views[:])
    }

    // Only the resized view needs a new scaler. Its sibling still encodes.
    state.device=nil
    views[0].rect.z=112
    views[0].camera,views[1].camera=views[1].camera,views[0].camera
    metalfx_render(&state,graphics,&app)
    retired:=r.frame%render.MAX_FRAMES_IN_FLIGHT
    if !testing.expect(t,gpu.renderer_frame(r,{views=views[:]}),r.error) {return}
    testing.expect(t,!state.views[0].encoded && state.views[0].retired[retired].handle==handles[0])
    testing.expect(t,state.views[1].encoded && state.views[1].scaler.handle==handles[1])
    testing.expect(t,r.views[0].has_previous && r.views[0].resources_frames==0)
    testing.expect(t,r.views[1].has_previous && r.views[1].resources_frames==1)
    expect_color(t,r,views[:])

    state.device=render.renderer_native_device(r)
    views[0].rect.z=128
    for _ in 0..<render.MAX_FRAMES_IN_FLIGHT {
        metalfx_render(&state,graphics,&app)
        if !testing.expect(t,gpu.renderer_frame(r,{views=views[:]}),r.error) {return}
    }
    testing.expect(t,state.views[0].encoded && state.views[0].retired[retired].handle==nil)
    expect_color(t,r,views[:])
}
