package host

import "core:fmt"
import "core:mem"
import "core:os"
import "core:testing"
import "core:time"
import "mirai:asset"
import "mirai:render"
import "mirai:rhi"
import "mirai:rhi/shared_device"
import "mirai:std/base"
import mm "mirai:std/math"

@(test)
loaded_textures_take_the_limits_the_renderer_changes_to :: proc(t:^testing.T) {
    device:=shared_device.take_or_skip(t,hardware_rt=false)
    if device==nil {return}
    r:=new(render.Renderer);defer free(r)
    if !render.renderer_init(r,{device=device,width=64,height=64}) {testing.expect(t,false,r.error);return}
    defer render.renderer_destroy(r)

    root:=base.test_folder(t,"host-textures")
    if root=="" {return}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    SIZE :: 512
    mips:=make([dynamic][]u8,context.temp_allocator)
    for side:=SIZE;;side/=2 {
        level:=make([]u8,side*side*4,context.temp_allocator)
        for &value in level {value=200}
        append(&mips,level)
        if side==1 {break}
    }
    id:=base.Asset_Id{7,7}
    testing.expect_value(t,asset.texture_save(fmt.tprintf("%s/stone.tex",root),&types,{id=id,width=SIZE,height=SIZE,format=.RGBA8,flags={.Srgb},mips=mips[:]}),asset.Error.None)
    a:Assets
    if !testing.expect(t,assets_init(&a,{root=root,capacity=8,renderer=r})) {return}
    defer assets_destroy(&a)

    width :: proc(r:^render.Renderer,texture:^Assets_Texture) -> u32 {
        return rhi.texture_desc(r.device,r.textures.textures[texture.handle-1]).width
    }
    texture:=assets_texture(&a,id)
    if !testing.expect(t,texture!=nil && !texture.failed && texture.handle!=0) {return}
    testing.expect_value(t,width(r,texture),u32(SIZE))

    // The renderer alone does not reach what is loaded: the texture keeps its levels until it loads again.
    settings:=r.settings
    before:=r.settings
    settings.texture_max_size=128
    testing.expect(t,render.renderer_apply_settings(r,settings))
    testing.expect_value(t,width(r,texture),u32(SIZE))
    structure:=a.structure
    assets_textures_reload(&a,before)
    testing.expect(t,!texture.failed && texture.handle!=0)
    testing.expect_value(t,width(r,texture),u32(128))
    testing.expect(t,a.structure!=structure,"whoever holds the old handle extracts the scene again")

    before=r.settings
    settings.texture_max_size=4096
    testing.expect(t,render.renderer_apply_settings(r,settings))
    assets_textures_reload(&a,before)
    testing.expect_value(t,width(r,texture),u32(SIZE))
    _,reduced:=render.texture_stored(r,texture.handle)
    testing.expect(t,!reduced,"the pool holds every level again")

    // A texture no larger than either size keeps what it holds.
    before=r.settings
    settings.texture_max_size=8192
    testing.expect(t,render.renderer_apply_settings(r,settings))
    handle,structure_now:=texture.handle,a.structure
    assets_textures_reload(&a,before)
    testing.expect(t,texture.handle==handle && a.structure==structure_now,"what the change does not reach is not loaded again")
    testing.expectf(t,rhi.device_validation_errors(device)==0,"validation: %s",rhi.device_validation_message(device))
}

