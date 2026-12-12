package physics_editor

import "core:testing"
import "mirai:core"
import erender "mirai:engine/render"
import "mirai:host"
import phys "plugins:physics/runtime"
import sim "plugins:physics/runtime/sim"

@(private)
@(test_world)
Collision_View_Test_World :: struct {
    using world:Test_World,
    physics:phys.Physics_State,
    settings:phys.Collision_Settings,
    worlds:core.Table(core.World_Transform),
    frame:core.Frame_Time,
}

@(test)
collision_capture_draws_an_offset_shape_at_the_frame_sample :: proc(t:^testing.T) {
    world:Collision_View_Test_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    desc:=sim.world_desc_default()
    desc.body_capacity,desc.shape_capacity,desc.contact_capacity,desc.joint_capacity=16,16,64,4
    if !testing.expect(t,sim.world_init(&world.physics.world,desc)) {return}
    world.physics.ready=true
    e:=core.create(&world.entities)
    core.add(&world.worlds,e,{previous={rotation=1,scale=1},
        transform={position={4,0,0},rotation=1,scale=1}})
    test_world_settle(&world)
    body:=sim.body_create(&world.physics.world,{type=.Kinematic,position={4,0,0},rotation=1})
    sim.shape_create(&world.physics.world,body,{geometry=sim.Box{{0.5,1,1}},user_data=u64(e),
        transform={{2,0,0},1},filter={layers=1,block=0xffffffff}})
    for alpha in ([3]f32{0,0.25,1}) {
        world.frame.alpha=alpha
        vertices:[24]erender.Debug_Vertex
        lines:=erender.debug_lines_make(vertices[:])
        collision_capture_draw(nil,test_world_ref(&world),&lines)
        testing.expect_value(t,lines.count,24)
        for vertex in vertices {testing.expect_value(t,abs(vertex.position.x-(2+4*alpha)),f32(0.5))}
    }
}

// The Collision mode draws the shapes of the layers asked for, hidden behind
// the scene, and makes its lines again only when the physics moves on.
@(test)
collision_view_draws_the_layers_asked_for_and_keeps_its_lines_while_physics_stays :: proc(t:^testing.T) {
    world:Collision_View_Test_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    desc:=sim.world_desc_default()
    desc.body_capacity,desc.shape_capacity,desc.contact_capacity,desc.joint_capacity=16,16,64,4
    if !testing.expect(t,sim.world_init(&world.physics.world,desc)) {return}
    world.physics.ready=true
    body:=sim.body_create(&world.physics.world,{type=.Static,rotation=1})
    sim.shape_create(&world.physics.world,body,{geometry=sim.Box{{0.5,0.5,0.5}},filter={layers=1,block=0xffffffff}})
    view:Collision_View
    defer collision_view_free(&view)
    app:host.App
    w:=test_world_ref(&world)
    lines_of :: proc(app:^host.App) -> int {
        count:=0
        for lines in app.extras.debug[:app.extras.debug_count] {count+=lines.count/2}
        app.extras.debug_count=0
        return count
    }
    collision_view_draw(&view,w,~sim.Collision_Layers(0),&app.extras)
    testing.expect_value(t,lines_of(&app),12)
    testing.expect(t,app.extras.debug[0].depth_test,"hidden behind the scene")
    collision_view_draw(&view,w,2,&app.extras)
    testing.expect_value(t,lines_of(&app),0)
    // A shape added without a step of the physics shows when the physics moves on.
    sim.shape_create(&world.physics.world,body,{geometry=sim.Box{{0.5,0.5,0.5}},transform={{2,0,0},1},filter={layers=2,block=0xffffffff}})
    collision_view_draw(&view,w,2,&app.extras)
    testing.expect_value(t,lines_of(&app),0)
    world.physics.world.tick+=1
    collision_view_draw(&view,w,2,&app.extras)
    testing.expect_value(t,lines_of(&app),12)
    collision_view_draw(&view,w,~sim.Collision_Layers(0),&app.extras)
    testing.expect_value(t,lines_of(&app),24)
}
