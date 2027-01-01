package mirai_render

import "core:fmt"
import "core:math/linalg"
import "core:mem"
import "core:math"
import "core:testing"
import "core:time"
import "mirai:asset"
import "mirai:rhi"
import "mirai:rhi/shared_device"
import mm "mirai:std/math"

@(test)
gpu_skin_preview_reuses_compute_and_buffers_without_mutating_the_scene :: proc(t:^testing.T) {
    f:Fixture
    if !skin_fixture(t,&f,false) {return}
    defer fixture_destroy(&f)
    r,device:=f.renderer,f.device
    vertices,indices,given:=skin_test_geometry()
    given[0]={joints={0,0,0,0,0,0,0,1},weights={0,0,0,0,0,0,0,255}}
    g,origins,slot_words,built:=test_geometry(vertices[:],indices[:])
    if !testing.expect(t,built) {return}
    influences:=test_by_cluster(origins,given[:])
    // As a skinned mesh read from its file gives it, with no joints.
    g.flags+={.Skinned}
    source,created:=mesh_add_geometry(r,g,slot_words)
    if !testing.expect(t,created) {return}
    rest:=test_rest(r,source)
    main_skin,created_skin:=skin_create(r,source,influences,2)
    if !testing.expect(t,created_skin) {return}
    palette:=[2]Mat4{Mat4(1),Mat4(1)}
    testing.expect(t,skin_update(r,main_skin,palette[:]))
    scene_given(r,{{object_id=1,mesh=source,pose=main_skin,transform=Mat4(1),tint={1,1,1}}},nil,{},Environment{})
    camera:=Camera{position={0,3,5},forward={0,-2,-5},up={0,1,0},fov_y=50,near=0.1,far=100,exposure=UNIT_EXPOSURE}
    if !testing.expect(t,fixture_frame(&f, {camera=camera}),r.error) {return}
    p:=pose_get(&r.scene,main_skin)
    before,read_before:=test_posed(device,r,main_skin)
    testing.expect(t,read_before)
    preview:Skin_Preview_GPU
    defer skin_preview_destroy(device,&preview)
    if !testing.expect(t,skin_preview_init(r,&preview,g,influences,2)) {return}
    baseline:=rhi.device_stats(device)
    frame,mesh_count,view:=r.frame,len(r.scene.meshes),r.prev_view_proj
    state:=p^
    joints:=[2]Skin_Joint{r.scene.skin_joints.data[p.joint_first],r.scene.skin_joints.data[p.joint_first+1]}
    actual:=make([]Gpu_Posed_Vertex,len(rest),context.temp_allocator)
    palette[1]=mm.transform_matrix({position={0.3,0.5,-0.2},rotation=mm.quat_axis_angle({0,0,1},0.35),scale={1.1,0.7,1.3}})
    start:=time.tick_now()
    for sample in 0..<8 {
        palette[1][0,3]+=0.02
        if !testing.expect(t,skin_preview_sample(r,&preview,palette[:],actual),r.error) {return}
        for vertex,i in rest {
            expected:=skin_test_sample(vertex,influences[i],palette[:])
            testing.expect(t,linalg.length(actual[i].position-expected.position)<1e-5)
            testing.expect(t,linalg.length(mm.normal_unpack(actual[i].normal)-expected.normal)<0.0002)
        }
    }
    fmt.printfln("preview skin 4 vertices: %.3f ms/sample (8 blocking samples)",time.duration_milliseconds(time.tick_since(start))/8)
    testing.expect_value(t,r.frame,frame);testing.expect_value(t,len(r.scene.meshes),mesh_count);testing.expect_value(t,r.prev_view_proj,view)
    testing.expect_value(t,p.dirty,state.dirty);testing.expect_value(t,p.settle,state.settle)
    testing.expect_value(t,r.scene.skin_joints.data[p.joint_first],joints[0]);testing.expect_value(t,r.scene.skin_joints.data[p.joint_first+1],joints[1])
    after,read_after:=test_posed(device,r,main_skin)
    testing.expect(t,read_after)
    for v,i in after {testing.expect_value(t,v,before[i])}
    resources:=rhi.device_stats(device)
    testing.expect_value(t,resources.buffers,baseline.buffers);testing.expect_value(t,resources.accels,baseline.accels)
    palette[0][3,0]=1
    testing.expect(t,!skin_preview_sample(r,&preview,palette[:],actual))
    testing.expectf(t,rhi.device_validation_errors(device)==0,"validation: %s",rhi.device_validation_message(device))
}

@(private)
skin_fixture :: proc(t:^testing.T,f:^Fixture,hardware:bool,allocator:=context.allocator,programs:=false,loc:=#caller_location)->bool {
    settings:=DEFAULT_SETTINGS
    settings.gi_enabled,settings.taa=false,false
    // Images are compared pixel by pixel: every pixel traces its own rays,
    // to a sun with no size.
    settings.sun_radius=0
    settings.trace_mode=.Hardware if hardware else .Software
    return fixture_init(t,f,160,120,settings,desc={allocator=allocator},programs=programs,reference={.Lights},loc=loc)
}

@(private)
skin_test_grid :: proc(cells:int)->(vertices:[]Mesh_Vertex,indices:[]u32,influences:[]Skin_Influence) {
    vertices=make([]Mesh_Vertex,(cells+1)*(cells+1))
    influences=make([]Skin_Influence,len(vertices))
    indices=make([]u32,cells*cells*6)
    for &vertex,i in vertices {
        x,z:=f32(i%(cells+1))/f32(cells),f32(i/(cells+1))/f32(cells)
        vertex={position={(x-0.5)*2,0.5,(z-0.5)*2},normal={0,1,0},color={1,1,1}}
        influences[i]=test_two_joints(x)
    }
    for y in 0..<cells {for x in 0..<cells {
        first:=u32(y*(cells+1)+x)
        quad:=[6]u32{first,first+u32(cells)+1,first+1,first+1,first+u32(cells)+1,first+u32(cells)+2}
        copy(indices[(y*cells+x)*6:][:6],quad[:])
    }}
    return
}

@(test)
gpu_skin_refits_inner_nodes_after_a_large_deformation :: proc(t:^testing.T) {
    f:Fixture
    if !skin_fixture(t,&f,false) {return}
    defer fixture_destroy(&f)
    r,device:=f.renderer,f.device
    // Trees of different depths share the passes of the frame.
    cells:=[2]int{32,5}
    sources:[2]Mesh_Handle
    skins:[2]Pose_Handle
    descs:[2]Instance_Desc
    for count,i in cells {
        vertices,indices,influences:=skin_test_grid(count)
        defer delete(vertices);defer delete(indices);defer delete(influences)
        source,origins,_:=test_mesh_add(r,vertices,indices)
        sources[i]=source
        created:bool
        skins[i],created=skin_create(r,source,test_by_cluster(origins,influences),2)
        if !testing.expect(t,created,r.error) {return}
        palette:=[2]Mat4{Mat4(1),Mat4(1)}
        palette[0][0,3]=3;palette[1][0,3]=3;palette[1][1,3]=2+f32(i)
        testing.expect(t,skin_update(r,skins[i],palette[:],true))
        descs[i]={object_id=u64(i+1),mesh=source,pose=skins[i],transform=Mat4(1),tint={1,1,1}}
    }
    depths:[2]int
    for skin,i in skins {for level,depth in pose_get(&r.scene,skin).levels {if level.count>0 {depths[i]=depth}}}
    testing.expectf(t,depths[0]>depths[1],"depths %v",depths)
    scene_given(r,descs[:],nil,{},Environment{})
    testing.expect(t,fixture_frame(&f, {camera={position={3,5,6},forward={0,-4,-6},up={0,1,0},fov_y=50,near=0.1,far=100,exposure=UNIT_EXPOSURE}}),r.error)
    // Shown with no kind of their own, skinned meshes count as Skinned.
    rhi.device_wait_idle(device)
    testing.expect_value(t,renderer_stats_of_last_frame(r).tested_kinds[.Skinned].instances,u32(len(skins)))
    for skin,i in skins {
        nodes,triangles,read:=test_pose_tree(device,r,skin)
        testing.expect(t,read)
        for node,i in nodes {if node.count==0 && i!=BVH_UNUSED_NODE {
            left,right:=nodes[node.left_first],nodes[node.left_first+1]
            testing.expect_value(t,node.bounds_min,linalg.min(left.bounds_min,right.bounds_min))
            testing.expect_value(t,node.bounds_max,linalg.max(left.bounds_max,right.bounds_max))
        }}
        distance,primitive:=bvh_ray_triangles(nodes,triangles,{3.01,5,0.03},{0,-1,0},10)
        expected:=4.5-(2+f32(i))*0.505
        // Weights are 255ths: one step of them moves the lift of 2+i metres by (2+i)/255.
        testing.expectf(t,primitive>=0 && abs(distance-expected)<(2+f32(i))/255,"pose %d: hit %d at %f, expected %f",i,primitive,distance,expected)
    }
    testing.expectf(t,rhi.device_validation_errors(device)==0,"validation: %s",rhi.device_validation_message(device))
}