// A texture an instance shows holds the levels the frames sample: far away,
// those of side render.TEXTURE_TAIL; near, fresh ones read from its file.
// Its handle stays, and the materials that name it with it.
@(test)
a_texture_holds_the_levels_the_frames_sample :: proc(t:^testing.T) {
    device:=shared_device.take_or_skip(t,hardware_rt=false)
    if device==nil {return}
    r:=new(render.Renderer)
    defer free(r)
    if !render.renderer_init(r,{device=device,width=64,height=64}) {testing.expect(t,false,r.error);return}
    defer render.renderer_destroy(r)

    root:=base.test_folder(t,"host-residency")
    if root=="" {return}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    SIZE :: 512
    mips:=make([dynamic][]u8,context.temp_allocator)
    for side:=SIZE;;side/=2 {
        level:=make([]u8,asset.texture_level_size(.BC7,side,side),context.temp_allocator)
        // BC7 mode 6 with constant endpoints and varying indices so planar Fields compresses smaller.
        block:=[16]u8{192,255,31,0,0,0,254,255,1,0,0,0,0,0,0,0}
        state:=u64(side)+1
        for at:=0;at<len(level);at+=len(block) {
            copy(level[at:],block[:])
            for k in 8..<16 {state=state*6364136223846793005+1; level[at+k]=u8(state>>56)}
            level[at+8]&=~u8(1)
        }
        append(&mips,level)
        if side==1 {break}
    }
    id:=base.Asset_Id{9,9}
    doc:asset.Document
    if !testing.expect_value(t,asset.texture_document(&doc,&types,
        {id=id,width=SIZE,height=SIZE,format=.BC7,flags={.Srgb},mips=mips[:]}),
        asset.Error.None) {return}
    defer asset.document_destroy(&doc)
    bytes,encoded:=asset.document_bytes(&doc,context.temp_allocator)
    if !testing.expect_value(t,encoded,asset.Error.None) {return}
    if !testing.expect(t,os.write_entire_file(fmt.tprintf("%s/stone.tex",root),bytes)==nil) {return}
    a:Assets
    if !testing.expect(t,assets_init(&a,{root=root,capacity=8,renderer=r})) {return}
    defer assets_destroy(&a)
    width :: proc(r:^render.Renderer,texture:^Assets_Texture) -> u32 {
        return rhi.texture_desc(r.device,r.textures.textures[texture.handle-1]).width
    }
    if render.texture_limits(r).blocks {
        tail:Assets_Prepared
        found:bool
        tail.source,found=assets_source(&a,id,context.allocator)
        if !testing.expect(t,found) {return}
        defer assets_prepared_free(&tail)
        assets_prepare(&tail,assets_limits(&a,tail=true),&types)
        data:=tail.levels.data
        if !testing.expect(t,tail.ok && .Fields in tail.texture.flags && !data.fields) {return}
        testing.expect_value(t,data.width,render.TEXTURE_TAIL)
        for level,i in data.levels {
            testing.expect_value(t,mem.compare(level,mips[data.level+i]),0)
        }
        small,ok:=render.texture_add_data(r,data,"tail")
        if !testing.expect(t,ok,r.error) {return}
        got:=make([]u8,len(data.levels[0]),context.temp_allocator)
        testing.expect(t,rhi.texture_read(device,r.textures.textures[small-1],got),rhi.device_error(device))
        testing.expect_value(t,mem.compare(got,mips[data.level]),0)
        testing.expect(t,render.texture_remove(r,small))
    }
    texture:=assets_texture(&a,id)
    if !testing.expect(t,texture!=nil && !texture.failed && texture.handle!=0) {return}
    handle:=texture.handle
    testing.expect_value(t,width(r,texture),u32(SIZE))

    material:=render.DEFAULT_MATERIAL
    material.textures[.Base_Color]=handle
    render.materials_set(r,{material})
    corners:=[4]render.Vec3{{-0.5,0,-0.5},{0.5,0,-0.5},{0.5,0,0.5},{-0.5,0,0.5}}
    vertices:[4]render.Mesh_Vertex
    for c,i in corners {vertices[i]={position=c,normal={0,1,0},tangent={1,0,0,1},uv={c.x+0.5,c.z+0.5},color={1,1,1},material=1}}
    indices:=[6]u32{0,2,1,0,3,2}
    quad,added:=render.mesh_add(r,vertices[:],indices[:])
    if !testing.expect(t,added) {return}
    render.scene_set_environment(r,{},{})
    render.scene_update(r,0,{{object_id=1,mesh=quad,transform=render.Mat4(1),tint={1,1,1}}},true)

    // What the streamer of the application does between frames, at once,
    // over the frames the feedback of a view takes to come back.
    settle :: proc(t:^testing.T,a:^Assets,r:^render.Renderer,types:^asset.Types,id:base.Asset_Id,camera:render.Camera,loc:=#caller_location) {
        for _ in 0..<16 {
            testing.expect(t,render.renderer_frame(r,{camera=camera}),r.error,loc=loc)
            if render.textures_update(r)==0 {return}
            requests:[1]render.Texture_Request
            if render.texture_requests(r,requests[:],nil)!=1 {continue}
            prepared:=Assets_Prepared{level=requests[0].level}
            found:bool
            prepared.source,found=assets_source(a,id,context.allocator)
            if !testing.expect(t,found,loc=loc) {return}
            assets_prepare(&prepared,assets_limits(a),types,held=requests[0].held)
            defer assets_prepared_free(&prepared)
            testing.expect_value(t,render.texture_levels_queue(r,requests[0],prepared.levels.data),render.Texture_Levels_Result.Set,loc=loc)
            for render.texture_upload_pending(r,requests[0]) {testing.expect(t,render.renderer_frame(r,{camera=camera}),r.error,loc=loc)}
        }
        testing.fail_now(t,"the levels did not settle",loc=loc)
    }
    // A view of 64 pixels samples every level only a few centimetres away.
    look :: proc(height:f32) -> render.Camera {
        return {position={0,height,0},forward={0,-1,0},up={0,0,-1},fov_y=60,near=0.05,exposure=render.UNIT_EXPOSURE}
    }
    settle(t,&a,r,&types,id,look(10))
    testing.expect_value(t,width(r,texture),u32(render.TEXTURE_TAIL))
    testing.expect(t,texture.handle==handle,"the handle stays")
    settle(t,&a,r,&types,id,look(0.06))
    testing.expect_value(t,width(r,texture),u32(SIZE))
    testing.expect_value(t,render.textures_update(r),0)

    // Fewer levels, once a window of frames sampled it coarser, the renderer
    // copies from those it holds: nothing is read.
    requests:[1]render.Texture_Request
    for frames:=0;frames<2*render.TEXTURE_FEEDBACK_FRAMES && width(r,texture)!=u32(render.TEXTURE_TAIL);frames+=1 {
        testing.expect(t,render.renderer_frame(r,{camera=look(10)}),r.error)
        render.textures_update(r)
        testing.expect_value(t,render.texture_requests(r,requests[:],nil),0)
    }
    testing.expect_value(t,width(r,texture),u32(render.TEXTURE_TAIL))
    testing.expect(t,texture.handle==handle,"the handle stays")

    // Queued, the levels it lacks go with the frames that follow, and the
    // texture takes them once they went.
    for frames:=0;frames<16;frames+=1 {
        testing.expect(t,render.renderer_frame(r,{camera=look(0.06)}),r.error)
        if render.textures_update(r)>0 && render.texture_requests(r,requests[:],nil)==1 {break}
    }
    if !testing.expect(t,requests[0].handle==handle) {return}
    prepared:=Assets_Prepared{level=requests[0].level}
    found:bool
    prepared.source,found=assets_source(&a,id,context.allocator)
    if !testing.expect(t,found) {return}
    assets_prepare(&prepared,assets_limits(&a),&types,held=requests[0].held)
    defer assets_prepared_free(&prepared)
    testing.expect_value(t,len(prepared.levels.data.levels),requests[0].held-requests[0].level)
    testing.expect_value(t,prepared.levels.data.fields,render.texture_limits(r).blocks)
    testing.expect_value(t,render.texture_levels_queue(r,requests[0],prepared.levels.data),render.Texture_Levels_Result.Set)
    testing.expect_value(t,render.texture_levels_queue(r,requests[0],prepared.levels.data),render.Texture_Levels_Result.Busy)
    testing.expect(t,render.texture_upload_pending(r,requests[0]) && width(r,texture)==u32(render.TEXTURE_TAIL),"the levels have not gone yet")
    for frames:=0;frames<8 && render.texture_upload_pending(r,requests[0]);frames+=1 {testing.expect(t,render.renderer_frame(r,{camera=look(0.06)}),r.error)}
    testing.expect(t,!render.texture_upload_pending(r,requests[0]),"they went")
    testing.expect_value(t,render.texture_levels_queue(r,requests[0],prepared.levels.data),
        render.Texture_Levels_Result.Stale)
    testing.expect_value(t,width(r,texture),u32(SIZE))
    testing.expect(t,render.renderer_frame(r,{camera=look(0.06)}),r.error)
    testing.expectf(t,rhi.device_validation_errors(device)==0,"validation: %s",rhi.device_validation_message(device))
}

