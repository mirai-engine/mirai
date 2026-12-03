package render

import "core:testing"
import "mirai:asset"
import "mirai:core"
import "mirai:host"
import gpu "mirai:render"
import "mirai:rhi"
import "mirai:std/base"
import mm "mirai:std/math"

// The values entities give their materials by name are held by their
// instances: each one shows its own, no row of the material table is made for
// them, and another value is given in place, without making the instance
// again: also one that chooses the passes that draw the surface.
@(test)
values_of_an_entity_show_from_its_instance_without_a_row_of_their_own :: proc(t:^testing.T) {
    settings:=gpu.DEFAULT_SETTINGS
    settings.gi_enabled,settings.taa=false,false
    app,error,_:=host.app_create({gpu=true,gpu_validation=true,assets_root="assets",window_desc={size={160,120}},threads=1,render_settings=settings})
    if !testing.expect_value(t,error,host.App_Error.None) || app==nil {return}
    defer host.app_destroy(app)
    w:Render_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    sync:Render_Sync;defer sync_free(&sync)
    w.view.position,w.view.rotation,w.view.size={0,0,5},1,{160,120}
    COUNT :: 64
    entities:[COUNT]core.Entity
    for &e,i in entities {
        e=core.create(&w.entities)
        pose:=mm.TRANSFORM_IDENTITY
        // Two cubes before the camera, the others behind it.
        pose.position=i<2?[3]f32{f32(i)*2-1,0,0}:{f32(i%8)*2-8,f32(i/8)*2-8,20}
        core.add(&w.worlds,e,core.World_Transform{pose,pose})
        core.add(&w.meshes,e,MESH_RENDERER_DEFAULT)
        values:=MATERIAL_VALUES_DEFAULT
        color:=i==0?[3]f32{1,0,0}:i==1?[3]f32{0,1,0}:[3]f32{f32(i)/COUNT,0.5,0.5}
        testing.expect(t,material_value(&values,"base_color",{color.r,color.g,color.b,0}) && material_value(&values,"emission",{color.r*3,color.g*3,color.b*3,0}) && material_value(&values,"roughness",f32(i+1)/COUNT))
        core.add(&w.values,e,values)
    }
    test_world_settle(&w)
    draw :: proc(sync:^Render_Sync,app:^host.App,w:^Render_World) {
        host.app_camera_set(app,host.camera_from_view(w.view),w.view.cut,w.view.carried)
        host.app_frame_begin(app)
        world_sync(w,sync,app)
        host.app_frame_end(app)
    }
    // Pixels where red, green or blue is the strongest channel by half.
    count :: proc(t:^testing.T,app:^host.App) -> (found:[3]int) {
        pixels,_,_,captured:=host.app_capture_pixels(app)
        defer delete(pixels)
        if !testing.expect(t,captured) {return}
        for at in 0..<len(pixels)/4 {
            c:=pixels[at*4:][:3]
            for channel in 0..<3 {
                a,b:=int(c[(channel+1)%3]),int(c[(channel+2)%3])
                if int(c[channel])>20 && 2*int(c[channel])>3*max(a,b) {found[channel]+=1}
            }
        }
        return
    }
    rows:=len(app.assets.material_descs)
    draw(&sync,app,&w)
    testing.expect_value(t,len(app.assets.material_descs),rows)
    testing.expect_value(t,app.assets.stats.derived,0)
    shown:=count(t,app)
    testing.expectf(t,shown.r>100 && shown.g>100 && shown.b==0,"each cube shows the color and the light its instance holds: %v",shown)

    // A frame where nothing changes gives the renderer nothing again.
    draw(&sync,app,&w)
    testing.expect(t,len(sync.made)==0 && len(sync.tinted)==0)
    // Then only a value of an entity: given in place, the instance is not made again and no row is.
    testing.expect(t,material_value(core.edit(&w.values,entities[0]),"base_color",{0,0,1,0}) && material_value(core.edit(&w.values,entities[0]),"emission",{0,0,3,0}))
    draw(&sync,app,&w)
    testing.expect(t,len(sync.made)==0 && len(sync.tinted)==1)
    testing.expect(t,len(app.assets.material_descs)==rows && app.assets.stats.derived==0)
    shown=count(t,app)
    testing.expectf(t,shown.r==0 && shown.g>100 && shown.b>100,"the value given in place shows: %v",shown)

    // A layer and unlit are given in place too.
    testing.expect(t,material_value(core.edit(&w.values,entities[1]),"unlit",1) && material_value(core.edit(&w.values,entities[1]),"coat",1))
    draw(&sync,app,&w)
    testing.expect(t,len(sync.made)==0 && len(sync.tinted)==1 && app.assets.stats.derived==0)
    shown=count(t,app)
    testing.expectf(t,shown.g>100 && shown.b>100,"%v",shown)

    // A value that chooses the passes that draw the surface is given in place too: masked, with no opacity, nothing of it is drawn.
    testing.expect(t,material_value(core.edit(&w.values,entities[1]),"alpha_mode",f32(asset.Alpha_Mode.Mask)) && material_value(core.edit(&w.values,entities[1]),"opacity",0))
    draw(&sync,app,&w)
    testing.expect(t,len(sync.made)==0 && len(sync.tinted)==1 && app.assets.stats.derived==0)
    shown=count(t,app)
    testing.expectf(t,shown.g==0 && shown.b>100,"the mask its instance holds hides it: %v",shown)
    testing.expect(t,material_value(core.edit(&w.values,entities[1]),"opacity",1))
    draw(&sync,app,&w)
    testing.expect(t,len(sync.made)==0 && app.assets.stats.derived==0)
    shown=count(t,app)
    testing.expectf(t,shown.g>100 && shown.b>100,"%v",shown)

    // Without its values an entity shows its material again.
    core.remove(&w.values,entities[0]);test_world_settle(&w)
    draw(&sync,app,&w)
    shown=count(t,app)
    testing.expectf(t,shown.b==0 && shown.g>100,"%v",shown)
    testing.expect_value(t,rhi.device_validation_errors(app.device),0)
}

