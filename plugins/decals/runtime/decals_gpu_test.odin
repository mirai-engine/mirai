package decals

import "core:mem"
import "core:testing"
import render "mirai:engine/render"
import "mirai:asset"
import "mirai:host"
import gpu "mirai:render"
import "mirai:rhi"
import "mirai:rhi/shared_device"
import "mirai:std/base"
import mm "mirai:std/math"

@(test)
decals_blend_surface_properties_in_order :: proc(t:^testing.T) {
    device:=shared_device.take_or_skip(t)
    if device==nil {return}
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    allocator:=mem.tracking_allocator(&tracker)
    r:=new(gpu.Renderer)
    defer free(r)
    defer gpu.renderer_destroy(r)
    settings:=gpu.DEFAULT_SETTINGS
    settings.taa=false
    if !testing.expect(t,gpu.renderer_init(r,{
        device=device,width=64,height=64,settings=settings,allocator=allocator,
    }),r.error) {return}
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{
        root=base.test_folder(t,"decal-gpu"),renderer=r,
    })) {return}
    defer host.assets_destroy(&assets)
    cube:=host.assets_shape(&assets,.Cube)
    if !testing.expect(t,cube!=nil) {return}

    normal_map,ok:=gpu.texture_add(r,{
        pixels={204,128,0,255},width=1,height=1,normal_map=true,name="decal test normal",
    })
    if !testing.expect(t,ok,r.error) {return}
    mask,masked:=gpu.texture_add(r,{
        pixels={255,255,255,128},width=1,height=1,name="decal test opacity",
    })
    if !testing.expect(t,masked,r.error) {return}
    box:=mm.Transform{scale={2,1,2},rotation=mm.TRANSFORM_IDENTITY.rotation}
    // Red over half of what is under it, with its normal map, roughness and
    // metallic; then blue over half of that, its color alone.
    given:=[2]Decal{
        {color={1,0,0,1},roughness=0.2,metallic=1,writes={.Color,.Normal,.Surface}},
        {color={0,0,1,0.5},writes={.Color}},
    }
    decals:=[2]render.Projected_Decal{
        decal_projected(given[0],box,render.texture_index(mask),render.texture_index(normal_map)),
        decal_projected(given[1],box,max(u32),max(u32)),
    }
    camera:=gpu.Camera{position={0,3,0},forward={0,-1,0},up={0,0,-1},height=4,
                       projection=.Orthographic,near=0.1,far=10}
    floor:=mm.transform_matrix({
        position={0,-0.5,0},rotation=mm.TRANSFORM_IDENTITY.rotation,scale={10,1,10},
    })
    r_material:=gpu.DEFAULT_MATERIAL
    r_material.roughness,r_material.metallic,r_material.base_color=0.8,0,{0,1,0}
    for custom_specular in ([2]bool{false,true}) {
        if custom_specular {r_material.specular_factor=0.5}
        gpu.materials_set(r,{r_material})
        gpu.scene_update(r,0,{
            {object_id=1,mesh=cube.handle,transform=floor,material=1,tint=1},
        },true)
        w,h:=int(r.targets.width),int(r.targets.height)
        albedo:=make([][4]f16,w*h,context.temp_allocator)
        normal:=make([][4]f16,w*h,context.temp_allocator)
        reflectance:=make([][4]f16,w*h,context.temp_allocator)
        for mode,i in ([3]gpu.Debug_View{.Albedo,.Normal,.Specular}) {
            render.frame_projected_decals(r,decals[:])
            if !testing.expect(t,gpu.renderer_frame(r,{camera=camera,inspection={mode=mode}}),r.error) {return}
            rhi.device_wait_idle(device)
            values:=([3][][4]f16{albedo,normal,reflectance})[i]
            if !testing.expect(t,rhi.texture_read(device,r.targets.display,mem.slice_data_cast([]u8,values)),rhi.device_error(device)) {return}
        }
        center,outside:=h/2*w+w/2,h/2*w+w*7/8
        n:=normal[center].xyz*2-1
        roughness:=f32(normal[center].w)
        testing.expectf(t,n.x>0.29 && n.y>0.9,"decal tilts the normal toward its U axis: %v",n)
        testing.expectf(t,abs(roughness-0.5)<0.01,
                        "roughness blends through half opacity: %f",roughness)
        testing.expectf(t,abs(f32(albedo[center].a)-0.5)<0.01,
                        "the lower decal gives half its metallic, the upper one none: %v",albedo[center])
        testing.expectf(t,albedo[center].b>albedo[center].r && albedo[center].b>albedo[center].g,
                        "the upper decal is blue: %v",albedo[center])
        testing.expectf(t,abs(f32(normal[outside].w)-0.8)<0.01 && albedo[outside].a==0,
                        "the floor outside the box keeps its material: %v %v",
                        normal[outside],albedo[outside])
        if custom_specular {
            testing.expectf(t,abs(f32(reflectance[center].a)-0.75)<0.01 &&
                            reflectance[center].b>reflectance[center].r,
                            "the decal's metallic and base color affect stored reflectance: %v",
                            reflectance[center])
        }
    }
    for _ in 0..<3 {
        render.frame_projected_decals(r,decals[:])
        if !testing.expect(t,gpu.renderer_frame(r,{camera=camera}),r.error) {return}
    }
    rhi.device_wait_idle(device)
    testing.expect(t,r.targets.normal==0 && r.targets.decals==0)
    before:=rhi.device_stats(device)
    allocations:=tracker.total_allocation_count
    {
        context.allocator=allocator
        render.frame_projected_decals(r,decals[:])
        testing.expect(t,gpu.renderer_frame(r,{camera=camera}),r.error)
    }
    testing.expect_value(t,tracker.total_allocation_count,allocations)
    testing.expect_value(t,rhi.device_stats(device),before)
}