// A load that takes a texture larger than the bytes of a frame over frames
// gives the renderer its levels of side render.TEXTURE_TAIL at once, which it
// samples until the others went with the frames that follow; then the
// texture has them all, with the same handle.
@(test)
a_texture_a_load_takes_over_frames_shows_its_small_levels_until_the_rest_went :: proc(t:^testing.T) {
    device:=shared_device.take_or_skip(t,hardware_rt=false)
    if device==nil {return}
    r:=new(render.Renderer)
    defer free(r)
    if !render.renderer_init(r,{device=device,width=64,height=64}) {testing.expect(t,false,r.error);return}
    defer render.renderer_destroy(r)

    root:=base.test_folder(t,"host-over-frames")
    if root=="" {return}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    SIZE :: 2048
    mips:=make([dynamic][]u8,context.temp_allocator)
    for side:=SIZE;;side/=2 {
        level:=make([]u8,side*side*4,context.temp_allocator)
        for &value in level {value=120}
        append(&mips,level)
        if side==1 {break}
    }
    id:=base.Asset_Id{11,11}
    testing.expect_value(t,asset.texture_save(fmt.tprintf("%s/wall.tex",root),&types,{id=id,width=SIZE,height=SIZE,format=.RGBA8,flags={.Srgb},mips=mips[:]}),asset.Error.None)
    a:Assets
    if !testing.expect(t,assets_init(&a,{root=root,capacity=8,renderer=r})) {return}
    defer assets_destroy(&a)
    width :: proc(r:^render.Renderer,texture:^Assets_Texture) -> u32 {
        return rhi.texture_desc(r.device,r.textures.textures[texture.handle-1]).width
    }
    prepared:Assets_Prepared
    found:bool
    prepared.source,found=assets_source(&a,id,context.allocator)
    if !testing.expect(t,found) {return}
    assets_prepare(&prepared,assets_limits(&a),&types)
    defer assets_prepared_free(&prepared)
    if !testing.expect(t,assets_prepared_split(&prepared)) {return}
    if !testing.expect_value(t,assets_take(&a,&prepared,over_frames=true),Assets_Take.Uploading) {return}
    texture:=assets_texture(&a,id)
    if !testing.expect(t,texture!=nil && !texture.failed && texture.handle==prepared.upload.handle) {return}
    handle:=texture.handle
    testing.expect_value(t,width(r,texture),u32(render.TEXTURE_TAIL))
    camera:=render.Camera{position={0,1000,0},forward={0,-1,0},up={0,0,-1},fov_y=60,near=0.05,exposure=render.UNIT_EXPOSURE}
    frames:=0
    for ;frames<16 && render.texture_upload_pending(r,prepared.upload);frames+=1 {
        testing.expect_value(t,width(r,texture),u32(render.TEXTURE_TAIL))
        testing.expect(t,render.renderer_frame(r,{camera=camera}),r.error)
    }
    testing.expect(t,frames>1 && !render.texture_upload_pending(r,prepared.upload),"over frames, and they went")
    testing.expect(t,render.renderer_frame(r,{camera=camera}),r.error)
    testing.expect(t,texture.handle==handle,"the handle stays")
    testing.expect_value(t,width(r,texture),u32(SIZE))
    testing.expectf(t,rhi.device_validation_errors(device)==0,"validation: %s",rhi.device_validation_message(device))
}

// The words of the vertex block (its first vertex_words) and of the index
// block of a mesh the GPU holds are those of the pools of the CPU.
@(private="file")
pools_hold :: proc(device:^rhi.Device,r:^render.Renderer,m:render.Mesh_Record,vertex_words:u32) -> bool {
    s:=&r.scene
    if !rhi.device_wait_idle(device) {return false}
    vertices:=make([]u8,int(vertex_words)*4,context.temp_allocator)
    indices:=make([]u8,int(m.index_span)*4,context.temp_allocator)
    if !rhi.buffer_read(device,s.vertex_buffer,u64(m.vertex_word)*4,vertices) || !rhi.buffer_read(device,s.index_buffer,u64(m.index_word)*4,indices) {return false}
    return mem.compare(vertices,mem.slice_to_bytes(s.vertices[m.vertex_word:][:vertex_words]))==0 && mem.compare(indices,mem.slice_to_bytes(s.indices[m.index_word:][:m.index_span]))==0
}

