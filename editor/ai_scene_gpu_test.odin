package editor

import "core:math"
import "core:mem"
import "core:testing"
import "core:time"
import "mirai:asset"
import "mirai:host"
import gpu "mirai:render"
import "mirai:rhi"
import "mirai:rhi/shared_device"
import "mirai:std/base"
import mm "mirai:std/math"

@(test)
ai_scene_figures_render_as_transient_geometry_and_reuse_descriptors :: proc(t:^testing.T) {
    shared_device.hold(t)
    settings:=gpu.DEFAULT_SETTINGS
    settings.taa=false
    mounts:=[1]asset.Registry_Mount{{folder=EDITOR_ASSETS,prefix=EDITOR_ASSETS_PREFIX}}
    app,error,_:=host.app_create({gpu=true,gpu_validation=true,assets_root="assets",asset_mounts=mounts[:],window_desc={size={128,128}},threads=1,render_settings=settings})
    if app==nil {
        testing.expectf(t,rhi.gpu_skip_allowed(),"no application with a GPU: %v (set MIRAI_ALLOW_GPU_SKIP=1 to skip)",error)
        return
    }
    defer host.app_destroy(app)
    if !testing.expect_value(t,error,host.App_Error.None) {return}
    viewport:=Viewport{orbit=ORBIT_DEFAULT}
    session:=Session{app=app,viewport=&viewport}
    // It faces the camera, which looks at it along -Z.
    task:=Ai_Task{id=7,anchor_set=true,look={0,0,1}}
    figure:Presence
    ready:=false
    for _ in 0..<8 {
        ready=ai_scene_figure_prepare(&session,{},&task,&figure)
        host.assets_commit(app.assets)
        if ready {break}
    }
    if !testing.expect(t,ready,"the pup of the editor's assets loads") {return}
    file:asset.Asset
    if testing.expect_value(t,asset.asset_load(&file,EDITOR_ASSETS+"/presence/pup.mesh"),asset.Error.None) {
        defer asset.asset_close(&file)
        view,error:=asset.mesh_view(&file,&app.assets.types)
        if testing.expect_value(t,error,asset.Error.None) && testing.expect(t,len(view.slots)>int(PRESENCE_STARS_SLOT)) {
            labels:=[4]string{"Color arnes","Color franja nave","Color pantalla","Color estrellas"}
            for slot,i in PRESENCE_COLOR_SLOTS {
                testing.expect_value(t,base.text_get(view.slots[slot].label[:]),labels[i])
            }
        }
    }
    before:=figure
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator);defer mem.tracking_allocator_destroy(&tracker)
    {
        context.allocator=mem.tracking_allocator(&tracker)
        for _ in 0..<64 {testing.expect(t,ai_scene_figure_prepare(&session,{},&task,&figure))}
    }
    testing.expect_value(t,tracker.total_allocation_count,i64(0))
    testing.expect_value(t,figure,before)
    instance:=figure.instance
    testing.expect_value(t,instance.object_id,u64(0))
    testing.expect(t,instance.copy_owner==PRESENCE_OWNER && instance.copy_variant==u64(task.id))
    testing.expect_value(t,instance.highlight,agent_level(int(task.color_index)))
    testing.expect_value(t,instance.slot_materials[0],u32(0))
    testing.expect_value(t,instance.slot_materials[4],u32(0))
    color:=agent_color(int(task.color_index))
    linear:=mm.srgb_to_linear([3]f32{f32(color[0])/255,f32(color[1])/255,f32(color[2])/255})
    // The instance holds the color of each colored part over the row of its material.
    held :: proc(instance:gpu.Instance_Desc,row:u32,at:uintptr,value:[3]f32) -> bool {
        values,want,found:=instance.material_values,transmute([3]u32)value,0
        for entry in values.entries[:values.count] {
            first,count:=entry.word&(1<<gpu.INSTANCE_VALUE_COUNT_SHIFT-1),entry.word>>gpu.INSTANCE_VALUE_COUNT_SHIFT
            for c in u32(0)..<3 {
                word:=u32(at/4)+c
                if entry.row==row && word>=first && word<first+count && entry.words[word-first]==want[c] {found+=1}
            }
        }
        return found==3
    }
    for slot in PRESENCE_COLOR_SLOTS {
        row:=instance.slot_materials[slot]
        if testing.expect(t,row>0,"each colored part shows the material of its slot") {
            testing.expectf(t,held(instance,row-1,offset_of(gpu.Gpu_Material,base_color),linear),"slot %d holds its color",slot)
            if slot==PRESENCE_STARS_SLOT {testing.expect(t,held(instance,row-1,offset_of(gpu.Gpu_Material,emission),linear),"the stars glow in it")}
        }
    }
    other:Presence
    other_color:=agent_color(1)
    testing.expect(t,presence_prepare(&session,&other,figure.at+{0.75,0,0},math.PI,other_color,agent_level(1),100))
    testing.expect(t,other.instance.material_values!=instance.material_values,"different figures retain different colors")

    host.assets_commit(app.assets)
    renderer:=app.renderer
    instances:=[2]gpu.Instance_Desc{instance,other.instance}
    for &shown in instances {shown.highlight=0}
    gpu.scene_set_environment(renderer,{direction={0.3,0.8,0.6},color={1,1,1},illuminance=math.PI,enabled=true,indirect=1,scattering=1},{background={},use_background=true})
    gpu.scene_update(renderer,0,instances[:],true)
    camera:=gpu.Camera{position={0.375,0.5,2.4},forward={0,-0.05,-2.4},up={0,1,0},fov_y=45,near=0.05,far=100}
    // The textures of its materials arrive in jobs over frames, as the editor's frames take them.
    started:=time.tick_now()
    for host.app_assets_arriving(app)>0 && time.tick_since(started)<10*time.Second {
        app.stats.frames+=1
        host.app_textures_stream(app)
        if !testing.expect(t,gpu.renderer_frame(renderer,{camera=camera}),renderer.error) {return}
    }
    testing.expect_value(t,host.app_assets_arriving(app),0)
    for _ in 0..<4 {testing.expect(t,gpu.renderer_frame(renderer,{camera=camera}),renderer.error)}
    rhi.device_wait_idle(app.device)
    pixels,width,height,ok:=gpu.renderer_capture(renderer)
    testing.expect(t,ok,renderer.error)
    if ok {
        defer delete(pixels)
        mint,purple,fur:=0,0,0
        for i in 0..<width*height {
            r,g,b:=int(pixels[i*4]),int(pixels[i*4+1]),int(pixels[i*4+2])
            if g>r+8 && g>b+3 {mint+=1}
            if b>r+8 && b>g+8 {purple+=1}
            if r>g+30 && g>b+20 {fur+=1}
        }
        testing.expectf(t,fur>300,"the dog is real rendered geometry with its own colors: %d pixels",fur)
        testing.expectf(t,mint>20 && purple>20,"both figures show their colors at once: mint %d, purple %d pixels",mint,purple)
    }
    testing.expect_value(t,rhi.device_validation_errors(app.device),0)
}
