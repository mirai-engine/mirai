package previews_editor

import "core:fmt"
import "core:math"
import "core:testing"
import "core:strings"
import "mirai:std/serial"
import "mirai:asset"
import "mirai:core"
import "mirai:editor"
import "mirai:editor/api"
import erender "mirai:engine/render"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"

@(test)
model_views_are_ordered_and_bounded :: proc(t:^testing.T) {
    p:=Model_Inspect_Params{size={512,512}}
    out:[16]Model_Pose
    poses:=model_poses(&p,&out)
    testing.expect_value(t,len(poses),4)
    for name,i in ([]string{"front","three_quarter","right","back","left","top","head"}) {
        pose,ok:=camera_pose_for_view(name)
        testing.expect(t,ok && pose.zoom>=1)
        if i<4 {testing.expect_value(t,pose,poses[i])}
        if name=="left" {testing.expect_value(t,pose.orbit.x,-poses[2].orbit.x)}
        if name=="top" {testing.expect_value(t,pose.orbit.y,f32(math.PI/2))}
        if name=="head" {testing.expect(t,pose.zoom>1 && pose.pan.y>0)}
    }
    p.turntable=16
    strip:=model_poses(&p,&out)
    testing.expect_value(t,len(strip),16)
    for pose,i in strip {testing.expect_value(t,pose.orbit.x,f32(i)*math.PI/8)}
    for n in ([]int{-1,17}) {p.turntable=n;testing.expect(t,model_poses(&p,&out)==nil)}
    p.turntable=0
    p.views={"unknown"}
    testing.expect(t,model_poses(&p,&out)==nil)
    p.views=nil
    for size in ([][2]int{{63,64},{64,1025},{-1,512}}) {p.size=size;testing.expect(t,model_poses(&p,&out)==nil)}
}

@(test)
model_diagnostics_preserve_uv_endpoints_and_sum_joint_weights :: proc(t:^testing.T) {
    testing.expect_value(t,compute_uv_colors({0,1}),mm.Vec3{0,1,0.15})
    testing.expect_value(t,compute_uv_colors({-0.25,2.5}),mm.Vec3{0.75,0.5,0.15})
    skin:=asset.Skin_Vertex{joints={1,2,1,0,0,0,0,0},weights={64,127,64,0,0,0,0,0}}
    testing.expect_value(t,compute_bone_weight_colors(skin,3),mm.Vec3{0,0,1})
    testing.expect(t,compute_bone_weight_colors(skin,1).y>0.99)
    testing.expect_value(t,compute_bone_weight_colors({weights={0=255}},0),mm.Vec3{1,0,0})
}

@(test)
model_overlay_clips_edges_and_draws_only_the_box_when_requested :: proc(t:^testing.T) {
    pixels:[9*7*4]u8
    v:=[3]editor.Thumbnail_Vertex{{position={-3,0,0}},{position={3,0,0}},{position={0,1,0}}}
    build_wireframe_overlay(pixels[:],{9,7},1,v[:])
    for x in 0..<9 {testing.expect_value(t,pixels[4*(3*9+x)+3],u8(255))}
    testing.expect_value(t,pixels[4*4+3],u8(255))
    pixels={}
    bounds:=[2]mm.Vec3{{-1,-1,-1},{1,1,1}}
    build_wireframe_overlay(pixels[:],{9,7},1,v[:],&bounds)
    for y in 0..<7 {
        for x in 0..<9 {testing.expect_value(t,pixels[4*(9*y+x)+3]!=0,x==0 || x==8 || y==0 || y==6)}
    }
}