SKIN_BENCHMARK :: #config(SKIN_BENCHMARK,false)
@(test)
gpu_skin_benchmark_reports_skinning_and_refit_time :: proc(t:^testing.T) {
    shared_device.hold(t)
    when !SKIN_BENCHMARK {return} else {
        device,message:=rhi.device_create({app_name="mirai skin benchmark",allow_hardware_ray_tracing=true,upload_bytes_per_frame=16<<20})
        if !testing.expect(t,device!=nil,message) {return}
        defer rhi.device_destroy(device)
        r,alloc_error:=new(Renderer)
        if !testing.expect(t,alloc_error==nil) {return}
        defer free(r)
        settings:=DEFAULT_SETTINGS;settings.gi_enabled,settings.taa=false,false
        if !testing.expect(t,renderer_init(r,{device=device,width=640,height=360,settings=settings}),r.error) {return}
        defer renderer_destroy(r)
        // With GI off the sun alone can use shadow maps and skip all ray refits.
        fixture_reads(r,{.Ray_Scene})
        rhi.timestamps_want(device,true)
        vertices,indices,influences:=skin_test_grid(48)
        defer delete(vertices);defer delete(indices);defer delete(influences)
        source,origins,_:=test_mesh_add(r,vertices,indices)
        // A crowd around the eye: near ones in view, the others from 40 to
        // 300 metres, or hidden; and one alone in view.
        COUNT :: 64
        skins:[COUNT]Pose_Handle
        for &skin in skins {
            created:bool;skin,created=skin_create(r,source,test_by_cluster(origins,influences),2)
            if !testing.expect(t,created,r.error) {return}
        }
        Case :: struct {name:string,count,near:int,hidden:bool}
        cases:=[]Case{{"one in view",1,1,false},{"crowd, 60 far",COUNT,4,false},{"crowd, 60 hidden",COUNT,4,true}}
        sun:=Sun_Desc{direction={0.5,1,0.5},color={1,1,1},illuminance=1 * math.PI,enabled=true,indirect=1,scattering=1}
        camera:=Camera{position={0,6,10},forward={0,-6,-10},up={0,1,0},fov_y=50,near=0.1,far=1000,exposure=UNIT_EXPOSURE}
        for c in cases {
            instances:[COUNT]Instance_Desc
            for i in 0..<c.count {
                transform:=Mat4(1)
                if i<c.near {transform[0,3]=f32(i%2)*2.5-1.25;transform[2,3]=f32(i/2)*2.5} else {
                    angle,distance:=f32(i)*2.4,40+f32(i-c.near)*260/f32(COUNT-c.near)
                    transform[0,3]=distance*math.cos(angle);transform[2,3]=distance*math.sin(angle)
                }
                instances[i]={object_id=u64(i+1),mesh=source,pose=skins[i],transform=transform,tint={1,1,1},hidden=c.hidden && i>=c.near}
            }
            scene_given(r,instances[:c.count],nil,sun,{})
            for hardware in ([2]bool{false,true}) {
                settings.trace_mode=.Hardware if hardware else .Software
                if !fixture_traces(r,settings.trace_mode) {continue}
                if !testing.expect(t,renderer_apply_settings(r,settings),r.error) {return}
                elapsed,skinning,refit:f64
                for frame in 0..<220 {
                    start:=time.tick_now()
                    for skin,i in skins[:c.count] {
                        // A step a second, as a walk swings a limb: 3 cm a frame at most.
                        palette:=[2]Mat4{Mat4(1),Mat4(1)}
                        palette[1][1,3]=0.3*math.sin((f32(frame)/60+f32(i)*0.37)*2*math.PI)
                        skin_update(r,skin,palette[:])
                    }
                    if !testing.expect(t,renderer_frame(r,{camera=camera}),r.error) {return}
                    // The native structures can take several frames to migrate.
                    if frame==100 && !testing.expect_value(t,r.hardware_rt,hardware) {return}
                    if frame>=100 {
                        elapsed+=time.duration_milliseconds(time.tick_since(start))
                        for timing in r.stats.timings {
                            if timing.name=="skin" {skinning+=f64(timing.ms)}
                            if timing.name=="pose blas" || timing.name=="skin refit" {refit+=f64(timing.ms)}
                        }
                    }
                }
                if !testing.expectf(t,skinning>0 && refit>0,"%s: missing GPU skin or refit times",c.name) {return}
                fmt.printfln("skin benchmark %s native=%v %s: %d triangles each: GPU skinning %.3f ms, ray refit %.3f ms; CPU wall frame %.3f ms",rhi.device_info(device).name,hardware,c.name,len(indices)/3,skinning/120,refit/120,elapsed/120)
            }
        }
    }
}

@(private)
skin_test_geometry :: proc()->([4]Mesh_Vertex,[6]u32,[4]Skin_Influence) {
    normal:=linalg.normalize(Vec3{0,1,1})
    vertices:=[4]Mesh_Vertex{
        {position={-1,0.5,0.5},normal=normal,color={1,1,1}},
        {position={1,0.5,0.5},normal=normal,color={1,1,1}},
        {position={-1,1.5,-0.5},normal=normal,color={1,1,1}},
        {position={1,1.5,-0.5},normal=normal,color={1,1,1}},
    }
    influences:=[4]Skin_Influence{test_two_joints(0),test_two_joints(1),test_two_joints(0.25),test_two_joints(0.75)}
    return vertices,{0,2,1,1,2,3},influences
}

@(private)
skin_test_sample :: proc(v:Mesh_Vertex,influence:Skin_Influence,palette:[]Mat4)->Mesh_Vertex {
    blend:Mat4
    for weight,i in influence.weights {for row in 0..<4 {for column in 0..<4 {blend[row,column]+=palette[influence.joints[i]][row,column]*f32(weight)/255}}}
    p:=blend*Vec4{v.position.x,v.position.y,v.position.z,1}
    n:=linalg.transpose(linalg.inverse(blend))*Vec4{v.normal.x,v.normal.y,v.normal.z,0}
    result:=v;result.position=p.xyz;result.normal=linalg.normalize(n.xyz)
    return result
}

@(test)
gpu_skin_gets_its_software_tree_when_rays_go_back_to_software :: proc(t:^testing.T) {
    if !SOFTWARE_TRACER {return}
    f:Fixture
    if !skin_fixture(t,&f,true) {return}
    defer fixture_destroy(&f)
    r,device:=f.renderer,f.device
    if !r.hardware_rt {fmt.println("skin native RT skipped: device has no ray queries");return}
    vertices,indices,given:=skin_test_geometry()
    source,origins,added:=test_mesh_add(r,vertices[:],indices[:])
    if !testing.expect(t,added) {return}
    rest:=test_rest(r,source)
    influences:=test_by_cluster(origins,given[:])
    skin,created:=skin_create(r,source,influences,2)
    if !testing.expect(t,created,r.error) {return}
    testing.expect(t,r.scene.meshes[source].rays[0].bvh_node_count==0 && pose_get(&r.scene,skin).bvh_node_count==0,"rays traced by hardware keep no software tree")
    // The pose keeps source alive while retired.
    testing.expect(t,mesh_remove(r,source))
    palette:=[2]Mat4{Mat4(1),Mat4(1)}
    palette[1][0,3]=0.5;palette[1][1,3]=0.4
    testing.expect(t,skin_update(r,skin,palette[:],true))
    scene_given(r,{{object_id=1,mesh=source,pose=skin,transform=Mat4(1),tint={1,1,1}}},nil,{},Environment{})
    camera:=Camera{position={3,4,6},forward={-3,-3.2,-6},up={0,1,0},fov_y=50,near=0.05,far=100,exposure=UNIT_EXPOSURE}
    testing.expect(t,fixture_frame(&f, {camera=camera}),r.error)
    settings:=r.settings
    settings.trace_mode=.Software
    testing.expect(t,renderer_apply_settings(r,settings),r.error)
    p:=pose_get(&r.scene,skin)
    testing.expect(t,!r.hardware_rt && p.bvh_node_count>0)
    for _ in 0..<2 {testing.expect(t,fixture_frame(&f, {camera=camera}),r.error)}
    rhi.device_wait_idle(device)
    nodes,triangles,read:=test_pose_tree(device,r,skin)
    testing.expect(t,read)
    target:=test_centroid(rest,origins,influences,palette[:])
    ray,primitive:=bvh_ray_triangles(nodes,triangles,target+Vec3{0,5,0},{0,-1,0},10)
    testing.expectf(t,primitive>=0 && abs(ray-5)<1e-4,"the tree refit to the pose: hit %d at %f",primitive,ray)
    testing.expectf(t,rhi.device_validation_errors(device)==0,"validation: %s",rhi.device_validation_message(device))
}

