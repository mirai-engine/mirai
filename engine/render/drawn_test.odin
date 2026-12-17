package render

import "base:runtime"
import "core:testing"
import "core:mem"
import "mirai:core"
import gpu "mirai:render"
import mm "mirai:std/math"

@(test)
set_hidden_gives_and_takes_hidden_once :: proc(t:^testing.T) {
    w:Render_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    e:=core.create(&w.entities)
    set_hidden(&w.hidden,e,true)
    set_hidden(&w.hidden,core.NONE,true)
    test_world_settle(&w)
    testing.expect(t,core.has(&w.hidden,e) && core.count(&w.hidden)==1)
    set_hidden(&w.hidden,e,true)
    test_world_settle(&w)
    testing.expect_value(t,core.count(&w.hidden),1)
    set_hidden(&w.hidden,e,false)
    test_world_settle(&w)
    testing.expect(t,!core.has(&w.hidden,e))
}

@(test)
an_entity_is_drawn_between_its_last_two_ticks_at_the_alpha_of_the_frame :: proc(t:^testing.T) {
    previous,current:=mm.TRANSFORM_IDENTITY,mm.TRANSFORM_IDENTITY
    current.position={2,0,0}
    world:=core.World_Transform{current,previous}
    testing.expect_value(t,drawn_transform(world,core.FRAME_TIME_DEFAULT),current)
    testing.expect_value(t,drawn_transform(world,{alpha=1}),current)
    testing.expect_value(t,drawn_transform(world,{alpha=0.5}).position,[3]f32{1,0,0})
    testing.expect_value(t,drawn_transform(world,{alpha=0}).position,previous.position)
}

// An allocator that serves `remaining` requests of its owner and refuses the rest.
@(private)
Memory_Limit :: struct {owner:runtime.Allocator,remaining:int}

@(private)
memory_limit_proc :: proc(data:rawptr,mode:runtime.Allocator_Mode,size,alignment:int,old_memory:rawptr,old_size:int,loc:=#caller_location) -> ([]byte,runtime.Allocator_Error) {
    limit:=(^Memory_Limit)(data)
    if mode==.Alloc || mode==.Alloc_Non_Zeroed || mode==.Resize || mode==.Resize_Non_Zeroed {
        if limit.remaining<=0 {return nil,.Out_Of_Memory}
        limit.remaining-=1
    }
    return limit.owner.procedure(limit.owner.data,mode,size,alignment,old_memory,old_size,loc)
}

@(test)
draw_placement_corrects_a_camera_and_the_mesh_it_carries :: proc(t:^testing.T) {
    parent,camera,mesh:=core.entity_make(1,1),core.entity_make(2,1),core.entity_make(3,1)
    worlds:core.Table(core.World_Transform);defer core.table_destroy(&worlds)
    locals:core.Table(core.Transform);defer core.table_destroy(&locals)
    parents:core.Table(core.Parent);defer core.table_destroy(&parents)
    cameras:core.Table(Camera);defer core.table_destroy(&cameras)
    exposures:core.Table(Exposure);defer core.table_destroy(&exposures)
    draws:Draw_Transforms;defer draw_transforms_free(&draws)
    base:=mm.TRANSFORM_IDENTITY;base.position.x=16000
    local:=mm.TRANSFORM_IDENTITY;local.position.z=.4
    for e in ([3]core.Entity{parent,camera,mesh}) {
        core.table_append(&worlds,e,{transform=base,previous=base})
        core.table_append(&locals,e,core.from_math(local))
    }
    core.table_append(&parents,camera,{entity=parent})
    core.table_append(&parents,mesh,{entity=camera})
    core.table_append(&cameras,camera,CAMERA_DEFAULT)
    core.table_append(&cameras,mesh,Camera{active=false})
    core.table_append(&cameras,core.entity_make(4,1),CAMERA_DEFAULT)
    testing.expect_value(t,active_camera(&cameras,&worlds),camera)
    root:=base;root.position.y=4
    eye:=mm.TRANSFORM_IDENTITY;eye.position.y=1
    core.entity_map_put(&draws.roots,parent,{transform=root})
    core.entity_map_put(&draws.roots,camera,{transform=eye,local=true})
    worlds_r,parents_r,cameras_r:=core.read(&worlds),core.read(&parents),core.read(&cameras)
    view:core.View
    view_of_camera(&view,cameras_r,core.read(&exposures),worlds_r,camera,{1920,1080},
        nil,false,parents_r,core.ref(&draws),{alpha=.5})
    testing.expect_value(t,view.position,mm.Vec3{16000,5,0})
    world,_:=core.get(worlds_r,mesh)
    anchor,transform:=instance_place(world,{alpha=.5},(^core.Table(Draw_Offset,.Read))(nil),
        parents_r,worlds_r,core.read(&locals),cameras_r,mesh,core.ref(&draws))
    testing.expect_value(t,anchor,view.position)
    testing.expect_value(t,transform,mm.transform_matrix(local))
    local.position.x=.0004
    core.entity_map_put(&draws.roots,mesh,{transform=local,anchor=view.position})
    anchor,transform=instance_place(world,{alpha=.5},(^core.Table(Draw_Offset,.Read))(nil),
        parents_r,worlds_r,core.read(&locals),cameras_r,mesh,core.ref(&draws))
    testing.expect_value(t,anchor,view.position)
    testing.expect_value(t,transform,mm.transform_matrix(local))
}