// A load that takes a mesh larger than the bytes of a frame over frames gives
// the pools its geometry with the frames that follow: its instance is not
// drawn until all of it went, and then it is, with the pools of the GPU
// holding what those of the CPU hold. A skinned copy of it with a morph
// target, larger than what a frame uploads, goes the same way with its
// influences and targets: while it goes, the entity it replaces the mesh of
// is not drawn at all, outlined or met by rays, and then it shows posed.
@(test)
a_mesh_a_load_takes_over_frames_and_its_skinned_copy_are_drawn_once_all_of_them_went :: proc(t:^testing.T) {
    device:=shared_device.take_or_skip(t,hardware_rt=false)
    if device==nil {return}
    r:=new(render.Renderer)
    defer free(r)
    if !render.renderer_init(r,{device=device,width=64,height=64}) {testing.expect(t,false,r.error);return}
    defer render.renderer_destroy(r)

    root:=base.test_folder(t,"host-mesh-over-frames")
    if root=="" {return}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    COUNT :: LOAD_FRAME_BYTES/(size_of(asset.Vertex_Place)+size_of(asset.Vertex_Attributes))+1024
    vertices:=make([]asset.Vertex,COUNT)
    defer delete(vertices)
    indices:=make([]u32,COUNT-COUNT%3)
    defer delete(indices)
    // Small triangles in rows, three vertices each.
    for &v,i in vertices {
        corner:=i%3
        x:=f32(i/3%1000)*0.01+(0.008 if corner==1 else 0)
        y:=f32(i/3/1000)*0.01+(0.008 if corner==2 else 0)
        v={position={x,y,0},normal=mm.normal_pack({0,0,1})}
    }
    for &index,i in indices {index=u32(i)}
    id:=base.Asset_Id{12,12}
    testing.expect_value(t,mesh_save_test(fmt.tprintf("%s/sheet.mesh",root),&types,id,vertices,indices),asset.Error.None)
    a:Assets
    if !testing.expect(t,assets_init(&a,{root=root,capacity=8,renderer=r})) {return}
    defer assets_destroy(&a)
    prepared:Assets_Prepared
    found:bool
    prepared.source,found=assets_source(&a,id,context.allocator)
    if !testing.expect(t,found) {return}
    assets_prepare(&prepared,assets_limits(&a),&types)
    defer assets_prepared_free(&prepared)
    if !testing.expect(t,assets_prepared_split(&prepared)) {return}
    // A full queue leaves the source with the caller. Retry exactly once
    // after a slot is freed, and associate the wait with the resulting serial.
    small:asset.Mesh_Geometry
    if !testing.expect(t,asset.mesh_chains_make({vertices=vertices[:3]},indices[:3],false,&small,context.temp_allocator)) {return}
    slots:[render.GEOMETRY_UPLOADS]render.Mesh_Handle
    for &slot in slots {
        queued:bool
        slot,_,queued=render.mesh_add_over_frames(r,small,nil)
        if !testing.expect(t,queued) {return}
    }
    events:[16]render.Transfer_Event
    report:=render.Transfer_Report{events=events[:]}
    r.transfers=&report
    defer r.transfers=nil
    testing.expect_value(t,assets_take(&a,&prepared,over_frames=true),Assets_Take.Wait)
    testing.expect(t,prepared.opened && prepared.waiting!={} && !assets_loaded(&a,id))
    for slot in slots {testing.expect(t,render.mesh_remove(r,slot))}
    app:=App{allocator=context.allocator,assets=&a,renderer=r}
    defer app_assets_releases_stop(&app)
    if !testing.expect(t,app_assets_take(&app,&prepared,over_frames=true)) {return}
    if !testing.expect_value(t,len(app.asset_releases.uploading),1) {return}
    request:=app.asset_releases.uploading[0].mesh_upload
    r.transfers=nil
    admitted:=false
    cancelled:=0
    for event in events[:report.count] {
        if event.kind==.Mesh_Cancelled {cancelled+=1}
        if event.kind==.Queue_Admitted {admitted=event.serial==request.serial}
    }
    testing.expect(t,admitted && events[0].kind==.Queue_Full)
    testing.expect_value(t,cancelled,len(slots))
    testing.expect_value(t,report.deferred_bytes,u64(0))
    mesh:=assets_mesh(&a,id)
    if !testing.expect(t,mesh!=nil && !mesh.failed) {return}
    handle:=mesh.handle
    testing.expect(t,render.mesh_uploading(r,handle) && render.mesh_upload_pending(r,request))

    camera:=render.Camera{position={5,5,8},forward={0,0,-1},up={0,1,0},fov_y=60,near=0.05,exposure=render.UNIT_EXPOSURE}
    // The statistics of a frame come back MAX_FRAMES_IN_FLIGHT frames after it.
    settle :: proc(t:^testing.T,r:^render.Renderer,camera:render.Camera) {
        for _ in 0..=rhi.MAX_FRAMES_IN_FLIGHT {testing.expect(t,render.renderer_frame(r,{camera=camera}),r.error)}
    }
    instances:=[1]render.Instance_Desc{{object_id=1,mesh=handle,transform=1}}
    render.scene_set_environment(r,{},{})
    render.scene_update(r,0,instances[:],true)
    drawn :: proc(r:^render.Renderer) -> bool {return r.scene.instances[0].meta.w&render.INSTANCE_FLAG_HIDDEN==0}
    frames:=0
    for ;frames<64 && render.mesh_upload_pending(r,request);frames+=1 {
        testing.expect(t,!drawn(r),"not drawn before all of it went")
        testing.expect(t,render.renderer_frame(r,{camera=camera}),r.error)
        testing.expect(t,!drawn(r),"a split mesh waits until its final copy is retired")
        // A section with no texture reads must recover its slot before the next draw.
        app_textures_stream(&app)
        app_assets_releases_step(&app)
    }
    testing.expect(t,!app_assets_uploading(&app) && drawn(r))
    testing.expectf(t,frames>1 && !render.mesh_upload_pending(r,request),"over frames, and it went (%d frames)",frames)
    testing.expect(t,render.renderer_frame(r,{camera=camera}),r.error)
    testing.expect(t,drawn(r),"drawn at once once it went")
    settle(t,r,camera)
    testing.expect(t,r.stats.visible_instances>0,"the sheet is in view")
    record:=r.scene.meshes[handle]
    testing.expect(t,pools_hold(device,r,record,record.vertex_span),"the GPU holds its geometry")

    influences:=make([]render.Skin_Influence,record.vertex_count)
    defer delete(influences)
    ranges:=make([]render.Morph_Range,record.vertex_count)
    defer delete(ranges)
    deltas:=make([dynamic]render.Morph_Delta)
    defer delete(deltas)
    for &influence,i in influences {
        influence.joints[1]=1
        influence.weights[0]=255 if i%2==0 else 128
        influence.weights[1]=255-influence.weights[0]
        ranges[i].first=u32(len(deltas))
        if i%7==0 {
            append(&deltas,render.Morph_Delta{position={0,0,100},target=0})
            ranges[i].count=1
        }
    }
    mesh_count_before:=len(r.scene.meshes)
    pose,made:=render.skin_create(r,handle,influences,2,{ranges=ranges,deltas=deltas[:],count=1,step=0.001})
    if !testing.expect(t,made,r.error) {return}
    testing.expect_value(t,len(r.scene.meshes),mesh_count_before)
    entity:=[1]render.Instance_Desc{{object_id=1,mesh=handle,pose=pose,transform=1,highlight=1}}
    render.scene_set_environment(r,{},{})
    render.scene_update(r,0,entity[:],true)
    lifted:=mm.Mat4(1)
    lifted[1,3]=0.5
    testing.expect(t,render.skin_update(r,pose,{1,lifted},false,{0.5}))
    testing.expect(t,render.renderer_frame(r,{camera=camera}),r.error)
    testing.expect(t,r.scene.instances[0].meta.w&render.INSTANCE_FLAG_HIDDEN==0 && render.highlight_drawn(r.scene.instances[0].meta.w),"the posed instance draws over its shared source mesh, outlined")
    settle(t,r,camera)
    testing.expect(t,r.stats.visible_instances>0,"and the frame shows it")
    testing.expect(t,pools_hold(device,r,r.scene.meshes[handle],r.scene.meshes[handle].vertex_span),"the GPU holds the shared source mesh")
    testing.expect(t,render.pose_remove(r,pose))
    testing.expectf(t,rhi.device_validation_errors(device)==0,"validation: %s",rhi.device_validation_message(device))
}

