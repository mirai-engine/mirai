package render

import "core:mem"
import "core:testing"
import "mirai:core"
import "mirai:host"
import gpu "mirai:render"
import "mirai:rhi"
import "mirai:rhi/shared_device"
import mm "mirai:std/math"

@(test)
a_fade_is_given_to_its_instance_alone_without_a_row_or_an_allocation :: proc(t:^testing.T) {
    shared_device.hold(t)
    tracking:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracking,context.allocator)
    defer mem.tracking_allocator_destroy(&tracking)
    context.allocator=mem.tracking_allocator(&tracking)
    settings:=gpu.DEFAULT_SETTINGS
    settings.gi_enabled,settings.taa=false,false
    app,error,_:=host.app_create({gpu=true,gpu_validation=true,assets_root="assets",window_desc={size={160,120}},threads=1,render_settings=settings})
    if !testing.expect_value(t,error,host.App_Error.None) || app==nil {return}
    defer host.app_destroy(app)
    w:Render_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    sync:Render_Sync;defer render_sync_free(&sync)
    w.view.position,w.view.rotation,w.view.size={0,0,5},1,{160,120}
    entities:=[2]core.Entity{core.create(&w.entities),core.create(&w.entities)}
    for e,i in entities {
        pose:=mm.TRANSFORM_IDENTITY;pose.position.x=f32(i)*2-1
        core.add(&w.worlds,e,core.World_Transform{pose,pose})
        core.add(&w.meshes,e,MESH_RENDERER_DEFAULT)
        core.add(&w.values,e,Material_Values{color=i==0?[4]f32{1,0,0,1}:{0,1,0,1},emission=i==0?[3]f32{3,0,0}:{0,3,0}})
    }
    test_world_settle(&w)
    draw :: proc(sync:^Render_Sync,app:^host.App,w:^Render_World) {
        host.app_camera_set(app,host.camera_from_view(w.view),w.view.cut,w.view.carried)
        world_sync(w,sync,app)
    }
    // An opaque entity fades by the pixels of its raster and stays opaque:
    // never blended nor glass to rays, which test it while it fades.
    // With no lights or probes, this check is the only reader of the TLAS.
    inspect :: proc(s:^Pass,user:rawptr) {
        testing.expect((^testing.T)(user),!s.pass.r.scene.tlas_dirty,"rays see the current opacity")
    }
    alphas:=[9]f32{1,0.5,0,1,0.75,0.25,0.5,0,1}
    whole:=0
    for alpha,pass in alphas {
        core.edit(&w.values,entities[0]).color.a=alpha
        host.app_frame_begin(app)
        draw(&sync,app,&w)
        testing.expect(t,frame_node(app.renderer,{stage=.Simulate,name="inspect opacity",
            uses={{resource=.Ray_Scene}},record=inspect,user=t}))
        if pass>0 {
            touched:=app.renderer.scene.touched[0]
            testing.expect(t,touched&1!=0 && touched&2==0 && len(sync.made)==0,"the instance whose opacity changed goes alone, and is not made again")
            if (alpha<1)==(alphas[pass-1]<1) {testing.expect(t,!app.renderer.scene.tlas_dirty && !app.renderer.scene.tlas_nodes_dirty && !app.renderer.scene.tlas_refs_dirty,"another fade changes nothing rays trace")}
        }
        testing.expect_value(t,len(app.renderer.scene.translucent),0)
        // A unit cube that never moved is solid to every ray, the size it has aside (gpu.INSTANCE_FLAG_SMALL).
        hw:=app.renderer.scene.hw_instances[0].mask_flags
        testing.expect_value(t,hw&0xff,u32(gpu.RAY_SOLID))
        testing.expect_value(t,hw&rhi.TLAS_ALPHA_TESTED!=0,alpha<1)
        testing.expect_value(t,sync.drawn.entities[0],entities[0])
        testing.expect_value(t,sync.drawn.entities[1],entities[1])
        host.app_frame_end(app)
        pixels,_,_,captured:=host.app_capture_pixels(app)
        if !testing.expect(t,captured) {delete(pixels);return}
        red,green:=0,0
        for at in 0..<len(pixels)/4 {
            color:=pixels[at*4:][:3]
            if int(color[0])>20 && int(color[0])>2*max(int(color[1]),int(color[2])) {red+=1}
            // PBR Neutral takes a bright pure green toward white: it stays the strongest channel by half.
            if int(color[1])>20 && 2*int(color[1])>3*max(int(color[0]),int(color[2])) {green+=1}
        }
        // Without TAA the pattern shows: the share of the pixels of the entity that are drawn is its alpha.
        if pass==0 {whole=red}
        testing.expectf(t,whole>100 && abs(f32(red)-alpha*f32(whole))<=0.1*f32(whole),"alpha %f draws that share of the %d pixels of the fading entity, not %d",alpha,whole,red)
        testing.expect(t,green>100,"the unchanged entity remains visible")
        delete(pixels)
    }
    // The pattern moves each frame: from a cut, 8 frames draw every pixel of
    // a half-faded entity in 4 of them, which the TAA blends evenly.
    {
        core.edit(&w.values,entities[0]).color.a=0.5
        counts:map[int]int;defer delete(counts)
        for frame in 0..<8 {
            w.view.cut=frame==0
            host.app_frame_begin(app)
            draw(&sync,app,&w)
            host.app_frame_end(app)
            pixels,_,_,captured:=host.app_capture_pixels(app)
            if !testing.expect(t,captured) {delete(pixels);return}
            for at in 0..<len(pixels)/4 {
                color:=pixels[at*4:][:3]
                if int(color[0])>20 && int(color[0])>2*max(int(color[1]),int(color[2])) {counts[at]+=1}
            }
            delete(pixels)
        }
        w.view.cut=false
        uneven:=0
        for _,count in counts {if count!=4 {uneven+=1}}
        testing.expectf(t,len(counts)>100 && uneven==0,"%d of the %d pixels of the entity are drawn in other than half of the frames",uneven,len(counts))
    }
    // The pipelines the frames above asked for ahead of time arrive as loads:
    // they are in place, and in the store, before the frames that are counted.
    gpu.renderer_pipelines_wait(app.renderer,all=true)
    host.app_frame_begin(app)
    draw(&sync,app,&w)
    host.app_frame_end(app)
    material_rows:=len(app.assets.material_descs)
    allocations:=tracking.total_allocation_count
    for pass in 0..<32 {
        core.edit(&w.values,entities[0]).color.a=f32(pass%7)/6
        host.app_frame_begin(app)
        draw(&sync,app,&w)
        host.app_frame_end(app)
    }
    testing.expect_value(t,tracking.total_allocation_count,allocations)
    testing.expect_value(t,len(app.assets.material_descs),material_rows)
    testing.expect_value(t,app.assets.stats.derived,0)
    core.remove(&w.meshes,entities[1]);test_world_settle(&w)
    host.app_frame_begin(app)
    draw(&sync,app,&w)
    host.app_frame_end(app)
    testing.expect_value(t,drawn_count(app.renderer),1)
    testing.expect_value(t,sync.drawn.entities[0],entities[0])
    core.add(&w.meshes,entities[1],MESH_RENDERER_DEFAULT);test_world_settle(&w)
    host.app_frame_begin(app)
    draw(&sync,app,&w)
    host.app_frame_end(app)
    testing.expect_value(t,drawn_count(app.renderer),2)
    testing.expect_value(t,sync.drawn.entities[1],entities[1])
    testing.expect_value(t,rhi.device_validation_errors(app.device),0)
}