@(test)
gpu_skin_preserves_bind_source_motion_normals_bounds_and_refits_both_ray_paths :: proc(t:^testing.T) {
    for hardware in ([2]bool{false,true}) {
        tracker:mem.Tracking_Allocator
        mem.tracking_allocator_init(&tracker,context.allocator)
        defer mem.tracking_allocator_destroy(&tracker)
        f:Fixture
        if !hardware && !SOFTWARE_TRACER {continue}
        if !skin_fixture(t,&f,hardware,mem.tracking_allocator(&tracker)) {return}
        defer fixture_destroy(&f)
        r,device:=f.renderer,f.device
        if hardware && !r.hardware_rt {fmt.println("skin native RT skipped: device has no ray queries");continue}
        vertices,indices,given:=skin_test_geometry()
        source,origins,added:=test_mesh_add(r,vertices[:],indices[:])
        if !testing.expect(t,added) {return}
        rest:=test_rest(r,source)
        influences:=test_by_cluster(origins,given[:])
        mesh_count_before:=len(r.scene.meshes)
        skin,created:=skin_create(r,source,influences,2)
        if !testing.expect(t,created,r.error) {return}
        independent,created_second:=skin_create(r,source,influences,2)
        if !testing.expect(t,created_second,r.error) {return}
        testing.expect_value(t,len(r.scene.meshes),mesh_count_before)
        testing.expect_value(t,pose_get(&r.scene,independent).binding,pose_get(&r.scene,skin).binding)
        testing.expect(t,mesh_remove(r,source))
        ground:=[4]Mesh_Vertex{
            {position={-5,0,-5},normal={0,1,0},color={1,1,1}},
            {position={5,0,-5},normal={0,1,0},color={1,1,1}},
            {position={-5,0,5},normal={0,1,0},color={1,1,1}},
            {position={5,0,5},normal={0,1,0},color={1,1,1}},
        }
        floor,_:=mesh_add(r,ground[:],indices[:])
        descs:=[2]Instance_Desc{
            {object_id=1,mesh=floor,transform=Mat4(1),tint={0.7,0.7,0.7}},
            {object_id=2,mesh=source,pose=skin,transform=Mat4(1),tint={0.8,0.2,0.1}},
        }
        sun:=Sun_Desc{direction={-0.5,1,0.2},color={1,1,1},illuminance=2 * math.PI,enabled=true,indirect=1,scattering=1}
        environment:=Environment{}
        scene_given(r,descs[:],nil,sun,environment)
        camera:=Camera{position={3,4,6},forward={-3,-3.2,-6},up={0,1,0},fov_y=50,near=0.05,far=100,exposure=UNIT_EXPOSURE}
        palette:=[2]Mat4{Mat4(1),Mat4(1)}
        palette[1][0,3]=0.5;palette[1][1,1]=1.4;palette[1][2,2]=0.6
        testing.expect(t,skin_update(r,skin,palette[:],true))
        r.scene.changes={}
        skins_bounds(r)
        testing.expect(t,r.scene.changes.count>0 || r.scene.changes.all,"deformation must wake indirect lighting")
        if !testing.expect(t,fixture_frame(&f, {camera=camera}),r.error) {return}
        prior:=palette
        palette[0][0,3]=-0.3;palette[1][0,3]=1.4;palette[1][1,3]=0.4
        testing.expect(t,skin_update(r,skin,palette[:]))
        if !testing.expect(t,fixture_frame(&f, {camera=camera}),r.error) {return}
        p:=pose_get(&r.scene,skin)
        actual,read_actual:=test_posed(device,r,skin)
        previous,read_previous:=test_posed(device,r,skin,true)
        testing.expect(t,read_actual && read_previous)
        reference:[4]Mesh_Vertex
        for v,i in rest {
            expected:=skin_test_sample(v,influences[i],palette[:])
            old:=skin_test_sample(v,influences[i],prior[:])
            reference[origins[i]]=expected
            testing.expectf(t,linalg.length(actual[i].position-expected.position)<1e-5,"skin position %d: %v != %v",i,actual[i].position,expected.position)
            testing.expectf(t,linalg.dot(mm.normal_unpack(actual[i].normal),expected.normal)>0.99999,"skin normal %d",i)
            testing.expectf(t,linalg.length(previous[i].position-old.position)<1e-5,"previous skin position %d",i)
            for axis in 0..<3 {testing.expect(t,expected.position[axis]>=p.bounds_min[axis]-1e-5 && expected.position[axis]<=p.bounds_max[axis]+1e-5)}
        }
        // The box of the cluster as posed now holds its vertices, and its cone
        // holds the normal of each of its triangles.
        bounds:[POSED_BOUNDS_WORDS]u32
        testing.expect(t,rhi.buffer_read_slice(device,r.scene.vertex_buffer,u64(p.bounds_word)*4,bounds[:]))
        testing.expect(t,bounds[3]&3==3,"a posed cluster has its box and its cone")
        low:=transmute([3]f32)[3]u32{bounds[0],bounds[1],bounds[2]}
        high:=transmute([3]f32)[3]u32{bounds[4],bounds[5],bounds[6]}
        for v in actual {for axis in 0..<3 {testing.expectf(t,v.position[axis]>=low[axis]-1e-5 && v.position[axis]<=high[axis]+1e-5,"posed vertex %v out of its cluster box %v %v",v.position,low,high)}}
        axis:=mm.octahedral_decode({mm.snorm8_unpack(i8(u8(bounds[7]))),mm.snorm8_unpack(i8(u8(bounds[7]>>8)))})
        spread:=f32(i8(u8(bounds[3]>>8)))/127
        for k:=0;k+2<len(indices);k+=3 {
            a,b,c:=reference[indices[k]].position,reference[indices[k+1]].position,reference[indices[k+2]].position
            face:=linalg.normalize(linalg.cross(b-a,c-a))
            testing.expectf(t,linalg.dot(axis,face)>=math.sqrt(max(1-spread*spread,0))-1e-3,"the cone %v, %f holds the face %v",axis,spread,face)
        }
        unchanged,read_unchanged:=test_posed(device,r,independent)
        testing.expect(t,read_unchanged)
        for v,i in rest {testing.expectf(t,linalg.length(unchanged[i].position-v.position)<1e-5,"a pose never updated keeps vertex %d at rest",i)}
        if hardware {
            testing.expect(t,p.bvh_node_count==0,"rays traced by hardware keep no software tree")
        } else {
            nodes,triangles,read:=test_pose_tree(device,r,skin)
            testing.expect(t,read)
            target:=(reference[0].position+reference[1].position+reference[2].position)/3
            ray,primitive:=bvh_ray_triangles(nodes,triangles,target+Vec3{0,5,0},{0,-1,0},10)
            testing.expectf(t,primitive>=0 && abs(ray-5)<1e-4,"GPU refitted BLAS hit: %d %f",primitive,ray)
        }
        for _ in 0..<3 {testing.expect(t,fixture_frame(&f, {camera=camera}),r.error)}
        actual,read_actual=test_posed(device,r,skin)
        previous,read_previous=test_posed(device,r,skin,true)
        testing.expect(t,read_actual && read_previous)
        for v,i in actual {testing.expect_value(t,v.position,previous[i].position)}
        image,_,_,captured:=golden_capture(r);defer delete(image)
        if !testing.expect(t,captured,r.error) {return}
        ref_mesh,_:=mesh_add(r,reference[:],indices[:])
        descs[1].mesh,descs[1].pose=ref_mesh,0
        scene_given(r,descs[:],nil,sun,environment)
        for _ in 0..<3 {testing.expect(t,fixture_frame(&f, {camera=camera}),r.error)}
        expected_image,_,_,captured_reference:=golden_capture(r);defer delete(expected_image)
        if !testing.expect(t,captured_reference,r.error) {return}
        difference:=0
        for value,i in image {if abs(int(value)-int(expected_image[i]))>2 {difference+=1}}
        testing.expectf(t,difference<12,"skinned raster and shadow image differs from deformed geometry (%d channels; hardware %v)",difference,hardware)
        descs[1].mesh,descs[1].pose=source,skin;scene_given(r,descs[:],nil,sun,environment)
        for _ in 0..<3 {testing.expect(t,fixture_frame(&f, {camera=camera}),r.error)}
        if r.hardware_rt {
            // A pose rays tell from the one its BLAS holds, after enough refits, builds it again.
            moved:=palette
            moved[1][1,3]+=0.5
            testing.expect(t,skin_update(r,skin,moved[:]))
            testing.expect(t,fixture_frame(&f, {camera=camera}),r.error)
            pose_get(&r.scene,skin).refits=SKIN_REBUILD_INTERVAL
            testing.expect(t,skin_update(r,skin,palette[:],true))
            for _ in 0..<3 {testing.expect(t,fixture_frame(&f, {camera=camera}),r.error)}
            testing.expect_value(t,pose_get(&r.scene,skin).refits,0)
            rebuilt,_,_,captured_rebuilt:=golden_capture(r);defer delete(rebuilt)
            if !testing.expect(t,captured_rebuilt,r.error) {return}
            difference=0
            for value,i in rebuilt {if abs(int(value)-int(expected_image[i]))>2 {difference+=1}}
            testing.expectf(t,difference<12,"image over the rebuilt native BLAS differs from deformed geometry (%d channels)",difference)
        }
        before:=rhi.device_stats(device)
        allocations:=tracker.total_allocation_count
        {
            context.allocator=mem.tracking_allocator(&tracker)
            for i in 0..<8 {palette[1][0,3]+=0.01;testing.expect(t,skin_update(r,skin,palette[:]));testing.expect(t,fixture_frame(&f, {camera=camera}),r.error)}
        }
        testing.expect_value(t,tracker.total_allocation_count,allocations)
        after:=rhi.device_stats(device)
        testing.expect_value(t,after.buffers,before.buffers);testing.expect_value(t,after.accels,before.accels)
        testing.expectf(t,rhi.device_validation_errors(device)==0,"validation: %s",rhi.device_validation_message(device))
        testing.expect(t,pose_remove(r,skin));testing.expect(t,pose_remove(r,independent))
    }
}

// A pose with a part draws it collapsed in a view that does not draw its
// layers, and in a view that leaves them out of its own body when the pose is
// of that body; every other view draws it whole, from the same skinning.
@(test)
a_view_that_leaves_out_the_layers_of_a_skinned_part_draws_it_collapsed :: proc(t:^testing.T) {
    f:Fixture
    if !skin_fixture(t,&f,false) {return}
    defer fixture_destroy(&f)
    r,device:=f.renderer,f.device
    red:=DEFAULT_MATERIAL
    red.base_color={1,0,0}
    materials_set(r,{red})
    // The left half on joint 0; the right half, the part, on joint 1.
    vertices:[8]Mesh_Vertex
    influences:[8]Skin_Influence
    xs:=[4]f32{-3,0,0,3}
    for i in 0..<8 {
        quad,corner:=i/4,i%4
        z:=f32(-3) if corner<2 else 3
        vertices[i]={position={xs[quad*2+corner%2],0,z},normal={0,1,0},tangent={1,0,0,1},color={1,1,1},material=1}
        influences[i]={joints={u16(quad),0,0,0,0,0,0,0},weights={255,0,0,0,0,0,0,0}}
    }
    indices:=[12]u32{0,2,1,1,2,3, 4,6,5,5,6,7}
    source,origins,added:=test_mesh_add(r,vertices[:],indices[:])
    if !testing.expect(t,added) {return}
    pose,created:=skin_create(r,source,test_by_cluster(origins,influences[:]),2,{},true)
    if !testing.expect(t,created,r.error) {return}
    PART :: u32(1)<<15
    collapse:=Mat4{}
    collapse[0,3],collapse[3,3]=9,1
    palette:=[2]Mat4{Mat4(1),Mat4(1)}
    part:=[2]Mat4{Mat4(1),collapse}
    testing.expect(t,skin_update(r,pose,palette[:],true,nil,{palette=part[:],layers=PART}),r.error)
    scene_given(r,{{object_id=1,mesh=source,pose=pose,transform=Mat4(1),tint={1,1,1},owner=1}},nil,{},{})
    Case :: struct {own:u8,own_hidden,layers:u32,right:bool}
    cases:=[?]Case{
        {0,0,0,true},        // a view that draws every layer
        {0,0,~PART,false},   // a view that does not draw the layer of the part
        {1,PART,0,false},    // the view of the player whose body it is
        {2,PART,0,true},     // the view of another player
    }
    width,height:=int(r.targets.width),int(r.targets.height)
    pixels:=make([]u8,width*height*4,context.temp_allocator)
    for c in cases {
        camera:=Camera{position={0,2,0},forward={0,-2,0},up={0,0,-1},fov_y=60,near=0.05,far=100,exposure=UNIT_EXPOSURE,own=c.own,own_hidden=c.own_hidden,layers=c.layers}
        for _ in 0..<2 {testing.expect(t,fixture_frame(&f, {camera=camera,inspection={mode=.Albedo}}),r.error)}
        rhi.device_wait_idle(device)
        albedo_drawn(t,device,r,pixels)
        left,right:=0,0
        for y in 0..<height {for x in 0..<width {if pixels[(y*width+x)*4]>200 {if x<width/2 {left+=1} else {right+=1}}}}
        half:=width*height/2
        testing.expectf(t,left==half,"own %d, own_hidden %#x, layers %#x: the rest is drawn whole (%d of %d)",c.own,c.own_hidden,c.layers,left,half)
        testing.expectf(t,(right==half)==c.right && (right==0)==!c.right,"own %d, own_hidden %#x, layers %#x: %d pixels of the part",c.own,c.own_hidden,c.layers,right)
    }
    testing.expectf(t,rhi.device_validation_errors(device)==0,"validation: %s",rhi.device_validation_message(device))
}