// A cube in BC6H loads whole with its six faces, out of the table of 2D
// textures; a material that names it gets nothing, and an Unsupported error.
@(test)
a_cube_loads_whole_and_a_material_does_not_sample_it :: proc(t:^testing.T) {
    device:=shared_device.take_or_skip(t,hardware_rt=false)
    if device==nil {return}
    r:=new(render.Renderer);defer free(r)
    if !render.renderer_init(r,{device=device,width=64,height=64}) {testing.expect(t,false,r.error);return}
    defer render.renderer_destroy(r)

    root:=base.test_folder(t,"host-cube")
    if root=="" {return}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    SIZE :: 16
    mips:=make([dynamic][]u8,context.temp_allocator)
    for side:=SIZE;;side/=2 {
        level:=make([]u8,asset.texture_level_size(.BC6H,side,side)*6,context.temp_allocator)
        for at:=0;at<len(level);at+=16 {level[at]=0b00011} // mode 11
        append(&mips,level)
        if side==1 {break}
    }
    id:=base.Asset_Id{9,9}
    testing.expect_value(t,asset.texture_save(fmt.tprintf("%s/sky.tex",root),&types,{id=id,width=SIZE,height=SIZE,layers=6,format=.BC6H,flags={.Cube},mips=mips[:]}),asset.Error.None)
    a:Assets
    if !testing.expect(t,assets_init(&a,{root=root,capacity=8,renderer=r})) {return}
    defer assets_destroy(&a)
    texture:=assets_texture(&a,id)
    if !testing.expect(t,texture!=nil && !texture.failed && texture.handle!=0 && texture.layers==6) {return}
    desc:=rhi.texture_desc(r.device,r.textures.textures[texture.handle-1])
    testing.expect(t,desc.layers==6 && desc.cube && desc.width==SIZE && int(desc.mip_levels)==len(mips),"every level of every face")
    testing.expect(t,assets_texture_image(&a,id)==nil,"a material samples 2D images")
    unsupported:=false
    for e in a.errors {unsupported||=e.id==id && e.problem==.Unsupported}
    testing.expect(t,unsupported)
    testing.expectf(t,rhi.device_validation_errors(device)==0,"validation: %s",rhi.device_validation_message(device))
}

// A texture a material names arrives: the material loads without reading it,
// its row leaves it out, and once a job read its levels of side
// render.TEXTURE_TAIL and the assets took them, the row takes the texture.
// The material is settled once none arrives and its row went to the renderer.
// A mesh what draws an entity asks for arrives the same way. Asked for
// directly while it arrives, an asset loads whole in the call.
@(test)
textures_materials_name_and_meshes_drawn_arrive_from_jobs :: proc(t:^testing.T) {
    device:=shared_device.take_or_skip(t,hardware_rt=false)
    if device==nil {return}
    r:=new(render.Renderer);defer free(r)
    if !render.renderer_init(r,{device=device,width=64,height=64}) {testing.expect(t,false,r.error);return}
    defer render.renderer_destroy(r)

    root:=base.test_folder(t,"host-arrivals")
    if root=="" {return}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    SIZE :: 512
    mips:=make([dynamic][]u8,context.temp_allocator)
    for side:=SIZE;;side/=2 {
        level:=make([]u8,side*side*4,context.temp_allocator)
        for &value in level {value=200}
        append(&mips,level)
        if side==1 {break}
    }
    stone,bark,material:=base.Asset_Id{9,9},base.Asset_Id{8,8},base.Asset_Id{7,7}
    testing.expect_value(t,asset.texture_save(fmt.tprintf("%s/stone.tex",root),&types,{id=stone,width=SIZE,height=SIZE,format=.RGBA8,flags={.Srgb},mips=mips[:]}),asset.Error.None)
    testing.expect_value(t,asset.texture_save(fmt.tprintf("%s/bark.tex",root),&types,{id=bark,width=SIZE,height=SIZE,format=.RGBA8,flags={.Srgb},mips=mips[:]}),asset.Error.None)
    info:=asset.MATERIAL_DEFAULTS
    info.maps.base_color.texture=stone
    info.maps.normal.texture=bark
    testing.expect_value(t,asset.material_save(fmt.tprintf("%s/stone.mat",root),&types,{id=material,info=info}),asset.Error.None)
    a:Assets
    if !testing.expect(t,assets_init(&a,{root=root,capacity=8,renderer=r})) {return}
    defer assets_destroy(&a)
    a.arrive=true

    row:=assets_material_row(&a,material)
    testing.expect(t,row!=0 && assets_arriving(&a,stone) && assets_arriving(&a,bark),"the material loads, its textures arrive")
    testing.expect(t,!assets_loaded(&a,stone) && len(a.arrivals)==2)
    testing.expect_value(t,assets_material_values(&a,row).textures[.Base_Color],render.Texture_Handle(0))
    assets_commit(&a)
    testing.expect(t,!assets_material_settled(&a,material),"its textures arrive")

    // What a job of app_textures_stream reads, and the frame takes.
    prepared:Assets_Prepared
    found:bool
    prepared.source,found=assets_source(&a,stone,context.allocator)
    if !testing.expect(t,found) {return}
    assets_prepare(&prepared,assets_limits(&a,tail=true),&types)
    defer assets_prepared_free(&prepared)
    testing.expect_value(t,assets_take(&a,&prepared),Assets_Take.Taken)
    texture:=assets_texture(&a,stone)
    if !testing.expect(t,texture!=nil && !texture.failed && texture.handle!=0 && !assets_arriving(&a,stone)) {return}
    testing.expect_value(t,rhi.texture_desc(r.device,r.textures.textures[texture.handle-1]).width,u32(render.TEXTURE_TAIL))
    testing.expect(t,assets_arrivals_settle(&a),"the row that waited changes")
    testing.expect_value(t,assets_material_values(&a,row).textures[.Base_Color],texture.handle)
    testing.expect(t,assets_material(&a,material).waiting,"it still waits for the other")

    // Asked for directly, an arriving texture loads whole now.
    whole:=assets_texture(&a,bark)
    if !testing.expect(t,whole!=nil && whole.handle!=0 && !assets_arriving(&a,bark)) {return}
    testing.expect_value(t,rhi.texture_desc(r.device,r.textures.textures[whole.handle-1]).width,u32(SIZE))
    testing.expect(t,assets_arrivals_settle(&a))
    testing.expect_value(t,assets_material_values(&a,row).textures[.Normal],whole.handle)
    testing.expect(t,!assets_material(&a,material).waiting)
    testing.expect(t,!assets_material_settled(&a,material),"its row has not gone to the renderer")
    assets_commit(&a)
    testing.expect(t,assets_material_settled(&a,material))

    vertices:=[3]asset.Vertex{{position={0,0,0},normal=mm.normal_pack({0,1,0})},{position={1,0,0},normal=mm.normal_pack({0,1,0})},{position={0,0,1},normal=mm.normal_pack({0,1,0})}}
    rock,pebble:=base.Asset_Id{6,6},base.Asset_Id{5,5}
    testing.expect_value(t,mesh_save_test(fmt.tprintf("%s/rock.mesh",root),&types,rock,vertices[:],{0,2,1}),asset.Error.None)
    testing.expect_value(t,mesh_save_test(fmt.tprintf("%s/pebble.mesh",root),&types,pebble,vertices[:],{0,2,1}),asset.Error.None)
    testing.expect(t,assets_scan(&a))
    testing.expect(t,assets_mesh_shown(&a,rock)==nil && assets_arriving(&a,rock) && !assets_loaded(&a,rock),"a mesh drawn arrives")
    testing.expect(t,assets_mesh_shown(&a,pebble)==nil)
    testing.expect(t,assets_mesh_rigged(&a,rock),"whether an arriving mesh has a skin is for its file to say")
    shape:Assets_Prepared
    shape.source,found=assets_source(&a,rock,context.allocator)
    if !testing.expect(t,found) {return}
    assets_prepare(&shape,assets_limits(&a,tail=true),&types)
    defer assets_prepared_free(&shape)
    testing.expect_value(t,assets_take(&a,&shape,over_frames=true),Assets_Take.Uploading)
    testing.expect(t,render.renderer_commit_geometry(r) && !render.mesh_upload_pending(r,shape.mesh_upload))
    loaded:=assets_mesh_shown(&a,rock)
    testing.expect(t,loaded!=nil && loaded.handle!=ASSETS_MESH_NONE && !assets_arriving(&a,rock) && loaded.index_count==3)
    testing.expect(t,!assets_mesh_rigged(&a,rock),"arrived without a skin, its file needs no reading for one")
    direct:=assets_mesh(&a,pebble)
    testing.expect(t,direct!=nil && direct.handle!=ASSETS_MESH_NONE && !assets_arriving(&a,pebble),"asked for directly, it loads now")
    testing.expectf(t,rhi.device_validation_errors(device)==0,"validation: %s",rhi.device_validation_message(device))
}

