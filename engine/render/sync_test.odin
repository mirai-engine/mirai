package render

import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:math/rand"
import "core:mem"
import "core:fmt"
import "core:slice"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import "mirai:host"
import gpu "mirai:render"
import "mirai:render/abi"
import "mirai:rhi/shared_device"
import "mirai:std/base"
import mm "mirai:std/math"

// What render_sync gives the renderer is what changed: nothing in a frame
// where nothing did, the instances that moved, and of the lights only the one
// that moved.
@(test)
the_sync_gives_the_renderer_only_what_changed :: proc(t:^testing.T) {
    f:=new(Sync_Fixture);defer free(f)
    if !sync_fixture_init(t,f) {return}
    defer sync_fixture_destroy(f)
    cubes:[200]core.Entity
    for &cube,i in cubes {cube=sync_cube(f,f32(i))}
    lights:[8]core.Entity
    for &light,i in lights {
        light=core.create(&f.world.entities)
        core.add(&f.world.worlds,light,core.World_Transform{transform={position={f32(i),3,0},rotation=1,scale=1},previous={position={f32(i),3,0},rotation=1,scale=1}})
        core.add(&f.world.points,light,POINT_LIGHT_DEFAULT)
    }
    sync_frame(f)
    s:=&f.renderer.scene
    testing.expect(t,f.sync.synced && drawn_count(&f.renderer)==len(cubes) && len(s.lights)==len(lights))
    testing.expect_value(t,sync_frame(f),0)
    testing.expect(t,!s.lights_changed && s.changes.count==0 && !s.changes.all,"a frame where nothing changed gives nothing")

    moved:=[10]int{3,17,18,40,41,42,99,150,151,199}
    for at in moved {
        world:=core.edit(&f.world.worlds,cubes[at])
        world.transform.position.y=2
        world.previous=world.transform
    }
    testing.expect_value(t,sync_frame(f),len(moved))
    testing.expect(t,!s.lights_changed,"no light moved")
    for cube,i in cubes {testing.expect_value(t,s.instances[i].world[1][3],f32(i==3 || i==17 || i==18 || i>=40 && i<=42 || i==99 || i==150 || i==151 || i==199?2:0))}
    testing.expect_value(t,sync_frame(f),0)

    // A mesh that stops casting shadows is one changed row, which its instance alone takes.
    core.edit(&f.world.meshes,cubes[7]).shadows=false
    testing.expect_value(t,sync_frame(f),1)
    for _,i in cubes {testing.expect_value(t,s.instances[i].meta.x&gpu.INSTANCE_UNSHADOWED!=0,i==7)}
    testing.expect_value(t,sync_frame(f),0)

    // A light moved alone: the renderer changes the light around it and where it was, and no instance.
    core.edit(&f.world.worlds,lights[5]).transform.position.z=1
    testing.expect_value(t,sync_frame(f),0)
    testing.expect(t,s.lights_changed && s.changes.count==2,"the light that moved goes to the renderer alone")
    for light,i in s.lights {testing.expect_value(t,light.position_range.z,f32(f.sync.light_owners[i].entity==lights[5]?1:0))}
    // One that goes gives its place to the last, and one hidden with what it hangs from is no light.
    core.add(&f.world.hidden,lights[0],Hidden{})
    core.remove(&f.world.points,lights[2])
    sync_frame(f)
    testing.expect(t,len(f.sync.light_owners)==6 && len(s.lights)==6)
    for owner,i in f.sync.light_owners {
        testing.expect(t,owner.entity!=lights[0] && owner.entity!=lights[2] && core.entity_map_get(&f.sync.lit[.Point],owner.entity)^==u32(i))
    }
    core.remove(&f.world.hidden,lights[0])
    sync_frame(f)
    testing.expect_value(t,len(s.lights),7)
}

// The instances the renderer has, by the object each is drawn for, with what
// each gives over its rows in place of where the pool holds it.
@(private="file")
given :: proc(t:^testing.T,s:^gpu.Scene_State) -> (by_object:map[u64]gpu.Gpu_Instance) {
    for instance,i in s.instances {
        object:=s.instance_keys[i].object
        if object==0 {continue}
        testing.expectf(t,object not_in by_object,"object %x is drawn twice",object)
        held:=instance
        if at:=held.material_values;at!=0 {
            block:=s.indices[at-1:][:gpu.INSTANCE_VALUES_HEADER+int(s.indices[at-1])*gpu.INSTANCE_ROW_WORDS]
            held.material_values=u32(base.hash64(mem.slice_to_bytes(block)))|1
        }
        by_object[object]=held
    }
    return
}

