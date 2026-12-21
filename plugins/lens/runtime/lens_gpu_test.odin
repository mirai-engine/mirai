package lens

import "core:mem"
import "core:testing"
import "mirai:host"
import gpu "mirai:render"
import "mirai:rhi"
import "mirai:rhi/shared_device"
import "mirai:std/base"
import mm "mirai:std/math"

// Bloom downsamples and upsamples through its mip chain using per-mip views
// without overlapping SRV/UAV subresources or synchronization hazards, and
// scatters bright light onto neighboring dark pixels.
@(test)
lens_bloom_mip_chain_runs_without_sync_hazards :: proc(t:^testing.T) {
    shaders,problem:=gpu.shader_assets_load(#directory+"/../../../.mirai/test-shaders/lens")
    if !testing.expect(t,problem=="",problem) {return}
    device:=shared_device.take_or_skip(t)
    if device==nil {gpu.shader_assets_destroy(&shaders);return}
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    allocator:=mem.tracking_allocator(&tracker)
    r:=new(gpu.Renderer)
    defer free(r)
    defer gpu.renderer_destroy(r)
    settings:=gpu.DEFAULT_SETTINGS
    settings.taa=false
    settings.gi_enabled=false
    if !testing.expect(t,gpu.renderer_init(r,{
        device=device,width=128,height=128,settings=settings,shaders=&shaders,allocator=allocator,
    }),r.error) {return}
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{
        root=base.test_folder(t,"lens-gpu"),renderer=r,
    })) {return}
    defer host.assets_destroy(&assets)
    cube:=host.assets_shape(&assets,.Cube)
    if !testing.expect(t,cube!=nil) {return}

    bright:=gpu.DEFAULT_MATERIAL
    bright.unlit=true
    bright.base_color={0,0,0}
    bright.emission={200,200,200}
    gpu.materials_set(r,{bright})
    spot:=mm.transform_matrix({position={0,0,0},rotation=mm.TRANSFORM_IDENTITY.rotation,scale={0.3,0.3,0.3}})
    gpu.scene_update(r,0,{{object_id=1,mesh=cube.handle,transform=spot,material=1,tint=1}},true)
    gpu.scene_set_environment(r,{},{background={0,0,0},use_background=true})

    camera:=gpu.Camera{
        position={0,0,5},forward={0,0,-1},up={0,1,0},fov_y=45,near=0.1,far=50,
        exposure=gpu.UNIT_EXPOSURE,
    }
    state:=new(Lens_Gpu)
    defer free(state)
    state.views[0]={lens={bloom=0.25,focus=10,sensor=0.024},aperture=4,shutter=1.0/60,used=true}
    sh:=LENS_SHADERS
    for &pipeline,pass in state.pipelines {
        pipeline=gpu.stage_pipeline(r,{stage=.Post,shader=sh[pass],name=sh[pass]})
        if !testing.expectf(t,pipeline!=0,"lens pipeline %s",sh[pass]) {return}
    }

    // A pass of the Post stage after the lens samples the image it blurred down.
    Blur_Read :: struct {blur:gpu.Render_Resource,read:bool}
    blur_read :: proc(pass:^gpu.Stage_Pass,user:rawptr) {
        seen:=cast(^Blur_Read)user
        seen.read=gpu.pass_resource(pass,0,seen.blur)
    }
    seen:=Blur_Read{blur=gpu.resource_declare(r,BLURRED)}
    before_errors:=rhi.device_validation_errors(device)
    for frame in 0..<3 {
        seen.read=false
        lens_node(r,state)
        gpu.frame_node(r,{stage=.Post,name="blur read",uses={{resource=seen.blur}},record=blur_read,user=&seen})
        if !testing.expect(t,gpu.renderer_frame(r,{camera=camera,time=f32(frame)/60}),r.error) {return}
    }
    rhi.device_wait_idle(device)
    after_errors:=rhi.device_validation_errors(device)
    testing.expectf(t,after_errors==before_errors,"bloom produced %d validation error(s): %s",after_errors-before_errors,rhi.device_validation_message(device))
    testing.expect(t,seen.read,"a pass after the lens finds its blurred levels")

    pixels,width,height,captured:=gpu.renderer_capture(r,context.temp_allocator)
    if !testing.expect(t,captured,r.error) {return}
    // Near the bright cube, bloom lifts pixels that would otherwise be black.
    near_at:=((height/2)*width+(width/2+width/6))*4
    testing.expectf(t,pixels[near_at]>0 || pixels[near_at+1]>0 || pixels[near_at+2]>0,"bloom halo should lift dark pixels near the emitter: %v",pixels[near_at:near_at+4])
}