// While a scene is not resident, a mesh larger than the bytes of a frame
// arrives with the frame it is taken in costing nothing, and what arrived
// after it goes in the same frame.
@(test)
a_large_arriving_mesh_lets_what_follows_it_arrive_in_its_frame :: proc(t:^testing.T) {
    device:=shared_device.take_or_skip(t,hardware_rt=false)
    if device==nil {return}
    r:=new(render.Renderer);defer free(r)
    if !render.renderer_init(r,{device=device,width=64,height=64}) {testing.expect(t,false,r.error);return}
    defer render.renderer_destroy(r)
    root:=base.test_folder(t,"host-arrivals-large")
    if root=="" {return}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    COUNT :: LOAD_FRAME_BYTES/(size_of(asset.Vertex_Place)+size_of(asset.Vertex_Attributes))+1024
    vertices:=make([]asset.Vertex,COUNT);defer delete(vertices)
    indices:=make([]u32,COUNT-COUNT%3);defer delete(indices)
    for &v,i in vertices {v={position={f32(i%1000),f32(i/1000),0},normal=mm.normal_pack({0,0,1})}}
    for &index,i in indices {index=u32(i)}
    big,stone,material:=base.Asset_Id{4,4},base.Asset_Id{3,3},base.Asset_Id{2,2}
    testing.expect_value(t,mesh_save_test(fmt.tprintf("%s/big.mesh",root),&types,big,vertices,indices),asset.Error.None)
    level:=make([]u8,64*64*4,context.temp_allocator)
    mips:=[1][]u8{level}
    testing.expect_value(t,asset.texture_save(fmt.tprintf("%s/stone.tex",root),&types,{id=stone,width=64,height=64,format=.RGBA8,flags={.Srgb},mips=mips[:]}),asset.Error.None)
    info:=asset.MATERIAL_DEFAULTS
    info.maps.base_color.texture=stone
    testing.expect_value(t,asset.material_save(fmt.tprintf("%s/stone.mat",root),&types,{id=material,info=info}),asset.Error.None)
    a:Assets
    if !testing.expect(t,assets_init(&a,{root=root,capacity=8,renderer=r})) {return}
    defer assets_destroy(&a)
    a.arrive=true
    app:=App{allocator=context.allocator,assets=&a,renderer=r}
    defer app_assets_releases_stop(&app)
    defer app_textures_stream_stop(&app)
    testing.expect(t,assets_mesh_shown(&a,big)==nil && assets_material_row(&a,material)!=0)
    testing.expect(t,assets_arriving(&a,big) && assets_arriving(&a,stone))
    // What the jobs of app_textures_stream read, in the order they arrive.
    st:=&app.texture_streaming
    for id,i in ([]base.Asset_Id{big,stone}) {
        read:=&st.arrivals[i]
        found:bool
        read.prepared.source,found=assets_source(&a,id,context.allocator)
        if !testing.expect(t,found) {return}
        assets_prepare(&read.prepared,assets_limits(&a,tail=true),&types)
        read.busy,read.ready=true,true
    }
    st.arrived=len(a.arrivals)
    testing.expect(t,st.arrivals[0].prepared.cost>LOAD_FRAME_BYTES)
    app.stats.frames=1
    app.load_profile.loading=true
    app_textures_stream(&app)
    testing.expect(t,!assets_arriving(&a,big),"the mesh goes over the frames that follow")
    testing.expect(t,!assets_arriving(&a,stone),"the texture after it arrives in the same frame")
    if !testing.expect_value(t,len(app.asset_releases.uploading),1) {return}
    request:=app.asset_releases.uploading[0].mesh_upload
    camera:=render.Camera{position={0,2,2},forward={0,0,-1},up={0,1,0},fov_y=60,near=0.1,far=200}
    if !testing.expect(t,render.renderer_frame(r,{camera=camera}),r.error) {return}
    app_assets_releases_step(&app)
    testing.expect(t,app_assets_uploading(&app) && render.mesh_upload_pending(r,request))
    testing.expect(t,render.mesh_remove(r,request.mesh))
    app_assets_releases_step(&app)
    testing.expect(t,!app_assets_uploading(&app) && !render.mesh_upload_pending(r,request))
    testing.expect(t,render.renderer_frame(r,{camera=camera}),r.error)

    // Two expired reads use a whole share each. A fresh arrival must not
    // keep the older mip read waiting by reusing the first slot every frame.
    st.next=0
    st.reads[0]={busy=true,ready=true,prepared={cost=LOAD_FRAME_BYTES}}
    for i in 0..<2 {
        app.stats.frames+=1
        st.arrivals[0]={busy=true,ready=true,prepared={cost=LOAD_FRAME_BYTES}}
        app_textures_stream(&app)
        testing.expect_value(t,st.reads[0].busy,i==0)
        testing.expect_value(t,st.arrivals[0].busy,i!=0)
    }
    testing.expectf(t,rhi.device_validation_errors(device)==0,"validation: %s",rhi.device_validation_message(device))
}