// What two scenes differ in, for whoever compares what the renderer was given.
@(private="file")
same :: proc(t:^testing.T,a,b:map[u64]gpu.Gpu_Instance,what:string) {
    testing.expectf(t,len(a)==len(b),"%s: %d instances and %d",what,len(a),len(b))
    for object,instance in a {
        one,other:=instance,b[object]
        if !testing.expectf(t,object in b,"%s: object %x is missing",what,object) {continue}
        // The cut its rays trace it with is chosen from the eye, in the frame.
        one.meta.x&=gpu.INSTANCE_MESH_MASK
        other.meta.x&=gpu.INSTANCE_MESH_MASK
        // Where it was, and whether it moved since it came, are of what it lived through.
        one.prev_world,other.prev_world={},{}
        one.meta.w&~=u32(gpu.INSTANCE_FLAG_SMALL)
        other.meta.w&~=u32(gpu.INSTANCE_FLAG_SMALL)
        testing.expectf(t,one==other,"%s: object %x is drawn as %v, not %v",what,object,one,other)
    }
}

// A world of the fixture with meshes, a hierarchy, values and lights.
@(private="file")
populate :: proc(w:^Render_World,entities:[]core.Entity) {
    for &e,i in entities {
        e=core.create(&w.entities)
        place:=core.World_Transform{transform={position={f32(i%8),f32(i/8),0},rotation=1,scale=1},previous={position={f32(i%8),f32(i/8),0},rotation=1,scale=1}}
        core.add(&w.worlds,e,place)
        if i%5!=4 {core.add(&w.meshes,e,Mesh_Renderer{shape=i%3==0?.Sphere:.Cube,shadows=true})}
        if i%4==1 {core.add(&w.values,e,Material_Values{color={1,0.5,0.25,i%8==1?0.5:1}})}
        if i%7==3 {core.add(&w.points,e,POINT_LIGHT_DEFAULT)}
        if i%9==4 {core.add(&w.spots,e,SPOT_LIGHT_DEFAULT)}
        if i>0 && i%6==0 {core.add(&w.parents,e,core.Parent{entity=entities[i-1]})}
    }
}

// Another world shown in place of the one the renderer has is given through
// the same changes, of every row: a copy of it is drawn the same.
@(test)
a_world_copy_shown_in_its_place_is_drawn_the_same :: proc(t:^testing.T) {
    f:=new(Sync_Fixture);defer free(f)
    if !sync_fixture_init(t,f) {return}
    defer sync_fixture_destroy(f)
    entities:[48]core.Entity
    populate(&f.world,entities[:])
    sync_frame(f,{index=1,generation=1})
    s:=&f.renderer.scene
    first:=given(t,s);defer delete(first)
    lights:=make([]gpu.Gpu_Light,len(s.lights));defer delete(lights)
    copy(lights,s.lights[:])
    testing.expect(t,len(first)>30 && len(lights)>5)
    copied:Render_World
    if !test_world_init(t,&copied) {return}
    defer test_world_destroy(&copied)
    populate(&copied,entities[:])
    test_world_settle(&copied)
    world_sync(&copied,&f.sync,&f.app,{index=2,generation=1},core.ref(&copied.hierarchy))
    testing.expect(t,f.sync.synced && f.sync.world==core.World_Id{index=2,generation=1})
    second:=given(t,s);defer delete(second)
    same(t,first,second,"the copy")
    testing.expect_value(t,len(s.lights),len(lights))
    for light,i in s.lights {testing.expect_value(t,light,lights[i])}
    // And the first one again, with what changed in it meanwhile.
    core.remove(&f.world.meshes,entities[0])
    sync_frame(f,{index=1,generation=1})
    testing.expect_value(t,drawn_count(&f.renderer),len(first)-1)
}