// The software tree of a Pose_Slot, as the GPU holds it.
@(private)
test_pose_tree :: proc(device:^rhi.Device,r:^Renderer,handle:Pose_Handle)->(nodes:[]Gpu_Bvh_Node,triangles:[]Gpu_Bvh_Triangle,ok:bool) {
    p:=pose_get(&r.scene,handle)
    if p==nil || p.bvh_node_count==0 {return}
    nodes=make([]Gpu_Bvh_Node,int(p.bvh_node_count),context.temp_allocator)
    triangles=make([]Gpu_Bvh_Triangle,int(p.triangle_count),context.temp_allocator)
    ok=rhi.buffer_read_slice(device,r.scene.blas_node_buffer,u64(p.bvh_root)*size_of(Gpu_Bvh_Node),nodes) &&
       rhi.buffer_read_slice(device,r.scene.blas_triangle_buffer,u64(p.triangle_offset)*size_of(Gpu_Bvh_Triangle),triangles)
    return
}

// The software tree of level 0 of a mesh, as the GPU holds it.
@(private)
test_tree :: proc(device:^rhi.Device,r:^Renderer,handle:Mesh_Handle)->(nodes:[]Gpu_Bvh_Node,triangles:[]Gpu_Bvh_Triangle,ok:bool) {
    ray:=r.scene.meshes[handle].rays[0]
    nodes=make([]Gpu_Bvh_Node,int(ray.bvh_node_count),context.temp_allocator)
    triangles=make([]Gpu_Bvh_Triangle,int(ray.triangle_count),context.temp_allocator)
    ok=rhi.buffer_read_slice(device,r.scene.blas_node_buffer,u64(ray.bvh_root)*size_of(Gpu_Bvh_Node),nodes) &&
       rhi.buffer_read_slice(device,r.scene.blas_triangle_buffer,u64(ray.triangle_offset)*size_of(Gpu_Bvh_Triangle),triangles)
    return
}

// The centre of the first triangle of skin_test_geometry, posed by the palette.
@(private)
test_centroid :: proc(rest:[]Mesh_Vertex,origins:[]u32,influences:[]Skin_Influence,palette:[]Mat4)->(center:Vec3) {
    for origin in ([3]u32{0,2,1}) {
        for given,v in origins {if given==origin {center+=skin_test_sample(rest[v],influences[v],palette).position/3}}
    }
    return
}

// A program that moves vertices moves a skin where its skin posed it, now
// and in the frame before, without moving it twice when the skin poses it
// again; its box grows by the reach of the program.
@(test)
gpu_a_program_moves_a_skin_after_its_skin_now_and_before :: proc(t:^testing.T) {
    f:Fixture
    if !skin_fixture(t,&f,false,programs=true) {return}
    defer fixture_destroy(&f)
    r,device:=f.renderer,f.device
    pieces:=program_find(r,"Pieces",.Surface)
    if !testing.expect(t,pieces!=nil,"the tests have the Pieces program") {return}
    moving:=DEFAULT_MATERIAL
    moving.program_id=pieces.id
    moving.custom_params=program_defaults(pieces)
    Value :: struct {name:string,value:[4]f64}
    // Its one piece goes 3 m along +X at progress 0, without turning.
    for v in ([]Value{{"progress",{}},{"spread",{}},{"turn",{}},{"direction",{1,0,0,0}},{"distance",{3,0,0,0}},{"reach",{3,0,0,0}}}) {
        testing.expectf(t,program_parameter_set(&moving.custom_params,program_parameter(pieces,v.name),v.value),"Pieces takes %s",v.name)
    }
    materials_set(r,{moving})
    vertices,indices,_:=skin_test_geometry()
    source,_,added:=test_mesh_add(r,vertices[:],indices[:])
    if !testing.expect(t,added) {return}
    rest:=test_rest(r,source)
    influences:=make([]Skin_Influence,len(rest),context.temp_allocator)
    for &influence in influences {influence.weights[0]=255}
    skin,created:=skin_create(r,source,influences,1)
    if !testing.expect(t,created,r.error) {return}
    scene_given(r,{{object_id=1,mesh=source,pose=skin,transform=Mat4(1),material=1,tint={1,1,1}}},nil,{},{})
    camera:=Camera{position={3,4,6},forward={-3,-3.2,-6},up={0,1,0},fov_y=50,near=0.05,far=100,exposure=UNIT_EXPOSURE}
    lifted:=[1]Mat4{Mat4(1)}
    lifted[0][1,3]=1
    testing.expect(t,skin_update(r,skin,lifted[:],true))
    if !testing.expect(t,fixture_frame(&f, {camera=camera}),r.error) {return}
    lifted[0][1,3]=2
    testing.expect(t,skin_update(r,skin,lifted[:]))
    if !testing.expect(t,fixture_frame(&f, {camera=camera}),r.error) {return}
    s:=&r.scene
    p:=pose_get(s,skin)
    testing.expect(t,s.instances[0].meta.x&INSTANCE_MESH_MASK==u32(source) && s.instance_pose[0]==skin && p.moves,"a skin is moved in place")
    testing.expect(t,s.instances[0].bounds_max.x>=p.bounds_max.x+3-1e-4,"its box grows by the reach")
    now,read_now:=test_posed(device,r,skin)
    before,read_before:=test_posed(device,r,skin,true)
    if !testing.expect(t,read_now && read_before) {return}
    for v,i in rest {
        testing.expectf(t,linalg.length(now[i].position-(v.position+{3,2,0}))<1e-4,"vertex %d moved after its skin: %v",i,now[i].position)
        testing.expectf(t,linalg.length(before[i].position-(v.position+{3,1,0}))<1e-4,"vertex %d where it was the frame before: %v",i,before[i].position)
    }
    for _ in 0..<3 {testing.expect(t,fixture_frame(&f, {camera=camera}),r.error)}
    now,_=test_posed(device,r,skin)
    before,_=test_posed(device,r,skin,true)
    for v,i in rest {
        testing.expectf(t,linalg.length(now[i].position-(v.position+{3,2,0}))<1e-4,"vertex %d is moved once: %v",i,now[i].position)
        testing.expectf(t,linalg.length(before[i].position-now[i].position)<1e-5,"vertex %d at rest draws no motion",i)
    }
    testing.expectf(t,rhi.device_validation_errors(device)==0,"validation: %s",rhi.device_validation_message(device))
}

// A pose no ray can meet takes no refit, nor one whose joints moved it less
// than rays tell apart from every eye; the first frame that can tell traces
// its pose as a mesh with that shape. One near an eye is refit every frame.
@(test)
gpu_skin_refits_only_what_rays_can_tell :: proc(t:^testing.T) {
    Case :: struct {name:string,hidden,far,both:bool,refits:bool}
    cases:=[]Case{
        {"in view",false,false,false,true},
        {"hidden from its first pose, growing",true,false,false,false},
        {"a small step far from every view",false,true,false,false},
        {"a small step far from one view and near another",false,true,true,true},
    }
    for hardware in ([2]bool{false,true}) {
        if !hardware && !SOFTWARE_TRACER {continue}
        f:Fixture
        if !skin_fixture(t,&f,hardware) {return}
        defer fixture_destroy(&f)
        r,device:=f.renderer,f.device
        if hardware && !r.hardware_rt {fmt.println("skin native RT skipped: device has no ray queries");continue}
        vertices,indices,given:=skin_test_geometry()
        source,origins,added:=test_mesh_add(r,vertices[:],indices[:])
        if !testing.expect(t,added) {return}
        rest:=test_rest(r,source)
        influences:=test_by_cluster(origins,given[:])
        ground:=[4]Mesh_Vertex{
            {position={-5,0,-5},normal={0,1,0},color={1,1,1}},
            {position={5,0,-5},normal={0,1,0},color={1,1,1}},
            {position={-5,0,5},normal={0,1,0},color={1,1,1}},
            {position={5,0,5},normal={0,1,0},color={1,1,1}},
        }
        floor,_:=mesh_add(r,ground[:],indices[:])
        sun:=Sun_Desc{direction={-0.5,1,0.2},color={1,1,1},illuminance=2 * math.PI,enabled=true,indirect=1,scattering=1}
        near:=Camera{position={3,4,6},forward={-3,-3.2,-6},up={0,1,0},fov_y=50,near=0.05,far=1000,exposure=UNIT_EXPOSURE}
        far:=near
        far.position-=linalg.normalize(near.forward)*150
        for c in cases {
            skin,created:=skin_create(r,source,influences,2)
            if !testing.expect(t,created,r.error) {return}
            descs:=[2]Instance_Desc{
                {object_id=1,mesh=floor,transform=Mat4(1),tint={0.7,0.7,0.7}},
                {object_id=2,mesh=source,pose=skin,transform=Mat4(1),tint={0.8,0.2,0.1},hidden=c.hidden},
            }
            scene_given(r,descs[:],nil,sun,Environment{})
            frame:=Frame_Desc{camera=far if c.far else near}
            views:=[2]Frame_View{{camera=far,rect={0,0,80,120}},{camera=near,rect={80,0,80,120}}}
            if c.both {frame.views=views[:]}
            palette:=[2]Mat4{Mat4(1),Mat4(1)}
            for step in 1..=3 {
                // 20 cm up or down from rest, less than rays tell 150 metres
                // away; hidden, it grows too.
                palette[1][1,3]=0.2 if step%2==1 else -0.2
                if c.hidden {palette[1][0,3]=0.3*f32(step);palette[1][0,0]=1+0.3*f32(step)}
                testing.expect(t,skin_update(r,skin,palette[:]))
                refits:=pose_get(&r.scene,skin).refits
                if !testing.expect(t,fixture_frame(&f,frame),r.error) {return}
                refit:bool
                if hardware {refit=pose_get(&r.scene,skin).refits!=refits} else {
                    rhi.device_wait_idle(device)
                    nodes,triangles,read:=test_pose_tree(device,r,skin)
                    testing.expect(t,read)
                    distance,primitive:=bvh_ray_triangles(nodes,triangles,test_centroid(rest,origins,influences,palette[:])+Vec3{0,5,0},{0,-1,0},10)
                    refit=primitive>=0 && abs(distance-5)<1e-4
                }
                testing.expectf(t,refit==c.refits,"%s, hardware %v, step %d: refit %v",c.name,hardware,step,refit)
            }
            if c.refits {continue}
            // Back where rays tell it: shown, or near the eye.
            descs[1].hidden=false
            testing.expect(t,scene_update(r,1,descs[1:]))
            if !testing.expect(t,fixture_frame(&f,{camera=near}),r.error) {return}
            image,_,_,captured:=golden_capture(r);defer delete(image)
            if !testing.expect(t,captured,r.error) {return}
            posed:[4]Mesh_Vertex
            for v,i in rest {posed[origins[i]]=skin_test_sample(v,influences[i],palette[:])}
            mesh,_:=mesh_add(r,posed[:],indices[:])
            descs[1].mesh,descs[1].pose=mesh,0
            testing.expect(t,scene_update(r,1,descs[1:]))
            for _ in 0..<3 {testing.expect(t,fixture_frame(&f,{camera=near}),r.error)}
            expected,_,_,captured_expected:=golden_capture(r);defer delete(expected)
            if !testing.expect(t,captured_expected,r.error) {return}
            difference:=0
            for value,i in image {if abs(int(value)-int(expected[i]))>2 {difference+=1}}
            testing.expectf(t,difference<12,"%s, hardware %v: the first frame back differs from the pose in %d channels",c.name,hardware,difference)
        }
        testing.expectf(t,rhi.device_validation_errors(device)==0,"validation: %s",rhi.device_validation_message(device))
    }
}

