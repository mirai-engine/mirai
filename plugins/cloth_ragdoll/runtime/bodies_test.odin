package cloth_ragdoll

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "core:testing"
import "mirai:core"
import "mirai:std/base"
import mm "mirai:std/math"
import anim "plugins:animation/runtime"
import cloth "plugins:cloth/runtime"
import phys "plugins:physics/runtime"
import ragdoll "plugins:ragdoll/runtime"

@(private)
@(test_world)
Bodies_World :: struct {
    using world:Test_World,
    transforms:core.Table(core.Transform),
    parents:core.Table(core.Parent),
    cloths:core.Table(cloth.Cloth),
    lists:core.Table(cloth.Cloth_Colliders),
    ragdolls:core.Table(ragdoll.Ragdoll),
    bones:core.Table(ragdoll.Ragdoll_Bone),
    colliders:core.Table(phys.Collider),
    playback:anim.Playback,
}

// A world and what the application keeps for it.
@(private)
Bodies_Test :: struct {
    using w:Bodies_World,
    seen:Cloth_Bodies_Seen,
    bodies:cloth.Cloth_Bodies,
    problems:core.Problems,
}

@(private="file")
bodies_step :: proc(w:^Bodies_Test) {
    test_world_settle(&w.w)
    cloth_ragdoll_bodies(core.read(&w.cloths),core.read(&w.lists),&w.bodies,core.read(&w.ragdolls),core.read(&w.bones),core.read(&w.colliders),
        core.read(&w.transforms),core.read(&w.parents),core.ref(&w.playback),{},&w.seen,&w.problems)
}

@(private="file")
rig_play :: proc(t:^testing.T,w:^Bodies_Test,rig:core.Entity,bound:u64,names:[]string) -> bool {
    state:=anim.Playing{entity=rig,bound=bound,seen=1,pose_ready=true}
    state.parents=make([]i32,len(names))
    state.targets=make([]u64,len(names))
    state.rest=make([]mm.Transform,len(names))
    for name,i in names {state.parents[i],state.targets[i],state.rest[i]=i32(i)-1,base.name_hash(name),mm.TRANSFORM_IDENTITY}
    state.aliases=slice.clone(state.targets)
    if !testing.expect(t,anim.playing_pose_resize(&state,len(names))) {anim.playing_free(&state);return false}
    if len(w.playback.states)>0 {
        anim.playing_free(&w.playback.states[0])
        w.playback.states[0]=state
    } else {
        append(&w.playback.states,state)
        resize(&w.playback.rows,core.entity_index(rig)+1)
        w.playback.rows[core.entity_index(rig)]=1
    }
    return true
}