// However the rows change, what the renderer has is what a sync that kept
// nothing gives it for the same world: entities that come and go, are hidden,
// hang from others, fade, move to no place or to one that is not a number,
// and lose their mesh or their light.
@(test)
changes_leave_the_renderer_what_a_world_given_whole_does :: proc(t:^testing.T) {
    f:=new(Sync_Fixture);defer free(f)
    if !sync_fixture_init(t,f) {return}
    defer sync_fixture_destroy(f)
    w:=&f.world
    entities:[64]core.Entity
    populate(w,entities[:])
    sync_frame(f)
    random:=rand.create(7)
    context.random_generator=runtime.default_random_generator(&random)
    for frame in 0..<160 {
        for _ in 0..<1+rand.int_max(6) {
            at:=rand.int_max(len(entities))
            e:=entities[at]
            switch rand.int_max(12) {
            case 0: if core.has(&w.meshes,e) {core.remove(&w.meshes,e)} else {core.add(&w.meshes,e,Mesh_Renderer{shape=rand.int_max(2)==0?.Cube:.None,shadows=true})}
            case 1: if core.has(&w.hidden,e) {core.remove(&w.hidden,e)} else {core.add(&w.hidden,e,Hidden{})}
            case 2: if core.has(&w.values,e) {core.edit(&w.values,e).color.a=rand.int_max(2)==0?1:0.25} else {core.add(&w.values,e,Material_Values{color={0,1,0,1}})}
            case 3: if core.has(&w.values,e) {core.edit(&w.values,e).color.r=rand.float32()}
            case 4: if world:=core.edit(&w.worlds,e);world!=nil {world.transform.position.z=rand.float32();world.previous=world.transform}
            case 5: if world:=core.edit(&w.worlds,e);world!=nil {world.transform.scale=rand.int_max(3)==0?0:1;world.previous=world.transform}
            case 6: if core.has(&w.elsewhere,e) {core.remove(&w.elsewhere,e)} else {core.add(&w.elsewhere,e,Drawn_Elsewhere{})}
            case 7: if core.has(&w.points,e) {core.remove(&w.points,e)} else {core.add(&w.points,e,POINT_LIGHT_DEFAULT)}
            case 8: if core.has(&w.worlds,e) {core.remove(&w.worlds,e)} else {core.add(&w.worlds,e,core.World_Transform{transform={rotation=1,scale=1},previous={rotation=1,scale=1}})}
            case 9: if mesh:=core.edit(&w.meshes,e);mesh!=nil {mesh.shape=Shape(rand.int_max(len(Shape)))}
            case 10: if core.has(&w.layers,e) {core.remove(&w.layers,e)} else {core.add(&w.layers,e,Layers{mask=2})}
            case 11:
                // It goes with everything it has, and another takes its index.
                core.destroy(&w.entities,e)
                entities[at]=sync_cube(f,f32(frame))
            }
        }
        // A visual instance drawn in place of a mesh of the world, in some frames.
        replacing:=frame%3==0
        if replacing {
            extra,usable:=mesh_instance(&f.assets,{shape=.Cone},1)
            extra.object_id,extra.replace_source=u64(entities[frame%len(entities)]),true
            testing.expect(t,usable && host.extras_instance_add(&f.app.extras,extra))
        }
        sync_frame(f)
        if !testing.expectf(t,f.sync.synced && drawn_count(&f.renderer)==len(f.sync.drawn.entities)+int(replacing),"frame %d: %d instances of %d",frame,drawn_count(&f.renderer),len(f.sync.drawn.entities)) {return}
        // In a frame after one with the visual instance: the mesh it replaced shows again.
        if frame%15!=13 {continue}
        s:=&f.renderer.scene
        changed:=given(t,s)
        lights:=len(s.lights)
        whole:Render_Sync
        whole.world,whole.synced,whole.assets_appearance=f.sync.world,true,f.assets.appearance
        world_sync(w,&whole,&f.app,hierarchy=core.ref(&w.hierarchy))
        render_sync_free(&whole)
        once:=given(t,s)
        same(t,changed,once,"what the changes left")
        testing.expect_value(t,len(s.lights),lights)
        delete(changed);delete(once)
        // The renderer has its instances in the order of that sync: this one gives them again.
        f.sync.synced=false
    }
}