// A burst smaller than the host's admission allowance but larger than a GPU frame.
@(test)
prepared_arrivals_share_the_transfer_limit_with_levels :: proc(t:^testing.T) {
    device:=shared_device.take_or_skip(t)
    if device==nil {return}
    r:=new(render.Renderer);defer free(r)
    settings:=render.DEFAULT_SETTINGS
    settings.gi_enabled,settings.taa=false,false
    if !testing.expect(t,render.renderer_init(r,{device=device,width=64,height=64,settings=settings}),r.error) {return}
    defer render.renderer_destroy(r)
    root:=base.test_folder(t,"burst")
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    COUNT :: 32
    TRIANGLES :: 1440
    vertices:=make([]asset.Vertex,TRIANGLES*3,context.temp_allocator)
    indices:=make([]u32,len(vertices),context.temp_allocator)
    for &v,i in vertices {
        v={position={f32(i/3%40)+f32(int(i%3==1)),f32(i/120)+f32(int(i%3==2)),0},normal=mm.normal_pack({0,0,1})}
        indices[i]=u32(i)
    }
    g:asset.Mesh_Geometry
    if !testing.expect(t,asset.mesh_chains_make({vertices=vertices},indices,false,&g,context.temp_allocator)) {return}
    ids:[COUNT]base.Asset_Id
    for &id,i in ids {
        id={9,u64(i+1)}
        if !testing.expect_value(t,asset.mesh_save(fmt.tprintf("%s/%d.mesh",root,i),&types,{id=id,geometry=g}),asset.Error.None) {return}
    }
    camera:=render.Camera{position={20,18,50},forward={0,0,-1},up={0,1,0},fov_y=60,near=0.1,far=200}
    for mode in ([]render.Trace_Mode{.Auto,.Software,.Hardware}) {
        if mode==.Software && !render.SOFTWARE_TRACER || mode==.Hardware && !r.hardware_rt_verified {continue}
        render.meshes_clear(r)
        settings.trace_mode=mode
        if !testing.expect(t,render.renderer_apply_settings(r,settings),r.error) {return}
        testing.expect_value(t,r.hardware_rt,mode!=.Software && r.hardware_rt_verified)
        render.scene_set_environment(r,{direction={0,0,1},color=1,illuminance=3,enabled=true},
            {sky={0.1,0.3,0.7}})
        camera.exposure=render.UNIT_EXPOSURE
        draw:=render.Frame_Desc{camera=camera,camera_cut=true}
        if !testing.expect(t,render.renderer_frame(r,draw),r.error) {return}
        blank,_,_,blank_ok:=render.renderer_capture(r)
        defer delete(blank)
        ahead,made:=render.mesh_ahead_make(g,1,!r.hardware_rt,context.allocator)
        defer render.mesh_ahead_destroy(&ahead)
        if !testing.expect(t,made) {return}
        immediate:=render.Transfer_Report{events=make([]render.Transfer_Event,32,context.temp_allocator)}
        r.transfers=&immediate
        defer r.transfers=nil
        direct,added:=render.mesh_add_geometry(r,g,nil,&ahead)
        desc:=render.Instance_Desc{object_id=1,mesh=direct,transform=1,tint=1}
        if !testing.expect(t,blank_ok && added && render.scene_update(r,0,{desc}) &&
            render.renderer_frame(r,draw),r.error) {return}
        r.transfers=nil
        geometry,blas_inputs:u64
        for event in immediate.events[:immediate.count] {
            if event.kind==.Mesh {geometry+=event.bytes}
            if event.kind==.Inputs {blas_inputs+=event.bytes}
        }
        testing.expect(t,geometry>0 && immediate.deferred_bytes==0 && immediate.levels_bytes==0)
        testing.expect(t,(blas_inputs>0)==r.hardware_rt,"the native BLAS takes the inputs of its cut")
        testing.expect_value(t,immediate.geometry_bytes,geometry+blas_inputs+size_of(render.Gpu_Mesh))
        fmt.printfln("%v generated %d, BLAS inputs %d, charged 0",mode,geometry,blas_inputs)
        expected_image,_,_,ref_ok:=render.renderer_capture(r)
        defer delete(expected_image)
        if !testing.expect(t,ref_ok && mem.compare(expected_image,blank)!=0) {return}
        render.meshes_clear(r)
        a:=new(Assets);defer free(a)
        if !testing.expect(t,assets_init(a,{root=root,capacity=64,renderer=r})) {return}
        defer assets_destroy(a)
        a.arrive=true
        app:=new(App);defer free(app)
        app.allocator,app.assets,app.renderer=context.allocator,a,r
        defer app_assets_releases_stop(app)
        defer app_textures_stream_stop(app)
        app.load_profile.loading=true
        st:=&app.texture_streaming
        expected:u64
        for id,i in ids {
            if !testing.expect(t,assets_mesh_shown(a,id)==nil) {return}
            read:=&st.arrivals[i]
            found:bool
            read.prepared.source,found=assets_source(a,id,context.allocator)
            if !testing.expect(t,found) {return}
            assets_prepare(&read.prepared,assets_limits(a,tail=true),&types)
            if !testing.expect(t,read.prepared.ok && read.prepared.cost<render.UPLOAD_FRAME_BYTES) {return}
            expected+=u64(read.prepared.cost)
            read.busy,read.ready=true,true
        }
        st.arrived=len(a.arrivals)
        texture:=render.Texture_Data{format=.RGBA8_Unorm,width=1024,height=2048,
            source={1024,2048},levels=make([dynamic][]u8,context.temp_allocator)}
        for mip in 0..<6 {
            append(&texture.levels,make([]u8,(1024>>uint(mip))*(2048>>uint(mip))*4,context.temp_allocator))
        }
        handle,levels,result:=render.texture_add_over_frames(r,&texture,"burst")
        if !testing.expect_value(t,result,render.Texture_Levels_Result.Set) {return}
        defer render.texture_remove(r,handle)
        first,last,build_frames:=0,0,0
        ready,last_mesh,queued,admitted:=0,0,0,0
        peak,charged,inputs,rows:u64
        builds:=0
        first_ms:f64
        start:=time.tick_now()
        for frame in 1..=32 {
            events:[256]render.Transfer_Event
            report:=render.Transfer_Report{events=events[:]}
            r.transfers=&report
            defer r.transfers=nil
            app.stats.frames+=1
            app_textures_stream(app)
            if frame<=COUNT/render.GEOMETRY_UPLOADS {
                testing.expect_value(t,len(app.asset_releases.uploading),render.GEOMETRY_UPLOADS)
                for item in app.asset_releases.uploading {
                    testing.expect(t,item.opened && render.mesh_upload_pending(r,item.mesh_upload))
                }
            }
            if first==0 && assets_loaded(a,ids[0]) {
                desc.mesh=assets_mesh(a,ids[0]).handle
                if !testing.expect(t,render.scene_update(r,0,{desc})) {return}
            }
            draw.camera=camera
            if frame==3 {draw.camera.forward={0,0,1}}
            if !testing.expect(t,render.renderer_frame(r,draw),r.error) {return}
            app_assets_releases_step(app)
            image,_,_,read:=render.renderer_capture(r)
            defer delete(image)
            if first==0 && len(r.scene.instances)>0 && r.scene.hidden_count==0 {
                first,first_ms=frame,time.duration_milliseconds(time.tick_since(start))
            }
            match:=blank if first==0 || frame==3 else expected_image
            testing.expectf(t,read && mem.compare(image,match)==0,"%v frame %d, first %d",mode,frame,first)
            for e in report.events[:report.count] {
                if e.kind==.Inputs_Queued || e.kind==.Inputs {inputs+=e.bytes}
                if e.kind==.Mesh_Queued {queued+=1}
                if e.kind==.Queue_Admitted {admitted+=1}
                if e.kind==.Mesh_Ready {
                    testing.expect_value(t,e.frames,u64(0))
                    ready+=1
                    last_mesh=frame
                }
                testing.expect(t,e.kind!=.Mesh_Cancelled)
            }
            testing.expect(t,!app_assets_uploading(app))
            testing.expect(t,report.blases<=render.GEOMETRY_UPLOADS)
            testing.expect(t,report.deferred_bytes+report.levels_bytes<=render.UPLOAD_FRAME_BYTES)
            peak=max(peak,report.geometry_bytes+report.levels_bytes)
            charged+=report.deferred_bytes
            testing.expectf(t,app_assets_arriving(app)==0 || report.deferred_bytes>0,"%v frame %d left ready arrivals without a transfer",mode,frame)
            rows+=report.levels_bytes
            builds+=report.blases
            if report.blases>0 {build_frames+=1}
            testing.expect_value(t,report.lost,0)
            if app_assets_arriving(app)==0 && !app_assets_uploading(app) && !render.texture_upload_pending(r,levels) {
                last=frame
                break
            }
        }
        fmt.printfln("%v: %d meshes, %d expected, %d charged, %d levels, %d native inputs, %d peak, first %d last %d, %d builds over %d frames",
            mode,COUNT,expected,charged,rows,inputs,peak,first,last,builds,build_frames)
        fmt.printfln("first %.3f ms, all meshes frame %d, last %.3f ms with readback",first_ms,last_mesh,time.duration_milliseconds(time.tick_since(start)))
        testing.expect_value(t,queued,COUNT)
        testing.expect_value(t,admitted,COUNT-render.GEOMETRY_UPLOADS)
        testing.expect_value(t,ready,COUNT)
        testing.expect_value(t,first,1)
        testing.expect_value(t,last_mesh,COUNT/render.GEOMETRY_UPLOADS)
        testing.expect(t,last>=last_mesh && last<=6 && rows>0 && peak<=render.UPLOAD_FRAME_BYTES)
        testing.expect_value(t,charged,expected+COUNT*size_of(render.Gpu_Mesh))
        testing.expect(t,expected>render.UPLOAD_FRAME_BYTES)
        testing.expect_value(t,inputs,u64(COUNT*TRIANGLES*48) if r.hardware_rt else 0)
        testing.expect_value(t,builds,COUNT if r.hardware_rt else 0)
        testing.expect(t,!r.hardware_rt || build_frames>1)
        if !r.hardware_rt {continue}

        // All slots fail together. No read or upload may outlive the refusal.
        testing.expect_value(t,assets_collect(a),COUNT)
        r.scene.pool_bytes_max=4096
        defer r.scene.pool_bytes_max=0
        refused:=render.Transfer_Report{events=make([]render.Transfer_Event,128,context.temp_allocator)}
        r.transfers=&refused
        defer r.transfers=nil
        for id in ids[:render.GEOMETRY_UPLOADS] {
            item:Assets_Prepared
            found:bool
            item.source,found=assets_source(a,id,context.allocator)
            defer assets_prepared_free(&item)
            if !testing.expect(t,found) {return}
            assets_prepare(&item,assets_limits(a),&types)
            if !testing.expect(t,item.ok && app_assets_take(app,&item,over_frames=true)) {return}
        }
        testing.expect(t,!render.mesh_upload_room(r) && app_assets_uploading(app))
        desc.mesh=assets_mesh(a,ids[0]).handle
        if !testing.expect(t,render.scene_update(r,0,{desc})) {return}
        for _ in 0..<3 {
            testing.expect(t,render.renderer_frame(r,draw),r.error)
            app_assets_releases_step(app)
        }
        testing.expect(t,!app_assets_uploading(app) && render.mesh_upload_room(r))
        testing.expect_value(t,r.scene.refused.blases,render.GEOMETRY_UPLOADS)
        testing.expect(t,render.mesh_uploading(r,desc.mesh) && r.scene.hidden_count==1)
        hidden,_,_,captured:=render.renderer_capture(r)
        defer delete(hidden)
        testing.expect(t,captured && mem.compare(hidden,blank)==0)
        cancelled:=0
        for e in refused.events[:refused.count] {
            if e.kind==.Mesh_Cancelled {cancelled+=1}
            testing.expect(t,e.kind!=.Mesh_Ready)
        }
        testing.expect_value(t,cancelled,render.GEOMETRY_UPLOADS)
        testing.expect_value(t,refused.lost,0)
    }
}
