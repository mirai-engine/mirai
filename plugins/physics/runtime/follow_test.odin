package physics

import "core:math/linalg"
import "core:testing"
import "mirai:core"
import mm "mirai:std/math"
import sim "plugins:physics/runtime/sim"

// A character a following pose target leads (a shown replica of the network)
// is where the target says after every step: its own move and a box in its
// way do not take it elsewhere.
@(test)
a_following_target_leads_a_character_where_it_says :: proc(t:^testing.T) {
    f:Physics_Test
    if !physics_test_init(t,&f) {return}
    defer physics_test_destroy(&f)
    e:=core.create(&f.entities)
    core.add(&f.transforms,e,core.Transform{{0,1,0},1,{1,1,1}})
    core.add(&f.colliders,e,collider_character())
    core.add(&f.characters,e,character_default())
    // It walks to +X by its move, and a box stands on the way of the target.
    core.add(&f.moves,e,Character_Move{value={ground={velocity={5,0,0},force=1e4},air={velocity={5,0,0},force=1e4}}})
    physics_test_box(&f,{0.6,1,-1},{0.2,1,0.2},RIGID_BODY_DYNAMIC)
    core.add(&f.replicas,e,core.Pose_Target{follow=true,placed=1,position={0,1,0},rotation=1,scale={1,1,1}})
    physics_test_step(&f)
    for tick in 0..<60 {
        // The target goes to -Z at 1.5 m/s, through the box.
        goal:=[3]f32{0,1,-f32(tick+1)*1.5/60}
        core.add(&f.replicas,e,core.Pose_Target{follow=true,placed=1,position=goal,rotation=1,scale={1,1,1},linear={0,0,-1.5}})
        physics_test_settle(&f)
        physics_pose_targets(&f.state,core.read(&f.replicas),&f.transforms,core.read(&f.parents),core.read(&f.rigids),core.read(&f.characters))
        physics_test_step(&f)
        at:=physics_test_pose(&f,e).position
        if !testing.expectf(t,linalg.distance(at,goal)<1e-3,"tick %d: at %v and not at the target %v",tick,at,goal) {return}
    }
    l:=link_find(&f.state,e)
    testing.expect(t,l!=nil && linalg.distance(sim.body_linear_velocity(&f.state.world,sim.character_body(&f.state.world,l.character)),[3]f32{0,0,-1.5})<1e-3,"with the velocity of the target")

    // Without the target it walks by its move again.
    core.remove(&f.replicas,e)
    physics_test_settle(&f)
    physics_pose_targets(&f.state,core.read(&f.replicas),&f.transforms,core.read(&f.parents),core.read(&f.rigids),core.read(&f.characters))
    before:=physics_test_pose(&f,e).position
    for _ in 0..<10 {physics_test_step(&f)}
    testing.expect(t,physics_test_pose(&f,e).position.x>before.x+0.3,"it walks again")
}

// A sphere at the displayed pivot travels parallel to a compound wall, or
// toward it. The tick wall already occupies that pivot at alpha zero.
@(test)
a_drawn_sphere_meets_each_body_at_its_own_sample :: proc(t:^testing.T) {
    f:=new(Physics_Test)
    defer free(f)
    if !physics_test_init(t,f) {return}
    defer physics_test_destroy(f)
    cabin:=core.create(&f.entities)
    core.add(&f.transforms,cabin,core.Transform{{31.148859,0,0},1,1})
    core.add(&f.rigids,cabin,RIGID_BODY_KINEMATIC)
    wall:=physics_test_box(f,{-6,0,0},{0.05,2,10})
    core.add(&f.parents,wall,core.Parent{entity=cabin})
    physics_test_box(f,{25.148777,0,-2},{0.04,1,0.05})
    other:=physics_test_box(f,{29,0,2},{0.1,1,0.05},RIGID_BODY_KINEMATIC)
    untracked:=physics_test_box(f,{33,0,2},{0.1,1,0.05},RIGID_BODY_DYNAMIC)
    turn:=core.create(&f.entities)
    core.add(&f.transforms,turn,core.Transform{{40,0,0},1,1})
    core.add(&f.rigids,turn,RIGID_BODY_KINEMATIC)
    panel:=physics_test_box(f,{3,0,0},{0.05,1,0.05})
    core.add(&f.parents,panel,core.Parent{entity=turn})
    physics_test_step(f,0)
    for e in ([3]core.Entity{cabin,other,turn}) {
        pose:=core.to_math(physics_test_pose(f,e))
        previous:=pose
        switch e {
        case cabin: previous.position.x-=0.349964
        case other: previous.position.x=21.647518
        case turn: previous.rotation=mm.quat_axis_angle({0,1,0},-mm.PI/2)
        }
        core.add(&f.worlds,e,core.World_Transform{pose,previous})
    }
    physics_test_settle(f)
    q:=query_of(&f.state) or_else core.World_Query{}
    if !testing.expect(t,q.sweep_drawn!=nil) {return}
    before:=sim.world_hash(&f.state.world)
    for alpha in ([3]f32{0,0.5,1}) {
        sample:=core.World_Sample{worlds=core.read(&f.worlds),alpha=alpha}
        pivot:=mm.Vec3{25.148777+0.349964*alpha,0,0}
        cases:=[]struct{name:string,from,delta:mm.Vec3,ignore:core.Entity,hit:bool,distance:f32}{
            {"along the wall",pivot,{0,0,3.8},other,false,0},
            {"toward the wall",pivot,{-1,0,0},core.NONE,true,0.1},
            {"static crossing",pivot,{0,0,-3.8},core.NONE,alpha<1,alpha==0?1.75:1.802},
            {"independent crossing",pivot,{0,0,3.8},core.NONE,alpha==0.5,1.75},
            {"body without a row",{33,0,0},{0,0,3.8},core.NONE,true,1.75},
            {"own body",{33,0,0},{0,0,3.8},untracked,false,0},
            {"turning panel",{42.12132,0,0},{0,0,3.8},core.NONE,alpha==0.5,1.851},
        }
        for c in cases {
            at,hit:=q.sweep_drawn(q.user,&sample,c.from,c.from+c.delta,0.2,c.ignore)
            distance:=at*linalg.length(c.delta)
            testing.expectf(t,hit==c.hit && (!hit || abs(distance-c.distance)<0.01),
                            "%s at %v: hit %v after %v m",c.name,alpha,hit,distance)
        }
        testing.expect_value(t,sample.prepared,alpha<1)
    }
    // A jump has already carried previous to the destination.
    placed:=core.edit(&f.worlds,other)
    placed.previous=placed.transform
    halfway:=core.World_Sample{worlds=core.read(&f.worlds),alpha=0.5}
    _,turned:=q.sweep_drawn(q.user,&halfway,{42.12132,0,0},{42.12132,0,3.8},0.2,core.NONE)
    testing.expect(t,turned,"the rotating panel reaches beyond its tick bounds")
    for x in ([2]f32{25.323759,29}) {
        _,hit:=q.sweep_drawn(q.user,&halfway,{x,0,0},{x,0,3.8},0.2,core.NONE)
        testing.expect_value(t,hit,x==29)
    }
    tick,hit:=q.probe(q.user,{25.148777,0,0},{0,0,1},3.8,0.2,core.NONE,~u32(0))
    testing.expect(t,hit && tick.entity==cabin && tick.distance==0)
    testing.expect_value(t,sim.world_hash(&f.state.world),before)
}