// What takes the place of the mesh of an entity: a pose a library gives it,
// drawn as its own instance, and a visual instance of a frame, which hides it
// while it comes.
@(test)
a_posed_mesh_is_the_instance_of_its_entity_and_a_visual_one_hides_it :: proc(t:^testing.T) {
    f:=new(Sync_Fixture);defer free(f)
    if !sync_fixture_init(t,f) {return}
    defer sync_fixture_destroy(f)
    a,b:=sync_cube(f,0),sync_cube(f,2)
    posed:Posed_Meshes
    defer core.value_free(&posed,type_info_of(Posed_Meshes))
    frame :: proc(f:^Sync_Fixture,posed:^Posed_Meshes) -> int {return sync_frame(f,posed=posed)}
    frame(f,&posed)
    s:=&f.renderer.scene
    cube:=host.assets_shape(&f.assets,.Cube).handle
    pose,made:=gpu.deformable_create(&f.renderer,cube)
    testing.expect(t,made && pose!=0)
    defer gpu.pose_remove(&f.renderer,pose)
    mesh_of :: proc(s:^gpu.Scene_State,at:int) -> gpu.Mesh_Handle {return gpu.Mesh_Handle(s.instances[at].meta.x&gpu.INSTANCE_MESH_MASK)}
    pose_of :: proc(s:^gpu.Scene_State,at:int) -> u32 {return s.instances[at].pose_slot}
    testing.expect(t,mesh_of(s,0)==cube && mesh_of(s,1)==cube && pose_of(s,0)==gpu.GPU_NONE && pose_of(s,1)==gpu.GPU_NONE)
    testing.expect(t,posed_set(&posed,b,{pose=pose,source=cube,deform=1}))
    testing.expect_value(t,frame(f,&posed),1)
    testing.expect(t,mesh_of(s,0)==cube && mesh_of(s,1)==cube && pose_of(s,0)==gpu.GPU_NONE && pose_of(s,1)!=gpu.GPU_NONE && drawn_count(&f.renderer)==2,"the pose attaches to the shared source mesh")
    // And where its entity is: with the offset of what it hangs from, as any mesh.
    root:=core.create(&f.world.entities)
    core.add(&f.world.worlds,root,core.World_Transform{transform={rotation=1,scale=1},previous={rotation=1,scale=1}})
    core.add(&f.world.offsets,root,Draw_Offset{offset={0,2,0}})
    core.add(&f.world.parents,b,core.Parent{entity=root})
    test_world_settle(&f.world)
    core.hierarchy_settle(&f.world.hierarchy,&f.world.parents,&f.world.entities)
    frame(f,&posed)
    testing.expect(t,mesh_of(s,1)==cube && pose_of(s,1)!=gpu.GPU_NONE && s.instances[1].world[1][3]==2 && s.instances[0].world[1][3]==0,"a posed mesh is drawn with the offset of what it hangs from")
    // Given again as it is, nothing is made; one the renderer does not have leaves the entity unposed.
    testing.expect(t,posed_set(&posed,b,{pose=pose,source=cube,deform=1}) && len(posed.changed)==0)
    testing.expect(t,posed_set(&posed,a,{pose=gpu.Pose_Handle(9999),source=cube,deform=1}))
    frame(f,&posed)
    testing.expect(t,mesh_of(s,0)==cube && pose_of(s,0)==gpu.GPU_NONE && pose_of(s,1)!=gpu.GPU_NONE)
    posed_drop(&posed,b)
    posed_drop(&posed,a)
    frame(f,&posed)
    testing.expect(t,mesh_of(s,1)==cube && pose_of(s,1)==gpu.GPU_NONE)

    // Composable Deform_Stack: skin + external deform share one Pose_Handle on the same entity.
    vertex_count:=int(s.meshes[cube].vertex_count)
    infs:=make([]gpu.Skin_Influence,vertex_count);defer delete(infs)
    for &inf in infs {inf.joints[0]=0;inf.weights[0]=255}
    shared_skin,skin_ok:=posed_acquire_skin(&posed,&f.renderer,b,cube,infs,1)
    shared_deform,deform_ok:=posed_acquire_deform(&posed,&f.renderer,b,cube)
    testing.expect(t,skin_ok && deform_ok && shared_skin!=0 && shared_skin==shared_deform,"skin and deform share one Pose_Handle")
    frame(f,&posed)
    testing.expect(t,pose_of(s,1)!=gpu.GPU_NONE)
    posed_release_deform(&posed,&f.renderer,b,shared_deform)
    testing.expect(t,posed_pose(&posed,b)==shared_skin && gpu.pose_valid(&f.renderer,shared_skin),"releasing deform keeps the shared skin pose alive")
    posed_release_skin(&posed,&f.renderer,b,shared_skin)
    testing.expect(t,posed_pose(&posed,b)==0 && !gpu.pose_valid(&f.renderer,shared_skin),"releasing the last writer removes the pose")
    frame(f,&posed)
    testing.expect_value(t,pose_of(s,1),gpu.GPU_NONE)

    // A deformer of another mesh: the pose the entity held of the first leaves the renderer.
    sphere:=host.assets_shape(&f.assets,.Sphere).handle
    level0 :: proc(s:^gpu.Scene_State,pose:gpu.Pose_Handle) -> bool {return s.poses[base.handle_index(base.Handle(pose))].flags&gpu.POSE_FLAG_LEVEL0!=0}
    of_cube,cube_ok:=posed_acquire_deform(&posed,&f.renderer,b,cube)
    of_sphere,sphere_ok:=posed_acquire_deform(&posed,&f.renderer,b,sphere,level0_only=true)
    testing.expect(t,cube_ok && sphere_ok && !gpu.pose_valid(&f.renderer,of_cube) && posed_pose(&posed,b)==of_sphere,"the pose of the mesh it had before stays in the renderer")
    testing.expect(t,level0(s,of_sphere),"asked for level 0 alone, the pose holds every level")
    posed_release_deform(&posed,&f.renderer,b,of_sphere)
    testing.expect(t,posed_pose(&posed,b)==0 && !gpu.pose_valid(&f.renderer,of_sphere))
    // Level 0 alone is asked of the deformer: a skin poses every level until one that drives level 0 joins it.
    skinned,_:=posed_acquire_skin(&posed,&f.renderer,b,cube,infs,1)
    testing.expect(t,!level0(s,skinned))
    every,_:=posed_acquire_deform(&posed,&f.renderer,b,cube)
    testing.expect(t,every==skinned && !level0(s,skinned),"a deformer of every level left the pose at level 0")
    locked,locked_ok:=posed_acquire_deform(&posed,&f.renderer,b,cube,level0_only=true)
    testing.expect(t,locked_ok && locked==skinned && level0(s,skinned),"the pose a skin shares is not held at level 0")
    posed_release_deform(&posed,&f.renderer,b,locked)
    posed_release_deform(&posed,&f.renderer,b,every)
    posed_release_skin(&posed,&f.renderer,b,skinned)
    testing.expect(t,posed_pose(&posed,b)==0 && !gpu.pose_valid(&f.renderer,skinned))
    frame(f,&posed)
    testing.expect_value(t,pose_of(s,1),gpu.GPU_NONE)

    hidden :: proc(s:^gpu.Scene_State,at:int) -> bool {return s.instances[at].meta.w&gpu.INSTANCE_FLAG_HIDDEN!=0}
    for pass in 0..<4 {
        shown:=pass==1 || pass==2
        if shown {
            // With a texture of its own it shows a row derived for it, which goes when it stops coming.
            extra,usable:=mesh_instance(&f.assets,{shape=.Cone},1,Material_Values{color={0,1,0,1}},&Material_Live{screen={texture=7}})
            extra.object_id,extra.replace_source=u64(a),true
            // One of a mesh the renderer does not have is not drawn, and takes nothing with it.
            lost:=extra
            lost.mesh=gpu.Mesh_Handle(9999)
            testing.expect(t,usable && host.extras_instance_add(&f.app.extras,extra) && host.extras_instance_add(&f.app.extras,lost))
        }
        touched:=frame(f,&posed)
        testing.expectf(t,drawn_count(&f.renderer)==(shown?3:2) && hidden(s,0)==shown && !hidden(s,1),"pass %d: %d instances, the mesh hidden %v",pass,drawn_count(&f.renderer),hidden(s,0))
        // While it keeps coming, or keeps away, nothing is given again.
        if pass==2 || pass==3 {testing.expect_value(t,touched,pass==2?0:1)}
        testing.expect_value(t,f.assets.stats.derived,shown?1:0)
    }
    // One that replaces nothing leaves the world as it is, and still gives back its row.
    for pass in 0..<3 {
        if pass==0 {
            ghost,usable:=mesh_instance(&f.assets,{shape=.Cone},1,Material_Values{color={1,0,0,1}},&Material_Live{screen={texture=9}})
            testing.expect(t,usable && host.extras_instance_add(&f.app.extras,ghost))
        }
        touched:=frame(f,&posed)
        testing.expect(t,f.assets.stats.derived==(pass==0?1:0) && touched==(pass==0?1:0) && drawn_count(&f.renderer)==(pass==0?3:2))
    }
}