// A cloth under a rig with a Ragdoll that lists no colliders takes the capsules and spheres of the
// bodies of that rig, on their bones; a list, even an empty one, is what it meets; nothing is made again,
// nor allocated, while nothing changes, and a skeleton bound again moves the rows.
@(test)
a_cloth_takes_the_bodies_of_the_ragdoll_it_hangs_from :: proc(t:^testing.T) {
    w:=new(Bodies_Test)
    defer free(w)
    if !test_world_init(t,&w.w) {return}
    defer test_world_destroy(&w.w)
    defer {cloth_bodies_seen_free(&w.seen);cloth.cloth_bodies_free(&w.bodies)}
    w.playback.frame=1
    rig,skirt,cape,flag:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    for e in ([4]core.Entity{rig,skirt,cape,flag}) {core.add(&w.transforms,e,core.Transform{{},1,1})}
    for e in ([2]core.Entity{skirt,cape}) {core.add(&w.parents,e,core.Parent{entity=rig})}
    for e in ([3]core.Entity{skirt,cape,flag}) {core.add(&w.cloths,e,cloth.CLOTH_DEFAULT)}
    core.add(&w.lists,cape,cloth.Cloth_Colliders{})
    core.add(&w.ragdolls,rig,ragdoll.RAGDOLL_DEFAULT)
    turned:=mm.quat_axis_angle({0,0,1},math.PI/2)
    sensor:=phys.collider_sphere(1)
    phys.collision_custom(&sensor,1,phys.COLLISION_LAYERS_ALL,sensor=true)
    shapes:=[?]struct {bone:string,collider:phys.Collider,offset:mm.Transform}{
        {"thigh",phys.collider_capsule(0.1,0.2),{{0,0.3,0},turned,1}},
        {"head",phys.collider_sphere(0.15),mm.TRANSFORM_IDENTITY},
        {"chest",phys.collider_box({0.2,0.2,0.1}),mm.TRANSFORM_IDENTITY},
        {"head",sensor,mm.TRANSFORM_IDENTITY},
    }
    for shape in shapes {
        body:=core.create(&w.entities)
        core.add(&w.transforms,body,core.Transform{{5,5,5},1,1})
        core.add(&w.colliders,body,shape.collider)
        bone:=ragdoll.RAGDOLL_BONE_DEFAULT
        bone.rig,bone.bone,bone.offset=rig,anim.bone_ref(shape.bone),shape.offset
        core.add(&w.bones,body,bone)
    }
    bodies_step(w)
    testing.expect(t,core.entity_map_get(&w.bodies.cloths,skirt)==nil && w.seen.waiting,"a rig without its skeleton is waited for")
    if !rig_play(t,w,rig,1,{"actor","chest","thigh","head"}) {return}
    bodies_step(w)
    found:=core.entity_map_get(&w.bodies.cloths,skirt)
    if !testing.expect(t,found!=nil && found.count==2 && !w.seen.waiting) {return}
    thigh,head:=found.items[0],found.items[1]
    testing.expect(t,thigh.bone==1 && thigh.kind==.Capsule && thigh.radius==0.1 && thigh.anchor=={0,0.3,0})
    testing.expect(t,linalg.distance(thigh.point_a,[3]f32{0.2,0,0})<1e-5 && linalg.distance(thigh.point_b,[3]f32{-0.2,0,0})<1e-5)
    testing.expect(t,head.bone==2 && head.kind==.Sphere && head.radius==0.15 && head.point_a=={})
    testing.expect(t,core.entity_map_get(&w.bodies.cloths,cape)==nil && core.entity_map_get(&w.bodies.cloths,flag)==nil,"one that lists none, and one of no rig")

    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    {
        context.allocator=mem.tracking_allocator(&tracker)
        for _ in 0..<8 {bodies_step(w)}
    }
    testing.expect_value(t,tracker.total_allocation_count,0)

    if !rig_play(t,w,rig,2,{"actor","chest","spine","thigh","head"}) {return}
    bodies_step(w)
    found=core.entity_map_get(&w.bodies.cloths,skirt)
    testing.expect(t,found!=nil && found.count==2 && found.items[0].bone==2 && found.items[1].bone==3)
    core.add(&w.lists,skirt,cloth.Cloth_Colliders{})
    core.remove(&w.lists,cape)
    bodies_step(w)
    testing.expect(t,core.entity_map_get(&w.bodies.cloths,skirt)==nil && core.entity_map_get(&w.bodies.cloths,cape)!=nil)
    testing.expect_value(t,w.problems.count,0)
}

// A body as large in the world as its scale makes it, in the metres of a cloth that is scaled itself.
@(test)
a_body_is_as_large_for_a_cloth_as_in_the_world :: proc(t:^testing.T) {
    capsule:=phys.collider_capsule(0.1,0.2)
    capsule.center={0,0.5,0}
    for c in ([?]struct {body,cloth:f32,radius,from,to:f32}{{1,1,0.1,0.3,0.7},{2,1,0.2,0.6,1.4},{2,2,0.1,0.3,0.7},{1,0.5,0.2,0.6,1.4}}) {
        made,ok:=body_collider(capsule,c.body,mm.TRANSFORM_IDENTITY,c.cloth)
        testing.expectf(t,ok && abs(made.radius-c.radius)<1e-6 && abs(made.point_a.y-c.from)<1e-6 && abs(made.point_b.y-c.to)<1e-6,"%v: %v",c,made)
    }
    _,flat:=body_collider(capsule,1,mm.TRANSFORM_IDENTITY,0)
    _,none:=body_collider(phys.collider_sphere(0),1,mm.TRANSFORM_IDENTITY,1)
    testing.expect(t,!flat && !none)
}