// Unified Pose Slots on a skinned cluster DAG: zero mesh cloning, suffix-of-levels
// posing (first_level > 0), persistent GPU bone pool dirty-only uploads + readback
// via skin_bones_range/skin_bones_buffer, exact pose_bounds.comp bounds, and coarse
// ray-LOD BVH refit with fewer triangles than LOD0.
@(test)
gpu_skinned_cluster_dag_suffix_coarse_ray_lod_and_persistent_bones :: proc(t:^testing.T) {
    if !SOFTWARE_TRACER {return}
    f:Fixture
    if !skin_fixture(t,&f,false) {return}
    defer fixture_destroy(&f)
    r,device:=f.renderer,f.device
    // A sun this sharp asks for level 0 up to a hundred metres of an error of a millimetre.
    r.settings.sun_radius=1e-5
    // A grid large enough for its DAG to have several levels.
    SIDE :: 33
    verts:=make([]asset.Vertex,SIDE*SIDE,context.temp_allocator)
    rest_skin:=make([]asset.Skin_Vertex,SIDE*SIDE,context.temp_allocator)
    for &v,i in verts {
        x,z:=f32(i%SIDE)/f32(SIDE-1),f32(i/SIDE)/f32(SIDE-1)
        v={
            position={(x-0.5)*4,0.2*math.sin(x*math.PI)*math.sin(z*math.PI),(z-0.5)*4},
            normal=mm.normal_pack({0,1,0}),
            color=0xffffffff,
            tangent=mm.tangent_pack({1,0,0},1),
            uv={x,z},
        }
        rest_skin[i]=test_two_joints(0.5)
    }
    tris:=make([dynamic]u32,0,(SIDE-1)*(SIDE-1)*6,context.temp_allocator)
    for z in 0..<SIDE-1 {
        for x in 0..<SIDE-1 {
            a:=u32(z*SIDE+x)
            append(&tris,a,a+SIDE,a+1,a+1,a+SIDE,a+SIDE+1)
        }
    }
    g:asset.Mesh_Geometry
    if !testing.expect(t,asset.mesh_build_dag({vertices=verts,skin=rest_skin},tris[:],&g,context.temp_allocator)) {return}
    g.flags+={.Skinned}
    asset.mesh_ray_errors(&g)
    source,added:=mesh_add_geometry(r,g,{0})
    if !testing.expect(t,added,r.error) {return}
    s:=&r.scene
    m:=s.meshes[source]
    testing.expect(t,m.level_count>=2 && m.ray_count>=2,"source is a multi-level skinned cluster DAG with coarse ray cuts")
    mesh_count_before:=len(s.meshes)
    infs:=make([]Skin_Influence,m.vertex_count,context.temp_allocator)
    for &inf in infs {inf=test_two_joints(0.5)}
    // Two poses over the SAME shared source mesh: full DAG (first_level=0) and suffix (first_level=1).
    full_pose,ok0:=skin_create(r,source,infs,2,first_level=0)
    suffix_pose,ok1:=skin_create(r,source,infs,2,first_level=1)
    if !testing.expect(t,ok0 && ok1,r.error) {return}
    testing.expect_value(t,len(s.meshes),mesh_count_before)
    pf:=pose_get(s,full_pose)
    ps:=pose_get(s,suffix_pose)
    testing.expect(t,pf.first_vertex==0 && pf.vertices_posed==m.vertex_count && pf.flags&POSE_FLAG_LEVEL0==0)
    testing.expect(t,ps.first_level==1 && ps.first_vertex>0 && ps.vertices_posed<m.vertex_count && (ps.flags>>POSE_LEVEL_SHIFT)==1,"suffix pose covers levels [1..]")
    // Each starts at the finest cut of the clusters it holds.
    testing.expect(t,pf.ray_cut==0 && pf.triangle_count==m.rays[0].triangle_count && ps.ray_cut>=1,"a new pose traces the finest cut it holds")
    // Persistent GPU bone pool read handle.
    bone_first,bone_count,has_bones:=skin_bones_range(r,full_pose)
    testing.expect(t,has_bones && bone_count==2 && bone_first==pf.joint_first)
    palette0:=[2]Mat4{Mat4(1),Mat4(1)}
    palette0[1][1,3]=1.5
    palette1:=[2]Mat4{Mat4(1),Mat4(1)}
    palette1[1][1,3]=2.5
    testing.expect(t,skin_update(r,full_pose,palette0[:],true))
    testing.expect(t,skin_update(r,suffix_pose,palette1[:],true))
    scene_given(r,{
        {object_id=1,mesh=source,pose=full_pose,transform=Mat4(1),tint={1,1,1}},
        {object_id=2,mesh=source,pose=suffix_pose,transform=linalg.matrix4_translate_f32({6,0,0}),tint={1,1,1}},
    },nil,{},{})
    camera:=Camera{position={3,6,10},forward={0,-4,-10},up={0,1,0},fov_y=50,near=0.1,far=100,exposure=UNIT_EXPOSURE}
    if !testing.expect(t,fixture_frame(&f,{camera=camera}),r.error) {return}
    testing.expect(t,skin_bones_buffer(r)!=0,"persistent GPU bone buffer allocated")
    testing.expect(t,pf.ray_cut==0,"near the eye rays trace the triangles the view draws")
    // Verify dirty-only bone upload: unchanged palette marks 0 dirty ranges, changed marks only its range.
    testing.expect_value(t,len(s.skin_joints.dirty),0)
    testing.expect(t,skin_update(r,full_pose,palette0[:]))
    testing.expect_value(t,len(s.skin_joints.dirty),0)
    palette0[1][1,3]=2.0
    testing.expect(t,skin_update(r,full_pose,palette0[:]))
    testing.expect(t,len(s.skin_joints.dirty)==1 && s.skin_joints.dirty[0].first==pf.joint_first && s.skin_joints.dirty[0].count==2)
    if !testing.expect(t,fixture_frame(&f,{camera=camera}),r.error) {return}
    rhi.device_wait_idle(device)
    // Far away and out of view, the coarse cut it swaps to is posed in the same frame.
    away:=camera
    away.position,away.forward={0,0,1e5},{0,0,1}
    if !testing.expect(t,fixture_frame(&f,{camera=away}),r.error) {return}
    rhi.device_wait_idle(device)
    testing.expectf(t,pf.ray_cut>=1 && pf.triangle_count>0 && pf.triangle_count<m.rays[0].triangle_count,"coarse ray cut %d: %d tris vs LOD0 %d",pf.ray_cut,pf.triangle_count,m.rays[0].triangle_count)
    // Verify coarse ray-LOD BVH hits the lifted mesh accurately (half of joint 1's +2.0 Y lift => +1.0 Y).
    nodes,triangles,read:=test_pose_tree(device,r,full_pose)
    if !testing.expect(t,read) {return}
    dist,prim:=bvh_ray_triangles(nodes,triangles,{0,5,0},{0,-1,0},10)
    testing.expectf(t,prim>=0 && abs(dist-(5-1.2))<0.15,"coarse ray-LOD BVH hit: prim %d dist %.3f",prim,dist)
    // Verify suffix pose vertices and cluster bounds on GPU.
    suffix_verts,read_suffix:=test_posed(device,r,suffix_pose)
    testing.expect(t,read_suffix && len(suffix_verts)==int(ps.vertices_posed))
    for v in suffix_verts {
        testing.expectf(t,v.position.y>=1.2 && v.position.y<=1.55,"suffix vertex y=%.3f (expected ~1.25..1.45)",v.position.y)
    }
    bounds:[POSED_BOUNDS_WORDS]u32
    testing.expect(t,rhi.buffer_read_slice(device,s.vertex_buffer,u64(ps.bounds_word)*4,bounds[:]))
    testing.expect(t,bounds[3]&1!=0,"pose_bounds.comp populated suffix cluster bounds")
    testing.expect(t,pose_remove(r,full_pose) && pose_remove(r,suffix_pose))
    testing.expectf(t,rhi.device_validation_errors(device)==0,"validation: %s",rhi.device_validation_message(device))
}