// What render_sync asks memory for, with the memory ending at each request
// in turn: a scene it has no memory for is empty and is made again by a later
// frame, and with memory enough it holds every instance.
@(test)
a_sync_without_memory_leaves_an_empty_scene_until_a_frame_makes_it :: proc(t:^testing.T) {
    f:=new(Sync_Fixture);defer free(f)
    if !sync_fixture_init(t,f) {return}
    entities:[24]core.Entity
    populate(&f.world,entities[:])
    test_world_settle(&f.world)
    limit:=Memory_Limit{owner=context.allocator,remaining=max(int)}
    limited:=runtime.Allocator{memory_limit_proc,&limit}
    defer {context.allocator=limited;sync_fixture_destroy(f)}
    done,refused:=false,false
    for served in 0..<256 {
        {
            context.allocator=limited
            limit.remaining=served
            world_sync(&f.world,&f.sync,&f.app,hierarchy=core.ref(&f.world.hierarchy))
            limit.remaining=max(int)
        }
        if done=f.sync.synced;done {break}
        refused=true
        testing.expectf(t,drawn_count(&f.renderer)==0,"a scene refused with %d requests served is empty",served)
    }
    testing.expect(t,done && refused,"refused without memory, and with it it is made")
    testing.expect_value(t,drawn_count(&f.renderer),len(f.sync.drawn.entities))
    testing.expect(t,len(f.sync.drawn.entities)>15)
}