@(test)
a_generated_drawing_moves_with_its_owner_but_never_from_another_piece :: proc(t:^testing.T) {
    tracking:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracking,context.allocator)
    defer mem.tracking_allocator_destroy(&tracking)
    context.allocator=mem.tracking_allocator(&tracking)
    f:=new(Sync_Fixture);defer free(f)
    if !sync_fixture_init(t,f) {return}
    defer sync_fixture_destroy(f)
    w,s:=&f.world,&f.renderer.scene
    first:=sync_cube(f,0)
    e:=core.create(&w.entities)
    owner:=mm.Transform{position={10,2,3},rotation=quaternion(x=0,y=1,z=0,w=0),scale={2,3,4}}
    core.add(&w.worlds,e,core.World_Transform{owner,owner})
    core.add(&w.generated,e,Generated_Mesh{
        renderer=MESH_RENDERER_DEFAULT,values=MATERIAL_VALUES_DEFAULT,origin={1,2,3},
    })
    sync_frame(f)
    check :: proc(t:^testing.T,f:^Sync_Fixture,e:core.Entity,position:mm.Vec3,cut:bool,
                  loc:=#caller_location) {
        s:=&f.renderer.scene
        at:=instance_of(&f.sync,e)
        inst:=s.instances[at]
        testing.expect_value(t,mm.Vec3{inst.world[0].w,inst.world[1].w,inst.world[2].w},position,loc=loc)
        testing.expect_value(t,inst.prev_world==inst.world,cut,loc=loc)
        testing.expect_value(t,s.hw_instances[at].transform,inst.world,loc=loc)
        testing.expect_value(t,s.tlas_items[at].min,inst.bounds_min.xyz,loc=loc)
        testing.expect_value(t,s.instance_keys[at].object,u64(e),loc=loc)
    }
    check(t,f,e,{8,8,-9},true)
    before:=core.version(&w.worlds)
    core.edit(&w.generated,e).origin={2,1,0}
    testing.expect_value(t,sync_frame(f),1)
    testing.expect_value(t,core.version(&w.worlds),before)
    check(t,f,e,{6,5,3},true)
    core.edit(&w.worlds,e).transform.position.x+=2
    sync_frame(f)
    check(t,f,e,{8,5,3},false)
    testing.expect_value(t,s.instances[instance_of(&f.sync,e)].prev_world[0].w,f32(6))
    core.edit(&w.generated,e).origin={3,0,0}
    sync_frame(f,frame={alpha=0.5})
    check(t,f,e,{5,2,3},true)
    sync_frame(f,frame={alpha=0.75})
    check(t,f,e,{5.5,2,3},false)
    core.remove(&w.meshes,first)
    core.edit(&w.generated,e).origin={1,0,0}
    sync_frame(f)
    check(t,f,e,{10,2,3},true)
    f.renderer.origin={65536,0,0}
    core.edit(&w.worlds,e).transform.position.x=65536
    core.edit(&w.generated,e).origin={0.0005,0,0}
    sync_frame(f)
    check(t,f,e,{-0.001,2,3},true)
    sync_frame(f)
    allocations:=tracking.total_allocation_count
    for _ in 0..<32 {testing.expect_value(t,sync_frame(f),0)}
    testing.expect_value(t,tracking.total_allocation_count,allocations)
}

@(test)
a_deformer_can_supply_detailed_geometry_without_replacing_the_picked_mesh :: proc(t:^testing.T) {
    f:=new(Sync_Fixture);defer free(f)
    if !sync_fixture_init(t,f) {return}
    defer sync_fixture_destroy(f)
    poses:Posed_Meshes
    defer posed_meshes_free(&poses)
    w,r:=&f.world,&f.renderer
    e:=core.create(&w.entities)
    core.add(&w.worlds,e,core.World_Transform{mm.TRANSFORM_IDENTITY,mm.TRANSFORM_IDENTITY})
    core.add(&w.generated,e,Generated_Mesh{
        renderer=MESH_RENDERER_DEFAULT,values=MATERIAL_VALUES_DEFAULT,origin={4,0,0},
    })
    base_mesh,detail:=f.assets.shapes[.Cube].handle,f.assets.shapes[.Sphere].handle
    pose,made:=deformable_create(r,detail)
    if !testing.expect(t,made) {return}
    defer pose_remove(r,pose)
    testing.expect(t,deformable_update(r,pose,{-1,-2,-1},{1,2,1}))
    for replace in ([3]bool{false,true,false}) {
        testing.expect(t,posed_set(&poses,e,{pose=pose,source=detail,replace_source=replace}))
        sync_frame(f,posed=&poses)
        mesh,placed,ok:=gpu.scene_instance_placed(r,0)
        testing.expect(t,ok && placed[0,3]==4)
        testing.expect_value(t,mesh,replace?detail:base_mesh)
        testing.expect_value(t,gpu.scene_instance_pose(r,0),replace?pose:0)
        shown,_:=mesh_of(&w.meshes,&w.generated,e)
        testing.expect_value(t,shown.shape,.Cube)
        if replace {
            core.edit(&w.worlds,e).transform.position.y=1
            sync_frame(f,posed=&poses)
            testing.expect_value(t,r.scene.tlas_items[0].min.y,f32(-1))
        }
    }
}