// Composable Deform_Stack: a skinned Pose_Slot ALSO deformed by an external
// GPU deformer in the Geometry stage composes Skin -> External Deformer ->
// pose_bounds.comp -> ray refit in the same frame cleanly.
@(test)
gpu_skin_and_external_deformer_compose_in_same_frame :: proc(t:^testing.T) {
    if !SOFTWARE_TRACER {return}
    f:Fixture
    if !skin_fixture(t,&f,false) {return}
    defer fixture_destroy(&f)
    r,device:=f.renderer,f.device
    vertices,indices,given:=skin_test_geometry()
    source,origins,added:=test_mesh_add(r,vertices[:],indices[:])
    if !testing.expect(t,added) {return}
    rest:=test_rest(r,source)
    influences:=test_by_cluster(origins,given[:])
    pose,created:=skin_create(r,source,influences,2)
    if !testing.expect(t,created,r.error) {return}
    if !testing.expect(t,pose_deform_attach(r,pose),"external deformer attaches onto existing skinned Pose_Slot") {return}
    Chained_Check :: struct {
        pose:Pose_Handle,
        saw_dirty:bool,
        input_equals_written:bool,
        saw_count:u32,
        ran:int,
    }
    chained_pass :: proc(pass:^Stage_Pass,user:rawptr) {
        cc:=(^Chained_Check)(user)
        cc.saw_dirty=pass_pose_dirty(pass,cc.pose)
        if !cc.saw_dirty {return}
        written,input,count,_,ok:=pass_deformable(pass,cc.pose)
        if !ok {return}
        cc.input_equals_written=(input==written)
        cc.saw_count=count
        cc.ran+=1
    }
    scene_given(r,{{object_id=1,mesh=source,pose=pose,transform=Mat4(1),tint={1,1,1}}},nil,{},{})
    camera:=Camera{position={3,4,6},forward={-3,-3.2,-6},up={0,1,0},fov_y=50,near=0.05,far=100,exposure=UNIT_EXPOSURE}
    palette:=[2]Mat4{Mat4(1),Mat4(1)}
    palette[1][1,3]=1.25
    testing.expect(t,skin_update(r,pose,palette[:],true))
    cc:=Chained_Check{pose=pose}
    testing.expect(t,frame_node(r,{stage=.Geometry,name="chained_pass",record=chained_pass,user=&cc}))
    if !testing.expect(t,fixture_frame(&f,{camera=camera}),r.error) {return}
    // Skin ran first in poses_record, so pass_pose_dirty is true AND pass_deformable hands input == written!
    testing.expect(t,cc.saw_dirty && cc.input_equals_written && cc.saw_count==u32(len(rest)) && cc.ran==1,"external deformer sees skin dirty and chains in-place (input == written)")
    // Bounds given again and again stay what they were: the reach is not taken of its own result.
    testing.expect(t,deformable_update(r,pose,{-2,-2,-2},{2,4,2},0.5))
    held:=pose_get(&r.scene,pose)
    first_min,first_max:=held.bounds_min,held.bounds_max
    for _ in 0..<10 {testing.expect(t,deformable_update(r,pose,{-2,-2,-2},{2,4,2},0.5))}
    testing.expectf(t,held.bounds_min==first_min && held.bounds_max==first_max,"the bounds of a deformed skin drift: %v..%v, then %v..%v",first_min,first_max,held.bounds_min,held.bounds_max)
    // A teleport poses it again from nothing: where it was before is where it is now, with what
    // deforms it too, however far the palette went.
    if !testing.expect(t,fixture_frame(&f,{camera=camera}),r.error) {return}
    testing.expect(t,!held.fresh)
    palette[0][0,3],palette[1][0,3]=40,40
    testing.expect(t,skin_update(r,pose,palette[:],true) && held.fresh && held.dirty && !held.settle)
    testing.expect(t,deformable_update(r,pose,{-2,-2,-2},{2,4,2}) && !held.settle)
    if !testing.expect(t,fixture_frame(&f,{camera=camera}),r.error) {return}
    rhi.device_wait_idle(device)
    now,read_now:=test_posed(device,r,pose)
    before,read_before:=test_posed(device,r,pose,true)
    if testing.expect(t,read_now && read_before && len(now)==len(before)) {
        for v,i in now {
            if !testing.expectf(t,v.position==before[i].position && v.position.x>30,"vertex %d was at %v and is at %v after a teleport",i,before[i].position,v.position) {break}
        }
    }
    // Detach skin while keeping external deformer: now pass_deformable hands rest_word (input != written)!
    testing.expect(t,pose_skin_detach(r,pose))
    testing.expect(t,deformable_update(r,pose,{-2,-2,-2},{2,4,2}))
    cc2:=Chained_Check{pose=pose}
    testing.expect(t,frame_node(r,{stage=.Geometry,name="chained_pass",record=chained_pass,user=&cc2}))
    if !testing.expect(t,fixture_frame(&f,{camera=camera}),r.error) {return}
    testing.expect(t,cc2.saw_dirty && !cc2.input_equals_written && cc2.saw_count==u32(len(rest)) && cc2.ran==1,"after skin detach, external deformer reads rest_word (input != written)")
    testing.expect(t,pose_remove(r,pose))
    testing.expectf(t,rhi.device_validation_errors(device)==0,"validation: %s",rhi.device_validation_message(device))
}

// GPU recompute tangents: non-uniformly deformed multi-cluster grid produces
// angle-weighted normals and orthonormal UV-derived tangents matching geometric
// ground truth, welded seamlessly across cluster boundaries, with 0 SyncVal errors.
@(test)
gpu_pose_recompute_tangents_matches_deformed_geometry :: proc(t:^testing.T) {
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    f:Fixture
    if !skin_fixture(t,&f,false,mem.tracking_allocator(&tracker)) {return}
    defer fixture_destroy(&f)
    r,device:=f.renderer,f.device
    // 20x20 grid spans multiple clusters so cross-cluster seam welding is exercised.
    CELLS :: 20
    SIDE :: CELLS+1
    vertices:=make([]Mesh_Vertex,SIDE*SIDE,context.temp_allocator)
    given:=make([]Skin_Influence,SIDE*SIDE,context.temp_allocator)
    indices:=make([]u32,CELLS*CELLS*6,context.temp_allocator)
    for z in 0..<SIDE {
        for x in 0..<SIDE {
            idx:=z*SIDE+x
            u,v:=f32(x)/f32(CELLS),f32(z)/f32(CELLS)
            vertices[idx]={
                position={(u-0.5)*2,0,(v-0.5)*2},
                normal={0,1,0},
                tangent={1,0,0,1},
                uv={u,v},
                color={1,1,1},
            }
            given[idx]=test_two_joints(u)
        }
    }
    for z in 0..<CELLS {
        for x in 0..<CELLS {
            a:=u32(z*SIDE+x)
            quad:=[6]u32{a,a+SIDE,a+1,a+1,a+SIDE,a+SIDE+1}
            copy(indices[(z*CELLS+x)*6:][:6],quad[:])
        }
    }
    source,origins,added:=test_mesh_add(r,vertices,indices)
    if !testing.expect(t,added,r.error) {return}
    m:=r.scene.meshes[source]
    testing.expectf(t,m.cluster_count>1,"expected multi-cluster grid, got %d clusters",m.cluster_count)
    influences:=test_by_cluster(origins,given)
    pose,created:=skin_create(r,source,influences,2)
    if !testing.expect(t,created,r.error) {return}
    if !testing.expect(t,pose_recompute_tangents_set(r,pose,true),"enable recompute_tangents") {return}
    testing.expect(t,pose_recompute_tangents(r,pose))
    m_after:=r.scene.meshes[source]
    testing.expectf(t,m_after.tangent_normal_count>0 && m_after.tangent_normal_count<u32(len(vertices))/2,
        "only shared cluster-seam vertices should get global normal accum slots (%d vs %d logical verts)",
        m_after.tangent_normal_count,len(vertices))
    local_only_count:=0
    for w in r.scene.tangent_welds.data[m_after.tangent_weld_first:][:m_after.tangent_weld_count] {
        if w.x==GPU_NONE {local_only_count+=1}
    }
    testing.expectf(t,local_only_count>len(vertices)/2,"expected majority of grid vertices to resolve locally in LDS (got %d/%d)",local_only_count,m_after.tangent_weld_count)
    // Non-uniform bend + twist + anisotropic stretch so LBS normals diverge strongly from geometric normals.
    palette:=[2]Mat4{
        Mat4(1),
        mm.transform_matrix({position={0.2,1.2,0.1},rotation=mm.quat_axis_angle({1,0,0},0.55),scale={1.4,0.6,0.8}}),
    }
    testing.expect(t,skin_update(r,pose,palette[:],true))
    scene_given(r,{{object_id=1,mesh=source,pose=pose,transform=Mat4(1),tint={1,1,1}}},nil,{},{})
    camera:=Camera{position={0,4,5},forward={0,-3,-5},up={0,1,0},fov_y=50,near=0.1,far=100,exposure=UNIT_EXPOSURE}
    if !testing.expect(t,fixture_frame(&f,{camera=camera}),r.error) {return}
    rhi.device_wait_idle(device)
    actual,read_ok:=test_posed(device,r,pose)
    if !testing.expect(t,read_ok) {return}

    // Compute CPU ground-truth angle-weighted normals & UV tangents from the deformed positions.
    // Accumulate per original logical vertex (origins[v]) so cross-cluster vertices weld cleanly.
    acc_n:=make([]Vec3,len(vertices),context.temp_allocator)
    acc_t:=make([]Vec3,len(vertices),context.temp_allocator)
    acc_s:=make([]f32,len(vertices),context.temp_allocator)
    orig_pos:=make([]Vec3,len(vertices),context.temp_allocator)
    for v,i in actual {orig_pos[origins[i]]=v.position}
    corner_angle :: proc(a,b:Vec3) -> f32 {
        la,lb:=linalg.dot(a,a),linalg.dot(b,b)
        if la<=1e-24 || lb<=1e-24 {return 0}
        return math.acos(clamp(linalg.dot(a,b)/math.sqrt(la*lb),-1,1))
    }
    for k:=0;k<len(indices);k+=3 {
        i0,i1,i2:=indices[k],indices[k+1],indices[k+2]
        p0,p1,p2:=orig_pos[i0],orig_pos[i1],orig_pos[i2]
        e1,e2:=p1-p0,p2-p0
        fn:=linalg.cross(e1,e2)
        if linalg.dot(fn,fn)<=1e-24 {continue}
        face_n:=linalg.normalize(fn)
        angles:=[3]f32{corner_angle(p1-p0,p2-p0),corner_angle(p2-p1,p0-p1),corner_angle(p0-p2,p1-p2)}
        duv1,duv2:=vertices[i1].uv-vertices[i0].uv,vertices[i2].uv-vertices[i0].uv
        det:=duv1.x*duv2.y-duv1.y*duv2.x
        tri_t:=linalg.normalize((e1*duv2.y-e2*duv1.y)/det)
        tri_b:=(e2*duv1.x-e1*duv2.x)/det
        tri_s:=f32(-1) if linalg.dot(linalg.cross(face_n,tri_t),tri_b)<0 else f32(1)
        corners:=[3]u32{i0,i1,i2}
        for c,j in corners {
            acc_n[c]+=face_n*angles[j]
            acc_t[c]+=tri_t*angles[j]
            acc_s[c]+=tri_s*angles[j]
        }
    }
    worst_n_dot,worst_t_dot,worst_ortho:=f32(1),f32(1),f32(0)
    for v,i in actual {
        o:=origins[i]
        ref_n:=linalg.normalize(acc_n[o])
        ref_t:=linalg.normalize(acc_t[o]-ref_n*linalg.dot(ref_n,acc_t[o]))
        ref_s:=f32(-1) if acc_s[o]<0 else f32(1)
        gn:=mm.normal_unpack(v.normal)
        gt,gs:=mm.tangent_unpack(v.tangent)
        worst_n_dot=min(worst_n_dot,linalg.dot(gn,ref_n))
        worst_t_dot=min(worst_t_dot,linalg.dot(gt,ref_t))
        worst_ortho=max(worst_ortho,abs(linalg.dot(gn,gt)))
        testing.expectf(t,gs==ref_s,"vertex %d tangent sign %f != %f",i,gs,ref_s)
    }
    testing.expectf(t,worst_n_dot>0.9995,"recomputed normals match deformed geometry (worst dot %.6f)",worst_n_dot)
    testing.expectf(t,worst_t_dot>0.999,"recomputed tangents match deformed UV frame (worst dot %.6f)",worst_t_dot)
    testing.expectf(t,worst_ortho<1e-3,"recomputed tangent orthogonal to normal (worst |dot| %.6f)",worst_ortho)

    // Warm up both in-flight frame slots, then verify steady frames allocate 0 heap bytes & 0 GPU buffers.
    for _ in 0..<2 {
        palette[1][1,3]+=0.01
        testing.expect(t,skin_update(r,pose,palette[:]))
        testing.expect(t,fixture_frame(&f,{camera=camera}),r.error)
    }
    before_stats:=rhi.device_stats(device)
    allocs_before:=tracker.total_allocation_count
    {
        context.allocator=mem.tracking_allocator(&tracker)
        for _ in 0..<4 {
            palette[1][1,3]+=0.05
            testing.expect(t,skin_update(r,pose,palette[:]))
            testing.expect(t,fixture_frame(&f,{camera=camera}),r.error)
        }
    }
    testing.expect_value(t,tracker.total_allocation_count,allocs_before)
    after_stats:=rhi.device_stats(device)
    testing.expect_value(t,after_stats.buffers,before_stats.buffers)
    testing.expect(t,pose_remove(r,pose))
    testing.expectf(t,rhi.device_validation_errors(device)==0,"validation: %s",rhi.device_validation_message(device))
}