// An entity whose mesh arrives is not drawn while a job reads it; once the
// mesh arrives only that entity is given to the renderer, and the others stay
// as they were.
@(test)
an_entity_whose_mesh_arrives_is_drawn_alone_once_it_arrived :: proc(t:^testing.T) {
    device:=shared_device.take_or_skip(t,hardware_rt=false)
    if device==nil {return}
    root:=base.test_folder(t,"arrivals")
    if root=="" {return}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    vertices:=[3]asset.Vertex{{position={0,0,0},normal=mm.normal_pack({0,1,0})},{position={1,0,0},normal=mm.normal_pack({0,1,0})},{position={0,0,1},normal=mm.normal_pack({0,1,0})}}
    rock:=base.Asset_Id{0x726f636b,1}
    g:asset.Mesh_Geometry
    if !testing.expect(t,asset.mesh_build({vertices=vertices[:]},{0,2,1},&g,context.temp_allocator)) {return}
    testing.expect_value(t,asset.mesh_save(fmt.tprintf("%s/rock.mesh",root),&types,{id=rock,geometry=g}),asset.Error.None)
    f:=new(Sync_Fixture);defer free(f)
    if !testing.expect(t,gpu.renderer_init(&f.renderer,{device=device,width=64,height=64}),f.renderer.error) {return}
    defer gpu.renderer_destroy(&f.renderer)
    if !testing.expect(t,host.assets_init(&f.assets,{root=root,capacity=64,renderer=&f.renderer})) {return}
    defer host.assets_destroy(&f.assets)
    f.app.assets,f.app.renderer=&f.assets,&f.renderer
    defer host.extras_free(&f.app.extras)
    if !test_world_init(t,&f.world) {return}
    defer test_world_destroy(&f.world)
    defer render_sync_free(&f.sync)
    defer host.app_assets_releases_stop(&f.app)
    defer host.app_textures_stream_stop(&f.app)
    f.assets.arrive=true
    cubes:[8]core.Entity
    for &cube,i in cubes {cube=sync_cube(f,f32(i))}
    arriving:=core.create(&f.world.entities)
    core.add(&f.world.worlds,arriving,core.World_Transform{transform={position={-2,0,0},rotation=1,scale=1},previous={position={-2,0,0},rotation=1,scale=1}})
    core.add(&f.world.meshes,arriving,Mesh_Renderer{mesh=rock,shadows=true})
    sync_frame(f)
    s:=&f.renderer.scene
    testing.expect(t,drawn_count(&f.renderer)==len(cubes) && host.assets_arriving(&f.assets,rock),"the cubes draw while the mesh arrives")
    // What the application does between frames: a job reads it, and a frame takes it.
    for _ in 0..<4 {
        if !host.assets_arriving(&f.assets,rock) {break}
        f.app.stats.frames+=1
        host.app_textures_stream(&f.app)
    }
    testing.expect(t,!host.assets_arriving(&f.assets,rock),"it arrived")
    testing.expect_value(t,sync_frame(f),1)
    testing.expect_value(t,drawn_count(&f.renderer),len(cubes)+1)
    testing.expect_value(t,len(f.sync.arriving),0)
    testing.expect_value(t,sync_frame(f),0)
}

