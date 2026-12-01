package editor

import "core:mem"
import "core:testing"
import erender "mirai:engine/render"
import "mirai:host"
import gpu "mirai:render"
import "mirai:rhi"
import "mirai:rhi/shared_device"
import mm "mirai:std/math"

@(private) @(test_world) Shown_World :: struct {using world:Test_World}

@(test)
capture_without_ui_draws_the_world_alone_at_the_size_asked_for :: proc(t:^testing.T) {
    shared_device.hold(t)
    shown:Shown_World
    if !test_world_init(t,&shown) {return}
    defer test_world_destroy(&shown)
    settings:=gpu.DEFAULT_SETTINGS
    settings.taa=false
    app,error,_:=host.app_create({gpu=true,gpu_validation=true,assets_root="assets",window_desc={size={128,96}},threads=1,render_settings=settings})
    if app==nil {
        testing.expectf(t,rhi.gpu_skip_allowed(),"no application with a GPU: %v (set MIRAI_ALLOW_GPU_SKIP=1 to skip)",error)
        return
    }
    defer host.app_destroy(app)
    if !testing.expect_value(t,error,host.App_Error.None) {return}
    app.info=test_world_info(&shown)
    session:=Session{app=app,info=app.info,edit_world=&shown}
    cube,made:=erender.mesh_instance(app.assets,{shape=.Cube},mm.transform_matrix({position={0,0.5,0},rotation=1,scale={1,1,1}}),{color={0.2,0.9,0.5,1},emission={0.05,0.3,0.15}})
    if !testing.expect(t,made) {return}
    cube.uniform_color,cube.highlight=true,HIGHLIGHT_SELECTED
    host.assets_commit(app.assets)
    gpu.scene_set_environment(app.renderer,{},{background={0.02,0.02,0.1},use_background=true})
    gpu.scene_update(app.renderer,0,{cube},true)
    // A fixed exposure: metered, the dark backdrop would be made middle gray.
    host.app_camera_set(app,{position={0,1.2,4},forward={0,-0.7,-4},up={0,1,0},fov_y=40,near=0.05,far=100,exposure=gpu.UNIT_EXPOSURE},true)
    red:=[4]f32{1,0,0,1}
    panel:=[6]gpu.Ui_Vertex{{position={0,0,0},color=red},{position={32,0,0},color=red},{position={32,24,0},color=red},{position={0,0,0},color=red},{position={32,24,0},color=red},{position={0,24,0},color=red}}
    for _ in 0..<3 {
        host.app_frame_begin(app)
        host.extras_ui_layer_add(&app.extras,{vertices=panel[:]})
        host.app_frame_end(app)
    }
    at :: proc(pixels:[]u8,width,x,y:int) -> [3]int {i:=(y*width+x)*4;return {int(pixels[i]),int(pixels[i+1]),int(pixels[i+2])}}
    count :: proc(pixels:[]u8,keep:proc(c:[3]int) -> bool) -> int {
        n:=0
        for i in 0..<len(pixels)/4 {if keep({int(pixels[i*4]),int(pixels[i*4+1]),int(pixels[i*4+2])}) {n+=1}}
        return n
    }
    cube_pixel :: proc(c:[3]int) -> bool {return c.g>c.r+20 && c.g>c.b+10}
    outline_pixel :: proc(c:[3]int) -> bool {return c.r>c.g+30 && c.g>c.b+30}
    with_ui,ui_width,ui_height,ui_read:=api_capture_image(&session,true,{})
    defer delete(with_ui,app.allocator)
    alone,width,height,read:=api_capture_image(&session,false,{128,96})
    defer delete(alone,app.allocator)
    sized,sized_width,sized_height,sized_read:=api_capture_image(&session,false,api_capture_size(app.drawable,64,0))
    defer delete(sized,app.allocator)
    if !testing.expect(t,ui_read && read && sized_read,app.renderer.error) {return}
    seen:=api_capture_seen(app)
    testing.expectf(t,seen.instances>0 && seen.copies_seen>0 && seen.copies_drawn==seen.copies_seen,"the camera sees the cube: %v",seen)
    testing.expect_value(t,[2]int{ui_width,ui_height},[2]int{128,96})
    testing.expect_value(t,[2]int{width,height},[2]int{128,96})
    testing.expect_value(t,[2]int{sized_width,sized_height},[2]int{64,48})
    testing.expect_value(t,len(sized),64*48*4)
    corner:=at(with_ui,128,4,4)
    testing.expectf(t,corner.r>200 && corner.g<40,"the window has the UI over the world: %v",corner)
    corner=at(alone,128,4,4)
    testing.expectf(t,corner.r<40,"the world alone has no UI: %v",corner)
    testing.expect(t,mem.compare(with_ui,alone)!=0,"the image without the UI differs from the window")
    testing.expect(t,count(with_ui,outline_pixel)>0,"the window outlines the selection")
    testing.expect_value(t,count(alone,outline_pixel),0)
    testing.expectf(t,count(alone,cube_pixel)>200,"the world is drawn through the camera: %d pixels",count(alone,cube_pixel))
    testing.expectf(t,count(sized,cube_pixel)>50,"and at the size asked for: %d pixels",count(sized,cube_pixel))
    host.app_camera_set(app,{position={0,1.2,4},forward={0,0,1},up={0,1,0},fov_y=40,near=0.05,far=100,exposure=gpu.UNIT_EXPOSURE},true)
    away,_,_,away_read:=api_capture_image(&session,false,{64,48})
    defer delete(away,app.allocator)
    seen=api_capture_seen(app)
    testing.expectf(t,away_read && seen.instances>0 && seen.copies_seen==0,"the camera looks away from what is there: %v",seen)
    testing.expect_value(t,api_capture_size({1280,720},0,360),[2]i32{640,360})
    testing.expect_value(t,api_capture_size({1280,720},0,0),[2]i32{1280,720})
    app.scene={0,24,app.drawable.x,app.drawable.y-24}
    testing.expect_value(t,api_capture_viewport(app),[2]i32{app.drawable.x,app.drawable.y-24})
    testing.expect_value(t,rhi.device_validation_errors(app.device),0)
}