@(test)
model_inspection_reads_mesh_and_transformed_prefab_without_a_renderer :: proc(t:^testing.T) {
    root:=base.test_folder(t,"model-inspection")
    if root=="" {return}
    a:host.Assets
    if !testing.expect(t,host.assets_init(&a,{root=root,capacity=16})) {return}
    defer host.assets_destroy(&a)
    points:=[3]asset.Vertex{{},{position={2,0,0},uv={1,0}},{position={0,1,0},uv={0,1}}}
    indices:=[3]u32{0,1,2}
    slots:[1]asset.Material_Slot
    slots[0].id=1
    base.text_set(slots[0].label[:],"cloth")
    desc:=asset.Mesh_Desc{id={8,1},slots=slots[:]}
    if !testing.expect(t,asset.mesh_build({vertices=points[:]},indices[:],&desc.geometry,context.temp_allocator)) {return}
    if !testing.expect_value(t,asset.mesh_save(fmt.tprintf("%s/body.mesh",root),&a.types,desc),asset.Error.None) {return}
    scene:asset.Scene
    testing.expect_value(t,asset.scene_init(&scene,&a.types,{9,1},kind=asset.KIND_PREFAB),asset.Error.None)
    defer asset.scene_destroy(&scene)
    for i in 0..<2 {
        _,err:=asset.scene_entity_add(&scene,base.Entity_Id(i+1),base.Entity_Id(i),"Part")
        testing.expect_value(t,err,asset.Error.None)
        renderer:=erender.Mesh_Renderer{mesh=desc.id}
        place:=core.TRANSFORM_IDENTITY
        place.position={3,0,0}
        testing.expect_value(t,asset.scene_set(&scene,base.Entity_Id(i+1),"Mesh_Renderer",&renderer),asset.Error.None)
        testing.expect_value(t,asset.scene_set(&scene,base.Entity_Id(i+1),"Transform",&place),asset.Error.None)
    }
    testing.expect_value(t,asset.scene_save(&scene,fmt.tprintf("%s/body.prefab",root)),asset.Error.None)
    app:=new(host.App,context.temp_allocator)
    app.assets,app.allocator=&a,context.allocator
    session:=new(editor.Session,context.temp_allocator)
    session.app=app
    server:api.Server
    if !testing.expect_value(t,api.server_init(&server,{local=true,max_methods=2}),api.Init_Error.None) {return}
    defer api.server_destroy(&server)
    defaults:=Model_Inspect_Params{size={512,512}}
    registered:=api.method_register(&server,{
        name="model.inspect",params=type_info_of(Model_Inspect_Params),result=type_info_of(Model_Inspect_Result),
        defaults=&defaults,user=session,handler=proc(call:^api.Call) {model_inspect((^editor.Session)(call.user),call)},
    })
    if !testing.expectf(t,registered==.None,"%v %s",registered,server.schema.error) {return}
    method:=api.method_find(&server,"model.inspect")
    writer:serial.Writer
    serial.writer_init_fixed(&writer,make([]u8,8192,context.temp_allocator))
    problem,_:=api.method_execute(&server,method,`{"asset":"body.mesh"}`,&writer)
    testing.expectf(t,problem.code==0,"%v",problem)
    text:=string(serial.writer_bytes(&writer))
    for field in ([]string{"slots","bounds_min","bounds_max","dimensions_m","morph_names","out_path"}) {
        testing.expectf(t,strings.contains(text,field),"%s missing from %s",field,text)
    }
    for bad in ([]string{`{"asset":"body.mesh","channel":"weights:absent"}`,`{"asset":"body.mesh","channel":"bad"}`,`{"asset":"body.mesh","size":[0,64]}`}) {
        serial.writer_reset(&writer)
        base.arena_reset(&server.scratch)
        e,_:=api.method_execute(&server,method,bad,&writer)
        testing.expectf(t,e.code==api.INVALID_PARAMS,"%s: %v",bad,e)
    }
    for name,i in ([]string{"body.mesh","00000000000000090000000000000001"}) {
        p:=Model_Inspect_Params{asset=name,size={512,512}}
        r:Model_Inspect_Result
        call:=api.Call{method=method,params=&p,result=&r,allocator=context.temp_allocator}
        model_inspect(session,&call)
        if !testing.expectf(t,!call.failed,"%v",call.error) {continue}
        testing.expect_value(t,r.vertex_count,3*(i+1))
        testing.expect_value(t,r.triangle_count,i+1)
        testing.expect_value(t,r.slot_count,i+1)
        for slot in r.slots {testing.expect_value(t,slot,"cloth")}
        testing.expect(t,r.has_uvs && !r.has_skin && r.out_path=="")
        testing.expect_value(t,r.bounds_min,mm.Vec3{3*f32(i),0,0})
        testing.expect_value(t,r.dimensions_m,mm.Vec3{2+3*f32(i),1,0})
    }
}

@(test)
model_metadata_uses_only_the_finest_level_and_keeps_morph_names :: proc(t:^testing.T) {
    m:Model_Data
    m.morphs.allocator=context.temp_allocator
    testing.expect(t,!inspect_mesh_metadata(&m,{}))
    points:=[3]asset.Vertex{{},{position={1,0,0}},{position={0,1,0}}}
    geometry:asset.Mesh_Geometry
    if !testing.expect(t,asset.mesh_build({vertices=points[:]},[]u32{0,1,2},&geometry,context.temp_allocator)) {return}
    skin:[3]asset.Skin_Vertex
    skin[0].weights={0=128,1=127}
    skin[0].joints[1]=1
    skin[1].weights[0],skin[2].weights[0]=255,255
    joints:[2]asset.Rig_Joint
    targets:[1]asset.Morph_Target
    base.text_set(targets[0].name[:],"Smile")
    geometry.skin,geometry.morphs=skin[:],targets[:]
    geometry.levels=[]asset.Mesh_Level{geometry.levels[0],geometry.levels[0]}
    testing.expect(t,inspect_mesh_metadata(&m,{geometry=geometry,joints=joints[:]}))
    targets[0]={}
    r:=m.result
    testing.expect_value(t,r.vertex_count,3)
    testing.expect_value(t,r.triangle_count,1)
    testing.expect(t,r.has_skin && !r.has_uvs)
    testing.expect_value(t,r.max_influences,2)
    testing.expect_value(t,r.bone_count,2)
    if testing.expect_value(t,r.morph_count,1) {testing.expect_value(t,r.morph_names[0],"Smile")}
}