// A material whose mask arrives after entities that give it values by name
// were drawn with it: what each instance holds of the row in place of it
// takes the mask too, whether it gave its values before the mask arrived or
// in a frame between.
@(test)
values_an_instance_holds_of_a_row_take_a_mask_that_arrives_later :: proc(t:^testing.T) {
    device:=shared_device.take_or_skip(t,hardware_rt=false)
    if device==nil {return}
    root:=base.test_folder(t,"held-arrivals")
    if root=="" {return}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    SIZE :: 256
    mips:=make([dynamic][]u8,context.temp_allocator)
    for side:=SIZE;;side/=2 {
        level:=make([]u8,side*side*4,context.temp_allocator)
        for &value in level {value=200}
        append(&mips,level)
        if side==1 {break}
    }
    mask,leaf:=base.Asset_Id{0x6d61736b,1},base.Asset_Id{0x6c656166,1}
    testing.expect_value(t,asset.texture_save(fmt.tprintf("%s/mask.tex",root),&types,{id=mask,width=SIZE,height=SIZE,format=.RGBA8,mips=mips[:]}),asset.Error.None)
    info:=asset.MATERIAL_DEFAULTS
    info.alpha_mode=.Mask
    info.maps.mask.texture=mask
    testing.expect_value(t,asset.material_save(fmt.tprintf("%s/leaf.mat",root),&types,{id=leaf,info=info}),asset.Error.None)
    f:=new(Sync_Fixture);defer free(f)
    if !testing.expect(t,gpu.renderer_init(&f.renderer,{device=device,width=64,height=64}),f.renderer.error) {return}
    defer gpu.renderer_destroy(&f.renderer)
    if !testing.expect(t,host.assets_init(&f.assets,{root=root,capacity=64,renderer=&f.renderer})) {return}
    defer host.assets_destroy(&f.assets)
    f.app.assets,f.app.renderer=&f.assets,&f.renderer
    defer host.extras_free(&f.app.extras)
    if !test_world_init(t,&f.world) {return}
    defer test_world_destroy(&f.world)
    defer render_sync_free(&f.sync)
    defer host.app_assets_releases_stop(&f.app)
    defer host.app_textures_stream_stop(&f.app)
    f.assets.arrive=true
    values:=MATERIAL_VALUES_DEFAULT
    values.count,values.slots[0],values.names[0],values.values[0]=1,0,base.name_hash("roughness"),{0.3,0,0,0}
    first,late:=core.create(&f.world.entities),core.create(&f.world.entities)
    for e,i in ([]core.Entity{first,late}) {
        place:=core.World_Transform{transform={position={f32(i)*2,0,0},rotation=1,scale=1},previous={position={f32(i)*2,0,0},rotation=1,scale=1}}
        core.add(&f.world.worlds,e,place)
        core.add(&f.world.meshes,e,Mesh_Renderer{material=leaf,shape=.Cube,shadows=true})
    }
    core.add(&f.world.values,first,values)
    // The mask word of the row an instance holds in place of the table's, and that of the table.
    MASK_WORD :: int(offset_of(gpu.Gpu_Material_Row,textures)/4)+int(asset.Material_Map_Kind.Mask)
    held :: proc(f:^Sync_Fixture,e:core.Entity) -> (word,table:u32,ok:bool) {
        s:=&f.renderer.scene
        at:=instance_of(&f.sync,e)
        if at<0 || s.instances[at].material_values==0 {return}
        block:=s.indices[s.instances[at].material_values-1:]
        slots,rows:=int(block[0]>>abi.INSTANCE_SLOTS_SHIFT),int(block[0]&(1<<abi.INSTANCE_SLOTS_SHIFT-1))
        if rows==0 {return}
        row:=block[abi.INSTANCE_VALUES_HEADER+slots:][:abi.INSTANCE_ROW_WORDS]
        return row[1+MASK_WORD],(cast([^]u32)&s.materials[row[0]])[MASK_WORD],true
    }
    sync_frame(f)
    if !testing.expect(t,host.assets_arriving(&f.assets,mask),"its mask arrives") {return}
    before,_,holds:=held(f,first)
    testing.expect(t,holds,"the instance holds the row with its roughness")
    core.add(&f.world.values,late,values)
    sync_frame(f)
    for _ in 0..<8 {
        if !host.assets_arriving(&f.assets,mask) {break}
        f.app.stats.frames+=1
        host.app_textures_stream(&f.app)
    }
    if !testing.expect(t,!host.assets_arriving(&f.assets,mask),"it arrived") {return}
    sync_frame(f)
    for e in ([]core.Entity{first,late}) {
        word,table,ok:=held(f,e)
        testing.expect(t,ok && word==table && word!=before,"what the instance holds of the row has the mask the table has")
    }
}

// A Viewmodel under the body of a local player marks its meshes as the
// viewmodel of that player's slot, which no ray meets, and gives the
// renderer its field of view; the body stays in the rays. Without the body,
// or without the Viewmodel, they are ordinary meshes.
@(test)
a_viewmodel_under_a_local_body_marks_its_meshes :: proc(t:^testing.T) {
    f:=new(Sync_Fixture);defer free(f)
    if !sync_fixture_init(t,f) {return}
    defer sync_fixture_destroy(f)
    body,rifle,hand:=sync_cube(f,0),sync_cube(f,1),sync_cube(f,2)
    core.add(&f.world.parents,rifle,core.Parent{entity=body})
    core.add(&f.world.parents,hand,core.Parent{entity=rifle})
    core.add(&f.world.viewmodels,rifle,Viewmodel{fov=1})
    s:=&f.renderer.scene
    flags :: proc(f:^Sync_Fixture,e:core.Entity) -> u32 {return f.renderer.scene.instances[instance_of(&f.sync,e)].meta.w}
    word :: proc(f:^Sync_Fixture,e:core.Entity) -> u32 {return f.renderer.scene.instances[instance_of(&f.sync,e)].meta.x}
    mask :: proc(f:^Sync_Fixture,e:core.Entity) -> u32 {return f.renderer.scene.hw_instances[instance_of(&f.sync,e)].mask_flags&255}
    sync_frame(f)
    for e in ([]core.Entity{body,rifle,hand}) {testing.expect(t,flags(f,e)&gpu.INSTANCE_FLAG_OWNED==0 && word(f,e)&gpu.INSTANCE_VIEWMODEL==0 && mask(f,e)!=0,"without a local body nothing is marked")}
    testing.expect_value(t,s.viewmodels,[gpu.OWNER_SLOTS]f32{})

    bodies:=View_Bodies{bodies={1=body}}
    sync_frame(f,bodies=&bodies)
    testing.expect(t,word(f,body)&gpu.INSTANCE_VIEWMODEL==0 && flags(f,body)&gpu.INSTANCE_FLAG_OWNED!=0 && mask(f,body)!=0,"the body is in the rays")
    for e in ([]core.Entity{rifle,hand}) {
        testing.expect(t,word(f,e)&gpu.INSTANCE_VIEWMODEL!=0 && flags(f,e)>>gpu.INSTANCE_OWNER_SHIFT&3==1,"the viewmodel and what hangs from it are of slot 1")
        testing.expect_value(t,mask(f,e),u32(0))
    }
    testing.expect_value(t,s.viewmodels,[gpu.OWNER_SLOTS]f32{0,1,0,0})
    core.edit(&f.world.viewmodels,rifle).fov=0.5
    sync_frame(f,bodies=&bodies)
    testing.expect_value(t,s.viewmodels[1],f32(0.5))
    core.remove(&f.world.viewmodels,rifle)
    sync_frame(f,bodies=&bodies)
    testing.expect_value(t,s.viewmodels,[gpu.OWNER_SLOTS]f32{})
    testing.expect(t,word(f,rifle)&gpu.INSTANCE_VIEWMODEL==0 && mask(f,rifle)!=0,"without its Viewmodel it is of the body")
}