// A batch of a mesh made at run time, of the default material with values by
// name over it, draws as an entity with them would: masked by a texture made
// at run time, with its light. Its instances hold no values, so its row takes
// them: without it the batch is opaque and its cut half shows.
@(test)
a_batch_of_a_mesh_made_at_run_time_takes_its_values_whole :: proc(t:^testing.T) {
    settings:=gpu.DEFAULT_SETTINGS
    settings.gi_enabled,settings.taa=false,false
    app,error,_:=host.app_create({gpu=true,gpu_validation=true,assets_root="assets",window_desc={size={160,120}},threads=1,render_settings=settings})
    if !testing.expect_value(t,error,host.App_Error.None) || app==nil {return}
    defer host.app_destroy(app)
    w:Render_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    sync:Render_Sync;defer sync_free(&sync)
    w.view.position,w.view.rotation,w.view.size={0,0,5},1,{160,120}
    // A square facing the camera, wound both ways, u growing with x; its mask covers the half of u below 0.5.
    positions:=[4][3]f32{{-1,-1,0},{1,-1,0},{1,1,0},{-1,1,0}}
    normals:=[4][3]f32{{0,0,1},{0,0,1},{0,0,1},{0,0,1}}
    uvs:=[4][2]f32{{0,1},{1,1},{1,0},{0,0}}
    indices:=[12]u32{0,1,2,0,2,3,0,2,1,0,3,2}
    mesh,made:=host.assets_mesh_generate(app.assets,{positions=positions[:],normals=normals[:],uvs=uvs[:],indices=indices[:]},options={label="square"})
    if !testing.expect(t,made) {return}
    texels:[4*4*4]u8
    for i in 0..<16 {texels[i*4+3]=255 if i%4<2 else 0}
    mask,masked:=host.assets_texture_generate(app.assets,texels[:],4,4,srgb=false,name="half")
    if !testing.expect(t,masked) {return}
    values:=MATERIAL_VALUES_DEFAULT
    testing.expect(t,material_value(&values,"alpha_mode",f32(asset.Alpha_Mode.Mask)) && material_value(&values,"base_color",{0,0,0,0}) && material_value(&values,"emission",{0,3,0,0}))
    testing.expect(t,material_texture(&values,base.name_hash("maps.mask"),0,mask))
    static:=MESH_RENDERER_DEFAULT
    static.mesh=mesh
    desc,ready:=batch_desc(app.assets,static,values)
    if !testing.expect(t,ready) {return}
    row:=host.assets_material_values(app.assets,u32(desc.material))
    testing.expectf(t,row.alpha_mode==.Mask && row.textures[.Mask]!=0 && row.emission=={0,3,0},"the row of the batch takes the values: %v %v %v",row.alpha_mode,row.textures[.Mask],row.emission)
    desc.flags={.Casts_Shadow,.Ray_Visible}
    batch,problem:=batch_set(app.renderer,{},0,desc,{batch_instance({0,0,0},1,{1,1,1})})
    if !testing.expectf(t,problem=="","%s",problem) {return}
    defer batch_remove(app.renderer,batch)
    for _ in 0..<3 {
        host.app_camera_set(app,host.camera_from_view(w.view),w.view.cut,w.view.carried)
        host.app_frame_begin(app)
        world_sync(&w,&sync,app)
        host.app_frame_end(app)
    }
    pixels,width,_,captured:=host.app_capture_pixels(app)
    defer delete(pixels)
    if !testing.expect(t,captured) {return}
    sides:[2]int
    for at in 0..<len(pixels)/4 {
        c:=pixels[at*4:][:3]
        if int(c[1])>40 && int(c[1])>2*max(int(c[0]),int(c[2])) {sides[int(at%width>=width/2)]+=1}
    }
    testing.expectf(t,sides[0]>300 && sides[1]==0,"the covered half shows and the cut one does not: %v",sides)
    testing.expect_value(t,rhi.device_validation_errors(app.device),0)
}