// Relative Rodrigues recompute tangents: preserves authored custom/tilted
// normals across both closed-fan interior vertices and open-fan cluster seams
// under rigid/uniformly scaled rotation (rather than clobbering with raw
// face-average normals).
@(test)
gpu_pose_recompute_tangents_preserves_authored_normals_and_closed_fans :: proc(t:^testing.T) {
    f:Fixture
    if !skin_fixture(t,&f,false) {return}
    defer fixture_destroy(&f)
    r,device:=f.renderer,f.device
    // 20x20 grid produces multiple clusters with both closed-fan interiors and open-fan boundaries.
    CELLS :: 20
    SIDE :: CELLS+1
    authored_n:=linalg.normalize(Vec3{0.5,0.8660254,0.0}) // tilted 30 deg from geometric +Y
    vertices:=make([]Mesh_Vertex,SIDE*SIDE,context.temp_allocator)
    given:=make([]Skin_Influence,SIDE*SIDE,context.temp_allocator)
    indices:=make([]u32,CELLS*CELLS*6,context.temp_allocator)
    for z in 0..<SIDE {
        for x in 0..<SIDE {
            idx:=z*SIDE+x
            u,v:=f32(x)/f32(CELLS),f32(z)/f32(CELLS)
            vertices[idx]={
                position={(u-0.5)*2,0,(v-0.5)*2},
                normal=authored_n,
                tangent={1,0,0,1},
                uv={u,v},
                color={1,1,1},
            }
            given[idx]={joints={0,0,0,0,0,0,0,0},weights={255,0,0,0,0,0,0,0}}
        }
    }
    for z in 0..<CELLS {
        for x in 0..<CELLS {
            a:=u32(z*SIDE+x)
            quad:=[6]u32{a,a+SIDE,a+1,a+1,a+SIDE,a+SIDE+1}
            copy(indices[(z*CELLS+x)*6:][:6],quad[:])
        }
    }
    source,origins,added:=test_mesh_add(r,vertices,indices)
    if !testing.expect(t,added,r.error) {return}
    testing.expect(t,r.scene.meshes[source].cluster_count>1,"expected multiple clusters for interior + seam coverage")
    pose,created:=skin_create(r,source,test_by_cluster(origins,given),1)
    if !testing.expect(t,created,r.error) {return}
    if !testing.expect(t,pose_recompute_tangents_set(r,pose,true)) {return}

    // Rotate 50 deg around X (orthogonal to rest face normal +Y) + uniform scale + translation.
    rot:=mm.quat_axis_angle({1,0,0},0.8726646)
    palette:=[1]Mat4{mm.transform_matrix({position={0.3,0.4,-0.2},rotation=rot,scale={1.3,1.3,1.3}})}
    testing.expect(t,skin_update(r,pose,palette[:],true))
    scene_given(r,{{object_id=1,mesh=source,pose=pose,transform=Mat4(1),tint={1,1,1}}},nil,{},{})
    camera:=Camera{position={0,4,5},forward={0,-3,-5},up={0,1,0},fov_y=50,near=0.1,far=100,exposure=UNIT_EXPOSURE}
    if !testing.expect(t,fixture_frame(&f,{camera=camera}),r.error) {return}
    rhi.device_wait_idle(device)
    actual,read_ok:=test_posed(device,r,pose)
    if !testing.expect(t,read_ok) {return}

    expected_n:=linalg.normalize(mm.quat_rotate(rot,authored_n))
    raw_face_n:=linalg.normalize(mm.quat_rotate(rot,Vec3{0,1,0}))
    worst_dot,worst_ortho:=f32(1),f32(0)
    for v in actual {
        gn:=mm.normal_unpack(v.normal)
        gt,gs:=mm.tangent_unpack(v.tangent)
        worst_dot=min(worst_dot,linalg.dot(gn,expected_n))
        worst_ortho=max(worst_ortho,abs(linalg.dot(gn,gt)))
        testing.expect(t,abs(linalg.length(gn)-1)<1e-2 && abs(linalg.length(gt)-1)<1e-2 && (gs==1 || gs==-1))
    }
    testing.expectf(t,worst_dot>0.999,"authored tilted normal should be preserved across closed fans and seams (worst dot %.6f, raw face dot %.4f)",worst_dot,linalg.dot(expected_n,raw_face_n))
    testing.expectf(t,worst_ortho<1e-3,"recomputed tangent orthogonal to authored normal (worst |dot| %.6f)",worst_ortho)
    testing.expect(t,pose_remove(r,pose))
    testing.expectf(t,rhi.device_validation_errors(device)==0,"validation: %s",rhi.device_validation_message(device))
}

// Thin double-sided shell: coincident front (+Y) and back (-Y) triangles at
// identical positions split cleanly during weld resolution so opposing faces
// never cancel each other to zero, even when sharing identical authored normals.
@(test)
gpu_pose_recompute_tangents_splits_thin_double_sided_shell :: proc(t:^testing.T) {
    f:Fixture
    if !skin_fixture(t,&f,false) {return}
    defer fixture_destroy(&f)
    r,device:=f.renderer,f.device
    CELLS :: 12
    SIDE :: CELLS+1
    half_verts:=SIDE*SIDE
    half_idx:=CELLS*CELLS*6
    vertices:=make([]Mesh_Vertex,half_verts*2,context.temp_allocator)
    given:=make([]Skin_Influence,half_verts*2,context.temp_allocator)
    indices:=make([]u32,half_idx*2,context.temp_allocator)
    for z in 0..<SIDE {
        for x in 0..<SIDE {
            idx:=z*SIDE+x
            u,v:=f32(x)/f32(CELLS),f32(z)/f32(CELLS)
            pos:=Vec3{(u-0.5)*2,0,(v-0.5)*2}
            // Front shell: +Y winding & +Y authored normal.
            vertices[idx]={position=pos,normal={0,1,0},tangent={1,0,0,1},uv={u,v},color={1,1,1}}
            // Back shell: coincident position, -Y winding; first half uses -Y authored normal,
            // second half deliberately shares +Y authored normal to test weld-side splitting.
            back_n:=Vec3{0,-1,0} if x<SIDE/2 else Vec3{0,1,0}
            vertices[half_verts+idx]={position=pos,normal=back_n,tangent={1,0,0,1},uv={u,v},color={1,1,1}}
            inf:=test_two_joints(u)
            given[idx]=inf
            given[half_verts+idx]=inf
        }
    }
    for z in 0..<CELLS {
        for x in 0..<CELLS {
            a:=u32(z*SIDE+x)
            front:=[6]u32{a,a+SIDE,a+1,a+1,a+SIDE,a+SIDE+1}
            b:=u32(half_verts)+a
            back:=[6]u32{b,b+1,b+SIDE,b+1,b+SIDE+1,b+SIDE}
            copy(indices[(z*CELLS+x)*6:][:6],front[:])
            copy(indices[half_idx+(z*CELLS+x)*6:][:6],back[:])
        }
    }
    source,origins,added:=test_mesh_add(r,vertices,indices)
    if !testing.expect(t,added,r.error) {return}
    pose,created:=skin_create(r,source,test_by_cluster(origins,given),2)
    if !testing.expect(t,created,r.error) {return}
    if !testing.expect(t,pose_recompute_tangents_set(r,pose,true)) {return}

    rot:=mm.quat_axis_angle({1,0,0},0.6)
    palette:=[2]Mat4{Mat4(1),mm.transform_matrix({position={0,0.8,0},rotation=rot,scale={1,1,1}})}
    testing.expect(t,skin_update(r,pose,palette[:],true))
    scene_given(r,{{object_id=1,mesh=source,pose=pose,transform=Mat4(1),tint={1,1,1}}},nil,{},{})
    camera:=Camera{position={0,4,5},forward={0,-3,-5},up={0,1,0},fov_y=50,near=0.1,far=100,exposure=UNIT_EXPOSURE}
    if !testing.expect(t,fixture_frame(&f,{camera=camera}),r.error) {return}
    rhi.device_wait_idle(device)
    actual,read_ok:=test_posed(device,r,pose)
    if !testing.expect(t,read_ok) {return}

    front_n:=make([]Vec3,half_verts,context.temp_allocator)
    back_n:=make([]Vec3,half_verts,context.temp_allocator)
    for v,i in actual {
        gn:=mm.normal_unpack(v.normal)
        gt,_:=mm.tangent_unpack(v.tangent)
        testing.expectf(t,abs(linalg.length(gn)-1)<1e-2 && abs(linalg.dot(gn,gt))<1e-2,"vertex %d invalid normal/tangent on thin shell",i)
        o:=int(origins[i])
        if o<half_verts {front_n[o]=gn} else {back_n[o-half_verts]=gn}
    }
    // Opposing authored halves must keep opposing bent normals (not cancelled); shared-normal halves
    // must also stay unit-length and bent (dot with deformed front normal > 0.99, never stale rest +Y).
    bent_shared_count:=0
    for z in 0..<SIDE {
        for x in 0..<SIDE {
            idx:=z*SIDE+x
            if x<SIDE/2 {
                testing.expectf(t,linalg.dot(front_n[idx],back_n[idx])<-0.98,"thin shell front/back normals at (%d,%d) should oppose (dot=%.4f)",x,z,linalg.dot(front_n[idx],back_n[idx]))
            } else {
                testing.expectf(t,linalg.dot(front_n[idx],back_n[idx])>0.98,"shared-authored back shell should follow bent surface without cancellation (dot=%.4f)",linalg.dot(front_n[idx],back_n[idx]))
                if back_n[idx].y<0.95 {bent_shared_count+=1}
            }
        }
    }
    testing.expect(t,bent_shared_count>0,"shared-authored thin shell half must rotate with deformed geometry instead of cancelling to rest")
    testing.expect(t,pose_remove(r,pose))
    testing.expectf(t,rhi.device_validation_errors(device)==0,"validation: %s",rhi.device_validation_message(device))
}