// The place of the world a viewmodel's point shows at: on the axis of the
// view it is the point itself, and off it the world place lies on the ray of
// the world's field of view through the same pixel, at the same depth.
@(test)
the_world_place_of_a_viewmodel_point_is_on_the_ray_of_its_pixel :: proc(t:^testing.T) {
    view:=core.VIEW_DEFAULT
    view.position,view.rotation,view.fov={1,2,3},mm.quat_axis_angle({0,1,0},0.5),100*mm.RAD_PER_DEG
    viewmodel:=Viewmodel{fov=60*mm.RAD_PER_DEG}
    ahead:=view.position+mm.quat_rotate(view.rotation,[3]f32{0,0,-0.5})
    testing.expect(t,linalg.length(viewmodel_world_place(view,viewmodel,ahead)-ahead)<1e-5)
    // A muzzle 0.1 right and 0.05 down at 0.5 ahead.
    eye:=[3]f32{0.1,-0.05,-0.5}
    world:=mm.quat_rotate(mm.quat_inverse(view.rotation),viewmodel_world_place(view,viewmodel,view.position+mm.quat_rotate(view.rotation,eye))-view.position)
    pixel :: proc(p:[3]f32,fov:f32) -> [2]f32 {return {p.x,p.y}/(-p.z*math.tan(fov*0.5))}
    testing.expect(t,linalg.length(pixel(world,view.fov)-pixel(eye,viewmodel.fov))<1e-5,"the same pixel")
    testing.expect(t,abs(world.z-eye.z)<1e-6,"the same depth")
}

@(test)
a_generated_mesh_keeps_the_object_and_appearance_of_the_rows_it_replaces :: proc(t:^testing.T) {
    f:=new(Sync_Fixture);defer free(f)
    if !sync_fixture_init(t,f) {return}
    defer sync_fixture_destroy(f)
    w,s:=&f.world,&f.renderer.scene
    e:=sync_cube(f,2)
    look:=Material_Values{color={0,1,0,1},emission={2,0,0}}
    core.add(&w.values,e,look)
    sync_frame(f)
    before:=given(t,s);defer delete(before)
    core.remove(&w.meshes,e)
    core.remove(&w.values,e)
    core.add(&w.generated,e,Generated_Mesh{renderer=MESH_RENDERER_DEFAULT,values=look})
    sync_frame(f)
    after:=given(t,s);defer delete(after)
    same(t,before,after,"the generated drawing replaces the authored one")
    testing.expect_value(t,sync_frame(f),0)
    core.edit(&w.generated,e).renderer.shadows=false
    testing.expect_value(t,sync_frame(f),1)
    testing.expect(t,s.instances[0].meta.x&gpu.INSTANCE_UNSHADOWED!=0)
    core.disable(&w.generated,e)
    sync_frame(f)
    testing.expect_value(t,drawn_count(&f.renderer),0)
    core.enable(&w.generated,e)
    sync_frame(f)
    testing.expect_value(t,drawn_count(&f.renderer),1)
    core.remove(&w.generated,e)
    sync_frame(f)
    testing.expect_value(t,drawn_count(&f.renderer),0)
}