// Skinned DAG visibility and distance gating: hidden, unreferenced, or far
// sub-threshold poses skip GPU skinning/tangent/bounds dispatches while staying
// dirty, then skin immediately on the exact frame they become visible with
// clean zero-streak previous positions and 0 validation errors.
@(test)
gpu_skin_visibility_and_distance_gating :: proc(t:^testing.T) {
    f:Fixture
    if !skin_fixture(t,&f,false) {return}
    defer fixture_destroy(&f)
    r,device:=f.renderer,f.device
    vertices,indices,given:=skin_test_geometry()
    source,origins,added:=test_mesh_add(r,vertices[:],indices[:])
    if !testing.expect(t,added,r.error) {return}
    rest:=test_rest(r,source)
    influences:=test_by_cluster(origins,given[:])
    pose,created:=skin_create(r,source,influences,2)
    if !testing.expect(t,created,r.error) {return}
    testing.expect(t,pose_recompute_tangents_set(r,pose,true))

    near_cam:=Camera{position={0,3,5},forward={0,-2,-5},up={0,1,0},fov_y=50,near=0.1,far=100,exposure=UNIT_EXPOSURE}
    // Place camera far past the mesh's screen-size threshold and far clip plane.
    far_cam:=Camera{position={0,3,5000},forward={0,0,-1},up={0,1,0},fov_y=50,near=0.1,far=500,exposure=UNIT_EXPOSURE}

    // 1. Hidden instance: non-mutating skin_bones_range / pose_header_word must NOT defeat gating;
    // skin_update marks pose dirty, frame skips GPU skinning, pose stays dirty and at rest.
    desc:=Instance_Desc{object_id=1,mesh=source,pose=pose,transform=Mat4(1),tint={1,1,1},hidden=true}
    scene_given(r,{desc},nil,{},{})
    palette:=[2]Mat4{Mat4(1),Mat4(1)}
    palette[1][1,3]=2.5
    testing.expect(t,skin_update(r,pose,palette[:]))
    _,bone_count,has_bones:=skin_bones_range(r,pose)
    testing.expect(t,has_bones && bone_count==2)
    testing.expect(t,pose_header_word(r,pose)!=GPU_NONE)
    testing.expect(t,pose_dirty(r,pose))
    if !testing.expect(t,fixture_frame(&f,{camera=near_cam}),r.error) {return}
    rhi.device_wait_idle(device)
    testing.expect(t,!pose_active_frame(r,pose),"hidden pose must report pose_active_frame=false even after skin_bones_range/pose_header_word")
    testing.expect(t,pose_dirty(r,pose),"hidden pose must stay dirty after gated frame")
    skipped_verts,read_skip:=test_posed(device,r,pose)
    if !testing.expect(t,read_skip) {return}
    for v,i in skipped_verts {
        testing.expectf(t,linalg.length(v.position-rest[i].position)<1e-5,"hidden pose must not dispatch skinning (v%d moved from %v to %v)",i,rest[i].position,v.position)
    }

    // 2. Visible but far beyond minimum screen size & far clip: still gated and stays dirty.
    desc.hidden=false
    testing.expect(t,scene_update(r,0,{desc}))
    palette[1][1,3]=3.0
    testing.expect(t,skin_update(r,pose,palette[:]))
    if !testing.expect(t,fixture_frame(&f,{camera=far_cam}),r.error) {return}
    rhi.device_wait_idle(device)
    testing.expect(t,!pose_active_frame(r,pose),"far pose must report pose_active_frame=false")
    testing.expect(t,pose_dirty(r,pose),"far sub-threshold pose must stay dirty after gated frame")
    far_verts,read_far:=test_posed(device,r,pose)
    if !testing.expect(t,read_far) {return}
    for v,i in far_verts {
        testing.expectf(t,linalg.length(v.position-rest[i].position)<1e-5,"far gated pose must not dispatch skinning (v%d moved)",i)
    }

    // 3. Exact frame the camera moves near: wakes up immediately, skins latest palette, clears dirty, snaps previous == current.
    if !testing.expect(t,fixture_frame(&f,{camera=near_cam}),r.error) {return}
    rhi.device_wait_idle(device)
    testing.expect(t,pose_active_frame(r,pose),"visible near pose must report pose_active_frame=true")
    testing.expect(t,!pose_dirty(r,pose),"awakened pose must settle dirty on its first visible frame")
    woke_now,read_now:=test_posed(device,r,pose)
    woke_prev,read_prev:=test_posed(device,r,pose,true)
    if !testing.expect(t,read_now && read_prev) {return}
    for v,i in woke_now {
        expected:=skin_test_sample(rest[i],influences[i],palette[:])
        testing.expectf(t,linalg.length(v.position-expected.position)<1e-4,"awakened vertex %d mismatch: got %v want %v",i,v.position,expected.position)
        testing.expectf(t,linalg.length(woke_prev[i].position-v.position)<1e-5,"awakened vertex %d should snap previous == current to avoid stale motion streak",i)
    }

    // A per-view data callback cannot add a distant eye unless it declares one.
    mask :: proc(_: ^Stage_Pass, user: rawptr) {(^bool)(user)^=true}
    ran:=false
    testing.expect(t,r.frame_layout.nested)
    if !testing.expect(t,frame_node(r,{stage=.Mask,name="wind",record=mask,user=&ran}),r.error) {return}
    if !testing.expect(t,fixture_frame(&f,{camera=far_cam}),r.error) {return}
    testing.expect(t,ran && !pose_active_frame(r,pose),"wind alone does not wake distant poses")
    ran=false
    if !testing.expect(t,frame_node(r,{stage=.Mask,name="nested eye",uses={{resource=.Nested_Views,access=.Write}},record=mask,user=&ran}),r.error) {return}
    if !testing.expect(t,fixture_frame(&f,{camera=far_cam}),r.error) {return}
    testing.expect(t,ran && pose_active_frame(r,pose),"a potential nested eye keeps the distant pose active")
    if !testing.expect(t,fixture_frame(&f,{camera=far_cam}),r.error) {return}
    testing.expect(t,!pose_active_frame(r,pose),"distance gates the pose again when the mask goes away")

    testing.expect(t,pose_remove(r,pose))
    testing.expectf(t,rhi.device_validation_errors(device)==0,"validation: %s",rhi.device_validation_message(device))
}

// Non-resident clusters: pose_recompute_tangents_set keeps the opt-in armed and
// retries once clusters become resident, and pose_topology returns false until
// every required cluster is resident. Also exercises explicit pose_mark_external_read.
@(test)
gpu_pose_residency_defers_tangent_welds_and_topology :: proc(t:^testing.T) {
    f:Fixture
    if !skin_fixture(t,&f,false) {return}
    defer fixture_destroy(&f)
    r,device:=f.renderer,f.device
    vertices,indices,given:=skin_test_geometry()
    source,origins,added:=test_mesh_add(r,vertices[:],indices[:])
    if !testing.expect(t,added,r.error) {return}
    influences:=test_by_cluster(origins,given[:])
    pose,created:=skin_create(r,source,influences,2)
    if !testing.expect(t,created,r.error) {return}

    // Temporarily mark cluster 0's page non-resident to simulate streaming arrival.
    m:=&r.scene.meshes[source]
    pm:=record_pooled(&r.scene,m^)
    c0_page:=pm.clusters[0].page
    saved_base:=pm.pages[c0_page].base
    pm.pages[c0_page].base=GPU_NONE

    pos:=make([dynamic]Vec3,context.temp_allocator)
    idx:=make([dynamic]u32,context.temp_allocator)
    testing.expect(t,!pose_topology(r,pose,&pos,nil,&idx),"pose_topology must return false when a cluster is non-resident")
    testing.expect_value(t,len(pos),0)
    testing.expect_value(t,len(idx),0)
    testing.expect(t,pose_recompute_tangents_set(r,pose,true),"opt-in must succeed and stay armed while non-resident")
    testing.expect(t,pose_recompute_tangents(r,pose),"recompute_tangents opt-in must not be silently dropped")
    testing.expect_value(t,m.tangent_weld_count,u32(0))

    // Restore residency: pose_topology succeeds and the next frame builds welds & recomputes tangents automatically.
    pm.pages[c0_page].base=saved_base
    testing.expect(t,pose_topology(r,pose,&pos,nil,&idx),"pose_topology must succeed once all clusters are resident")
    testing.expect(t,len(pos)>0 && len(idx)>0)

    palette:=[2]Mat4{Mat4(1),mm.transform_matrix({position={0,0.4,0},rotation=mm.quat_axis_angle({1,0,0},0.4),scale={1,1,1}})}
    testing.expect(t,skin_update(r,pose,palette[:],true))
    // Exercise explicit pose_mark_external_read with no scene instance attached.
    pose_mark_external_read(r,pose)
    camera:=Camera{position={0,3,5},forward={0,-2,-5},up={0,1,0},fov_y=50,near=0.1,far=100,exposure=UNIT_EXPOSURE}
    if !testing.expect(t,fixture_frame(&f,{camera=camera}),r.error) {return}
    rhi.device_wait_idle(device)
    testing.expect(t,pose_active_frame(r,pose),"pose_mark_external_read keeps unreferenced pose active for the frame")
    testing.expect_value(t,m.tangent_weld_count,m.vertex_count)
    testing.expect(t,pose_remove(r,pose))
    testing.expectf(t,rhi.device_validation_errors(device)==0,"validation: %s",rhi.device_validation_message(device))
}
