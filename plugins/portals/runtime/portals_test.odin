package portals

import "core:math"
import "core:math/linalg"
import "core:testing"
import "mirai:core"
import inp "mirai:engine/input"
import erender "mirai:engine/render"
import scene "mirai:engine/scene"
import "mirai:host"
import phys "plugins:physics/runtime"
import "mirai:std/base"
import mm "mirai:std/math"

@(private="file")
near :: proc(a,b:[3]f32) -> bool {return linalg.length(a-b)<1e-3}

@(test)
what_walks_into_a_portal_walks_out_of_its_exit :: proc(t:^testing.T) {
    // A door that faces +X and one, far away, that faces +Z.
    entrance:=mm.Transform{{-12,2.3,0},mm.quat_axis_angle({0,1,0},math.PI/2),{3.3,4.6,1}}
    exit:=mm.Transform{{200,2.3,-12},1,{3.3,4.6,1}}
    through:=through_of(entrance,exit)
    testing.expect(t,through.scale==[3]f32{1,1,1})
    // A metre in front of one is a metre behind the other, and its left stays its left.
    testing.expect(t,near(mm.transform_point(through,{-11,2.3,0}),{200,2.3,-13}))
    testing.expect(t,near(mm.transform_point(through,{-12,1,1}),{201,1,-12}))
    // Who walks in walks out, and up stays up.
    testing.expect(t,near(mm.quat_rotate(through.rotation,[3]f32{-1,0,0}),{0,0,1}))
    testing.expect(t,near(mm.quat_rotate(through.rotation,[3]f32{0,1,0}),{0,1,0}))
    // The way back undoes it.
    back:=through_of(exit,entrance)
    testing.expect(t,near(mm.transform_point(back,mm.transform_point(through,{-9,0.5,1.2})),{-9,0.5,1.2}))
}

@(test)
a_crossing_is_a_way_into_the_opening_from_its_front :: proc(t:^testing.T) {
    portal:=mm.Transform{{0,2,0},1,{2,4,1}}
    share,crossed:=crosses(portal,false,{0.5,2,0.3},{0.5,2,-0.1})
    testing.expect(t,crossed && abs(share-0.75)<1e-4)
    // From behind, beside the opening, and short of the plane, nothing crosses.
    _,crossed=crosses(portal,false,{0.5,2,-0.3},{0.5,2,0.1})
    testing.expect(t,!crossed)
    _,crossed=crosses(portal,false,{1.2,2,0.3},{1.2,2,-0.1})
    testing.expect(t,!crossed)
    _,crossed=crosses(portal,false,{0,2,0.3},{0,2,0})
    testing.expect(t,!crossed,"a point that stops on the plane has not gone in")
    // Leaving the plane inwards has.
    _,crossed=crosses(portal,false,{0,2,0},{0,2,-0.01})
    testing.expect(t,crossed)
    // The corner of the square is outside the ellipse inside it.
    _,crossed=crosses(portal,false,{0.9,3.8,0.1},{0.9,3.8,-0.1})
    testing.expect(t,crossed)
    _,crossed=crosses(portal,true,{0.9,3.8,0.1},{0.9,3.8,-0.1})
    testing.expect(t,!crossed)
    // A portal turned and without size.
    turned:=mm.Transform{{5,0,5},mm.quat_axis_angle({0,1,0},math.PI),{2,2,1}}
    _,crossed=crosses(turned,false,{5,0,4.5},{5,0,5.5})
    testing.expect(t,crossed)
    _,crossed=crosses({{0,0,0},1,{0,2,1}},false,{0,0,1},{0,0,-1})
    testing.expect(t,!crossed)
}

@(test)
the_hole_of_an_opening_goes_through_its_wall_and_its_frame_lines_it :: proc(t:^testing.T) {
    // An opening of 1.2 by 2.2 m that faces +X, 2 cm in front of a wall 30 cm thick.
    portal:=mm.Transform{{3,1.1,0},mm.quat_axis_angle({0,1,0},math.PI/2),{1.2,2.2,1}}
    hole:=hole_box(portal,0.32)
    inside :: proc(box:phys.Cut_Box,p:[3]f32) -> bool {
        local:=mm.quat_rotate(conj(box.rotation),p-box.center)
        return abs(local.x)<=box.half.x && abs(local.y)<=box.half.y && abs(local.z)<=box.half.z
    }
    // From the face of the wall to its back, across the opening and its frame; not the wall beyond.
    testing.expect(t,inside(hole,{2.98,1.1,0}) && inside(hole,{2.7,1.1,0}) && inside(hole,{2.9,0,0.6+RIM_WIDTH*0.5}))
    testing.expect(t,!inside(hole,{2.9,1.1,0.6+RIM_WIDTH+0.05}) && !inside(hole,{2.6,1.1,0}) && !inside(hole,{3.05,1.1,0}))
    // The frame fills what the hole takes of the wall beside the opening, and nothing of the opening.
    for box in rim_boxes(portal.scale.xy,0.02,0.32) {
        testing.expect(t,abs(box.center.z+0.17)<1e-5 && abs(box.half.z-0.15)<1e-5)
        low,high:=box.center-box.half,box.center+box.half
        clear:=high.x<=-0.6+1e-5 || low.x>=0.6-1e-5 || high.y<=-1.1+1e-5 || low.y>=1.1-1e-5
        testing.expectf(t,clear,"a box of the frame reaches into the opening: %v",box)
        testing.expect(t,low.x>=-0.6-RIM_WIDTH-1e-5 && high.x<=0.6+RIM_WIDTH+1e-5 && low.y>=-1.1-RIM_WIDTH-1e-5 && high.y<=1.1+RIM_WIDTH+1e-5)
    }
    // A sphere reaches into the opening when it crosses its plane within the square.
    _,reaches:=reaches_into(portal,{3.2,1.1,0.5},0.3)
    testing.expect(t,reaches)
    _,reaches=reaches_into(portal,{3.4,1.1,0},0.3)
    testing.expect(t,!reaches,"in front of it")
    _,reaches=reaches_into(portal,{3.1,1.1,1.5},0.3)
    testing.expect(t,!reaches,"beside it")
}

@(test)
a_character_that_falls_into_the_floor_comes_out_of_a_wall_upright_and_in_front_of_it :: proc(t:^testing.T) {
    // A portal on the floor whose top faces the way the player looked, and one in a wall that faces +X.
    floor:=mm.Transform{{0,0.02,0},mm.quat_axis_angle({1,0,0},-math.PI/2),{1.2,2.2,1}}
    wall:=mm.Transform{{10.02,1.1,0},mm.quat_axis_angle({0,1,0},math.PI/2),{1.2,2.2,1}}
    through:=through_of(floor,wall)
    capsule:=[3]f32{0.3,0.6,0}
    collider:=phys.collider_character(0.3,1.8)
    testing.expect(t,near(collider.size,capsule))
    // The eyes reach the floor looking down.
    placed:=mm.Transform{{0,-1.6,0},1,{1,1,1}}
    feet,yaw:=character_through(through,wall,placed,{0,1.6,0},{0,-1,0},collider)
    // It looks out of the wall, stands no lower than the opening and wholly in front of it.
    testing.expectf(t,abs(yaw+math.PI/2)<1e-3,"yaw %v",yaw)
    testing.expectf(t,feet.y>=-0.01,"feet %v",feet)
    testing.expectf(t,feet.x>=10.02+0.3,"feet %v",feet)
    // A wall to wall portal keeps the eyes where the portal takes them.
    other:=mm.Transform{{-5,1.1,3},1,{1.2,2.2,1}}
    feet,yaw=character_through(through_of(wall,other),other,mm.Transform{{10.05,0,0.2},mm.quat_axis_angle({0,1,0},-math.PI/2),{1,1,1}},{0,1.6,0},{-1,0,0},collider)
    testing.expect(t,near(feet+[3]f32{0,1.6,0},mm.transform_point(through_of(wall,other),{10.05,1.6,0.2})))
}

@(test)
a_mirror_sends_what_is_in_front_of_it_as_far_behind :: proc(t:^testing.T) {
    // A face at x = 2 that looks towards +x.
    m:=reflection({1,0,0,-2})
    testing.expect_value(t,m*[4]f32{5,1,-3,1},[4]f32{-1,1,-3,1})
    // What is on the face stays where it is, and a direction along it keeps its way.
    testing.expect_value(t,m*[4]f32{2,7,4,1},[4]f32{2,7,4,1})
    testing.expect_value(t,m*[4]f32{0,1,0,0},[4]f32{0,1,0,0})
    testing.expect_value(t,m*[4]f32{1,0,0,0},[4]f32{-1,0,0,0})
    // Mirroring twice gives the world back, and it turns the world inside out once.
    twice:=m*m
    for row in 0..<4 {
        for column in 0..<4 {testing.expect(t,abs(twice[row,column]-(row==column?1:0))<1e-5)}
    }
    testing.expect(t,abs(linalg.determinant(m)+1)<1e-5)
    // A tilted face keeps distances, and what is in front of it goes as far behind.
    normal:=linalg.normalize([3]f32{1,2,-0.5})
    tilted:=reflection({normal.x,normal.y,normal.z,0.75})
    a,b:=[4]f32{3,-1,2,1},[4]f32{-4,0.5,6,1}
    testing.expect(t,abs(linalg.length((tilted*a-tilted*b).xyz)-linalg.length((a-b).xyz))<1e-4)
    testing.expect(t,abs(linalg.dot(normal,(tilted*a).xyz)+0.75+linalg.dot(normal,a.xyz)+0.75)<1e-4)
}

// Far from the centre of the world, the gates a view gets relative to the
// origin the renderer draws from find the opening and carry what crosses it
// as the world does, a mirror by its reflection; a light behind a gate moves
// with the origin, the sun does not.
@(test)
gates_go_to_the_shaders_relative_to_the_origin :: proc(t:^testing.T) {
    state:Portals_Gpu
    entrance:=mm.Transform{{-18000.5,2.3,9000.25},mm.quat_axis_angle({0,1,0},math.PI/2),{3.3,4.6,1}}
    exit:=mm.Transform{{-17800,2.3,9100},1,{1,1,1}}
    mirror:=mm.Transform{{-17900.25,1.5,9050.5},mm.quat_axis_angle({0,1,0},-0.4),{2,1.5,1}}
    state.gates[0]={entrance=entrance,exit=exit}
    state.gates[1]={entrance=mirror,exit=mirror,mirror=true}
    state.count=2
    state.constants.lights[0]={position_range={-17790,3,9105,10}}
    state.constants.lights[1]={position_range={0,1,0,0}}
    state.constants.light_count=2
    origin:=[3]f32{-17408,0,9216}
    c:=constants_relative(&state,origin)
    apply :: proc(m:[3][4]f32,p:[3]f32) -> (q:[3]f32) {
        for row,i in m {q[i]=row.x*p.x+row.y*p.y+row.z*p.z+row.w}
        return
    }
    // A metre in front of the middle of the opening, and where it comes out.
    front:=entrance.position+mm.quat_rotate(entrance.rotation,[3]f32{0,0,1})
    testing.expect(t,near(apply(c.gates[0].to_local,front-origin),{0,0,1}))
    testing.expect(t,near(apply(c.gates[0].through,front-origin),mm.transform_point(through_of(entrance,exit),front)-origin))
    // Relative to the origin already: so far out, a place of the world is not kept to a millimetre.
    seen:=mirror.position-origin+mm.quat_rotate(mirror.rotation,[3]f32{0.3,-0.2,1.5})
    testing.expect(t,near(apply(c.gates[1].to_local,seen),{0.15,-0.2/1.5,1.5}))
    behind:=mirror.position-origin+mm.quat_rotate(mirror.rotation,[3]f32{0.3,-0.2,-1.5})
    testing.expect(t,near(apply(c.gates[1].through,seen),behind))
    testing.expect(t,near(c.lights[0].position_range.xyz,[3]f32{-17790,3,9105}-origin))
    testing.expect_value(t,c.lights[1].position_range,[4]f32{0,1,0,0})
}

// A world of the physics without gravity, where the tests below do what
// portals_collision and portals_travel do for a traveler every tick.
@(private)
@(test_world)
Lab_World :: struct {
    using world:Test_World,
    using physics:phys.Test_Physics,
    twins:core.Table(phys.Body_Twin),
    cuts:core.Table(phys.Collider_Cuts),
    places:core.Places,
    jumps:core.Jumps,
    portals:core.Table(Portal),
    travelers:core.Table(Traveler),
    frames:core.Table(Portal_Frame),
    rims:core.Table(Portal_Rim),
    seats:core.Table(inp.Seat),
    hidden:core.Table(erender.Hidden),
    sections:core.Table(scene.Scene_Reference),
    sources:core.Table(scene.Streaming_Source),
    preloads:core.Table(Portal_Preload),
    remotes:core.Table(core.Remote),
    inputs:core.Table(inp.Move_Input),
    crossings:Portal_Crossings,
}

@(private="file")
Lab :: struct {
    using w:Lab_World,
    using host:phys.Test_Physics_Host,
}

@(private="file")
lab_init :: proc(t:^testing.T,lab:^Lab) -> bool {
    if !test_world_init(t,&lab.w) {return false}
    lab.settings={bodies=64,shapes=64,contacts=512,joints=4,characters=4,hulls=4,meshes=4,heightfields=4,fluids=4,events=64}
    lab.whole=true
    return true
}

@(private="file")
lab_destroy :: proc(lab:^Lab) {
    phys.test_host_destroy(&lab.host)
    test_world_destroy(&lab.w)
}

@(private="file")
lab_box :: proc(lab:^Lab,type:phys.Body_Type,position,half:[3]f32,rotation:mm.Quat=1,velocity:[3]f32={}) -> core.Entity {
    e:=core.create(&lab.entities)
    core.add(&lab.transforms,e,core.Transform{position=position,rotation=rotation,scale={1,1,1}})
    core.add(&lab.rigids,e,phys.Rigid_Body{type=type,gravity_scale=1})
    collider:=phys.collider_box(half)
    collider.friction=0
    core.add(&lab.colliders,e,collider)
    if velocity!={} {phys.set_velocity(&lab.requests,e,velocity)}
    return e
}

// Makes the bodies of the rows and applies the requests, without a step.
@(private="file")
lab_settle :: proc(lab:^Lab) {
    test_world_settle(&lab.w)
    phys.test_step(&lab.physics,&lab.host,0)
    test_world_settle(&lab.w)
}

@(private="file")
lab_body :: proc(lab:^Lab,e:core.Entity) -> phys.Body_Info {
    info,_:=phys.body_info(core.ref(&lab.state),phys.body_of(core.ref(&lab.state),e))
    return info
}

// The frame of an opening in a wall and the hole of the wall, as portals_collision makes them.
@(private="file")
lab_frame :: proc(lab:^Lab,wall:core.Entity,portal:mm.Transform,face,depth:f32) {
    for box in rim_boxes(portal.scale.xy,face,depth) {
        lab_box(lab,.Static,portal.position+mm.quat_rotate(portal.rotation,box.center),box.half,portal.rotation)
    }
    cuts,_:=core.get(&lab.cuts,wall)
    cuts.boxes[cuts.count]=hole_box(portal,depth)
    cuts.count+=1
    core.add(&lab.cuts,wall,cuts)
}

// The twin and the cuts of the traveler for this tick; whether it has a twin.
@(private="file")
lab_tick :: proc(lab:^Lab,traveler:core.Entity,openings:[]Opening) -> bool {
    bounds,_:=phys.body_bounds(core.ref(&lab.state),traveler)
    twin,cut,near:=traveler_twin(openings,0.5*(bounds.min+bounds.max),0.5*linalg.length(bounds.max-bounds.min))
    if near {
        core.add(&lab.twins,traveler,twin)
        mine:=phys.Collider_Cuts{count=1}
        mine.boxes[0]=cut
        core.add(&lab.cuts,traveler,mine)
    } else {
        if core.has(&lab.twins,traveler) {core.remove(&lab.twins,traveler)}
        if core.has(&lab.cuts,traveler) {core.remove(&lab.cuts,traveler)}
    }
    test_world_settle(&lab.w)
    phys.physics_twins(&lab.state,core.read(&lab.twins),core.read(&lab.cuts),&lab.problems)
    return near
}

@(private="file")
lab_step :: proc(lab:^Lab) {
    phys.test_step(&lab.physics,&lab.host,1.0/60)
    test_world_settle(&lab.w)
}

// A body whose center went into an opening comes out of its exit, with its velocity turned.
@(private="file")
lab_travel :: proc(lab:^Lab,traveler:core.Entity,openings:[]Opening,before:[3]f32) {
    body:=lab_body(lab,traveler)
    pose:=body.pose
    for opening in openings {
        if _,crossed:=crosses(opening.entrance,false,before,pose.position);!crossed {continue}
        through:=through_of(opening.entrance,opening.exit)
        core.place({&lab.transforms,core.read(&lab.parents),&lab.places,&lab.jumps},traveler,mm.transform_point(through,pose.position),through.rotation*pose.rotation,turn=through.rotation)
        phys.physics_places(&lab.places,&lab.requests,core.ref(&lab.state),core.read(&lab.rigids),core.read(&lab.characters))
        lab_settle(lab)
        return
    }
}

@(private="file")
lab_run :: proc(lab:^Lab,traveler:core.Entity,openings:[]Opening,ticks:int) -> (twinned:int) {
    before:=lab_body(lab,traveler).pose.position
    for _ in 0..<ticks {
        if lab_tick(lab,traveler,openings) {twinned+=1}
        lab_step(lab)
        lab_travel(lab,traveler,openings,before)
        before=lab_body(lab,traveler).pose.position
    }
    return
}

// Two openings that stand free and lead to each other: one at the origin that faces +Z, and one far
// away that faces +X. What goes 30 cm into the first comes 30 cm out of the second.
@(private="file")
lab_openings :: proc() -> [2]Opening {
    a:=mm.Transform{{0,0,0},1,{1.2,1.2,1}}
    b:=mm.Transform{{20,0,0},mm.quat_axis_angle({0,1,0},math.PI/2),{1.2,1.2,1}}
    return {{entrance=a,exit=b},{entrance=b,exit=a}}
}

@(test)
a_body_halfway_through_an_opening_meets_what_is_in_front_of_the_exit :: proc(t:^testing.T) {
    openings:=lab_openings()
    {
        lab:=new(Lab)
        defer free(lab)
        if !lab_init(t,lab) {return}
        defer lab_destroy(lab)
        // A cube goes into the first opening, and a wall stands 15 cm in front of the second.
        cube:=lab_box(lab,.Dynamic,{0,0,0.4},{0.25,0.25,0.25},1,{0,0,-1})
        lab_box(lab,.Static,{20.15+0.25,0,0},{0.25,2,2})
        lab_settle(lab)
        testing.expect(t,lab_run(lab,cube,openings[:],60)>0)
        // The part that comes out stops at the wall: the cube stays halfway in, on this side.
        at:=lab_body(lab,cube)
        testing.expectf(t,abs(at.pose.position.z-0.1)<0.03 && abs(at.pose.position.x)<1e-3,"the cube is at %v",at.pose.position)
        testing.expectf(t,linalg.length(at.linear)<0.05,"the cube moves at %v",at.linear)
        testing.expect_value(t,core.count(&lab.cuts),1)
        testing.expect_value(t,lab.problems.count,0)
    }
    {
        lab:=new(Lab)
        defer free(lab)
        if !lab_init(t,lab) {return}
        defer lab_destroy(lab)
        // In front of the second opening a crate stands instead: the part that comes out pushes it,
        // and the crate pushes the cube back as much.
        cube:=lab_box(lab,.Dynamic,{0,0,0.4},{0.25,0.25,0.25},1,{0,0,-1})
        crate:=lab_box(lab,.Dynamic,{20.35,0,0},{0.2,0.2,0.2})
        lab_settle(lab)
        lab_run(lab,cube,openings[:],30)
        pushed:=lab_body(lab,crate).pose.position
        testing.expectf(t,pushed.x>20.4,"the crate is at %v",pushed)
        testing.expectf(t,abs(pushed.y)<1e-3 && abs(pushed.z)<1e-3,"the crate is pushed out of the opening: %v",pushed)
        moving:=lab_body(lab,cube).linear
        testing.expectf(t,linalg.length(moving)<0.9,"the cube moves at %v",moving)
    }
}

@(test)
a_wall_of_any_collider_lets_through_its_opening_and_stops_beside_it :: proc(t:^testing.T) {
    lab:=new(Lab)
    defer free(lab)
    if !lab_init(t,lab) {return}
    defer lab_destroy(lab)
    // A wall that is a sphere 10 m across whose top faces +Z at the origin, with an opening there.
    wall:=core.create(&lab.entities)
    core.add(&lab.transforms,wall,core.Transform{position={0,0,-5},rotation=1,scale={1,1,1}})
    core.add(&lab.colliders,wall,phys.collider_sphere(5))
    portal:=mm.Transform{{0,0,0.02},1,{1.2,1.2,1}}
    lab_frame(lab,wall,portal,0.02,WALL_DEPTH_MAX)
    lab_settle(lab)
    phys.physics_twins(&lab.state,core.read(&lab.twins),core.read(&lab.cuts),&lab.problems)
    testing.expect_value(t,lab.problems.count,0)
    // A ray finds the wall beside the opening and not in it.
    _,hit:=phys.raycast(core.ref(&lab.state),{0,0,1},{0,0,-1},2)
    testing.expect(t,!hit,"a ray through the opening goes into the hole")
    beside,found:=phys.raycast(core.ref(&lab.state),{1.5,0,1},{0,0,-1},2)
    testing.expectf(t,found && beside.entity==wall,"a ray beside it hits the wall: %v",beside)
    // One cube goes in through the opening; another, beside it, stops on the wall.
    into:=lab_box(lab,.Dynamic,{0,0,0.5},{0.2,0.2,0.2},1,{0,0,-2})
    onto:=lab_box(lab,.Dynamic,{2,0,0.3},{0.2,0.2,0.2},1,{0,0,-2})
    lab_settle(lab)
    for _ in 0..<40 {lab_step(lab)}
    in_hole:=lab_body(lab,into).pose.position
    testing.expectf(t,in_hole.z< -0.6 && abs(in_hole.x)<0.05,"the cube in the opening is at %v",in_hole)
    stopped:=lab_body(lab,onto).pose.position
    from_center:=linalg.length(stopped-[3]f32{0,0,-5})
    testing.expectf(t,from_center>5.15,"the cube beside the opening is %v m from the center of the wall",from_center)
    // The frame holds what is in the hole: pushed sideways, the cube stays inside the opening.
    phys.set_velocity(&lab.requests,into,{3,0,0})
    lab_settle(lab)
    for _ in 0..<30 {lab_step(lab)}
    held:=lab_body(lab,into).pose.position
    testing.expectf(t,held.x<0.6-0.2+0.03,"the cube in the hole is at %v",held)
}

@(test)
the_twin_of_a_body_goes_once_it_is_through :: proc(t:^testing.T) {
    lab:=new(Lab)
    defer free(lab)
    if !lab_init(t,lab) {return}
    defer lab_destroy(lab)
    openings:=lab_openings()
    cube:=lab_box(lab,.Dynamic,{0.3,0,1},{0.25,0.25,0.25},1,{0,0,-3})
    lab_settle(lab)
    testing.expect(t,lab_run(lab,cube,openings[:],60)>0)
    // Out of the exit and on its way, with no twin, cut or copy left: nothing is where a copy would be.
    out:=lab_body(lab,cube).pose.position
    testing.expectf(t,out.x>21 && abs(out.z-0.3)<1e-3,"the cube is at %v",out)
    testing.expect_value(t,core.count(&lab.twins),0)
    testing.expect_value(t,core.count(&lab.cuts),0)
    found:[4]core.Entity
    copied,_:=phys.overlap_sphere(core.ref(&lab.state),mm.transform_point(through_of(openings[1].entrance,openings[1].exit),out),0.5,found[:])
    testing.expect_value(t,copied,0)
    testing.expect_value(t,lab.problems.count,0)
}

@(test)
a_body_halfway_through_an_opening_steps_again_the_same_from_a_snapshot :: proc(t:^testing.T) {
    lab:=new(Lab)
    defer free(lab)
    if !lab_init(t,lab) {return}
    defer lab_destroy(lab)
    openings:=lab_openings()
    // The cube pushes a crate against a wall in front of the exit, and goes through.
    cube:=lab_box(lab,.Dynamic,{0,0,0.4},{0.25,0.25,0.25},1,{0,0,-1.5})
    lab_box(lab,.Static,{20.6+0.25,0,0},{0.25,2,2})
    lab_box(lab,.Dynamic,{20.3,0.1,0.1},{0.15,0.15,0.15})
    lab_settle(lab)
    run :: proc(lab:^Lab,cube:core.Entity,openings:[]Opening,hashes:[]u64) {
        before:=lab_body(lab,cube).pose.position
        for &hash in hashes {
            lab_tick(lab,cube,openings)
            lab_step(lab)
            lab_travel(lab,cube,openings,before)
            before=lab_body(lab,cube).pose.position
            hash=phys.state_hash(core.ref(&lab.state))
        }
    }
    first:[8]u64
    run(lab,cube,openings[:],first[:])
    testing.expect(t,core.has(&lab.twins,cube),"the snapshot is taken halfway in")
    snapshot:Lab_World
    if !test_world_init(t,&snapshot) {return}
    defer test_world_destroy(&snapshot)
    testing.expect(t,test_world_copy(&snapshot,&lab.w))
    once,again:[40]u64
    run(lab,cube,openings[:],once[:])
    testing.expect(t,test_world_copy(&lab.w,&snapshot))
    run(lab,cube,openings[:],again[:])
    testing.expect(t,once==again)
}

@(test)
the_view_keeps_frontal_close_portals_visible_without_cropping_oblique_views :: proc(t:^testing.T) {
    // Opening at z = -5.45 facing +Z, 3.3 x 4.6 m.
    corners:=[4][3]f32{
        {-1.65,0,-5.45},{1.65,0,-5.45},{-1.65,4.6,-5.45},{1.65,4.6,-5.45},
    }
    gate:=Gate{
        entrance={{0,2.3,-5.45},1,{3.3,4.6,1}},
        plane={0,0,1,5.45},
        corners=corners,
    }
    Case :: struct {
        name:string,
        pos,fwd:[3]f32,
        expect_visible,expect_full_rect:bool,
    }
    cases:=[]Case{
        {"frontal 0m on plane",{0,1.6,-5.45},{0,0,-1},true,true},
        {"frontal 0m beside",{3.0,1.6,-5.45},{0,0,-1},false,true},
        {"frontal 10um",{0,1.6,-5.45+0.00001},{0,0,-1},true,true},
        {"frontal 500um",{0,1.6,-5.45+0.0005},{0,0,-1},true,true},
        {"frontal 500um away",{0,1.6,-5.45+0.0005},{0,0,1},false,true},
        {"oblique beside 5mm",{2.5,1.6,-5.45+0.005},linalg.normalize([3]f32{-2.5,0,-0.015}),true,false},
        {"oblique straddling 5mm",{1.0,1.6,-5.45+0.005},linalg.normalize([3]f32{-1.0,0,-0.01}),true,true},
        {"frontal 2m",{0,1.6,-3.45},{0,0,-1},true,false},
    }
    proj:=mm.perspective(70*mm.RAD_PER_DEG,800.0/450.0,0.05,200)
    for c in cases {
        pass:=erender.Pass{
            width=800,height=450,
            eye={c.pos.x,c.pos.y,c.pos.z,1},
            camera={position=c.pos,forward=c.fwd,up={0,1,0},fov_y=70,near=0.05,far=200},
            view_projection=proj*mm.look_at({},c.fwd,{0,1,0}),
        }
        rect,visible:=erender.pass_quad_rect(&pass,gate.corners)
        testing.expectf(t,visible==c.expect_visible,"%s: visible=%v want %v",c.name,visible,c.expect_visible)
        if c.expect_visible {
            full:=rect==[4]i32{}
            testing.expectf(t,full==c.expect_full_rect,"%s: rect=%v want full=%v",c.name,rect,c.expect_full_rect)
        }
    }
}

@(test)
gate_lights_rank_rect_by_area_keep_overlapping_ceiling_rects_and_honor_shadowless :: proc(t:^testing.T) {
    entrance:=mm.Transform{{0,2.3,0},1,{3.3,4.6,1}}
    exit:=mm.Transform{{50,2.3,0},mm.quat_axis_angle({0,1,0},math.PI),{3.3,4.6,1}}
    exits,throughs:=[1]mm.Transform{exit},[1]mm.Transform{through_of(entrance,exit)}
    sizes:=[1][2]f32{{3.3,4.6}}

    // Ceiling panel facing -Y at y=5.99 directly in front of exit: nearest opening corner has y=4.6 (below),
    // while a ceiling rect slightly lower or grazing still reaches the bottom corners of the opening.
    state:Portals_Gpu
    state.count=1
    state.gates[0]={entrance=entrance,exit=exit}
    g:=Gate_Lights{state=&state,exits=exits[:],throughs=throughs[:],sizes=sizes[:],shadows=true}
    ceil_rect:=erender.Light_Desc{
        position={50,4.5,-2},color={1,1,1},intensity=400,range=20,
        direction={0,-1,0},axis={1,0,0},size={3.1,1.6},shadowless=false,
    }
    small_point:=erender.Light_Desc{
        position={50,2.3,-2},color={1,1,1},intensity=500,range=20,shadowless=true,
    }
    gate_lights_add(&g,small_point,.Point)
    gate_lights_add(&g,ceil_rect,.Rect)
    testing.expect_value(t,state.constants.light_count,2)
    // Area-weighted rect (400 * 3.1 * 1.6 = 1984) outranks point (500) even at slightly greater distance.
    testing.expect_value(t,state.constants.lights[0].direction_cone.w,erender.LIGHT_RECT)
    testing.expect_value(t,state.constants.lights[0].extra.z,f32(0))
    testing.expect_value(t,state.constants.lights[1].direction_cone.w,erender.LIGHT_POINT)
    testing.expect_value(t,state.constants.lights[1].extra.z,f32(1))

    // Global shadows off forces extra.z = 1 even for shadow-casting lights.
    state2:Portals_Gpu
    state2.count=1
    state2.gates[0]={entrance=entrance,exit=exit}
    g2:=Gate_Lights{state=&state2,exits=exits[:],throughs=throughs[:],sizes=sizes[:],shadows=false}
    gate_lights_add(&g2,ceil_rect,.Rect)
    testing.expect_value(t,state2.constants.light_count,1)
    testing.expect_value(t,state2.constants.lights[0].extra.z,f32(1))
}

@(test)
portals_view_carries_an_eye_that_lands_exact_on_the_plane_during_a_crossing :: proc(t:^testing.T) {
    w:Lab_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    a:=core.create(&w.entities)
    b:=core.create(&w.entities)
    player:=core.create(&w.entities)
    core.add(&w.portals,a,Portal{exit=b})
    core.add(&w.portals,b,Portal{exit=a})
    core.add(&w.worlds,a,core.World_Transform{transform={{0,2,0},1,{3,4,1}},previous={{0,2,0},1,{3,4,1}}})
    core.add(&w.worlds,b,core.World_Transform{transform={{50,2,0},mm.quat_axis_angle({0,1,0},math.PI),{3,4,1}},previous={{50,2,0},mm.quat_axis_angle({0,1,0},math.PI),{3,4,1}}})
    core.add(&w.travelers,player,Traveler{point={0,1.6,0}})
    core.add(&w.worlds,player,core.World_Transform{
        previous={{0,0,0.05},1,{1,1,1}},
        transform={{0,0,-0.05},1,{1,1,1}},
    })
    test_world_settle(&w)

    last:=PORTAL_VIEW_DEFAULT
    view:=core.View{position={0,1.6,0},rotation=1} // exact z == 0 on entrance plane
    portals_view(core.read(&w.portals),core.read(&w.travelers),core.read(&w.worlds),core.ref(&w.crossings),&last,&view,{},{dt=1.0/60},core.read(&w.sections))
    testing.expectf(t,near(view.position,{50,1.6,0}),"eye on plane z=0 should carry to exit (50,1.6,0), got %v",view.position)
    // The body stays at the entrance for the rest of the tick: the view says where it goes.
    body:=(view.ahead*[4]f32{0,0,-0.05,1}).xyz
    testing.expectf(t,near(body,{50,0,-0.05}),"the body goes to the exit, not %v",body)
    core.add(&w.worlds,player,core.World_Transform{previous={{50,0,-0.05},1,{1,1,1}},transform={{50,0,-0.05},1,{1,1,1}}})
    test_world_settle(&w)
    portals_view(core.read(&w.portals),core.read(&w.travelers),core.read(&w.worlds),core.ref(&w.crossings),&last,&view,{},{dt=1.0/60},core.read(&w.sections))
    testing.expect(t,view.ahead=={},"the body has followed")
}

@(private="file")
lab_portal :: proc(w:^Lab_World,at:mm.Transform,portal:Portal) -> core.Entity {
    e:=core.create(&w.entities)
    core.add(&w.portals,e,portal)
    core.add(&w.worlds,e,core.World_Transform{transform=at,previous=at})
    return e
}

@(private="file")
lab_move :: proc(w:^Lab_World,e:core.Entity,from,to:[3]f32) {
    core.add(&w.worlds,e,core.World_Transform{transform={to,1,{1,1,1}},previous={from,1,{1,1,1}}})
    test_world_settle(w)
}

// More portals than a frame draws: those a view looks into come first, the
// nearest first, and then the nearest of the others, whose rays and lights go
// on; each keeps its slot while it is drawn.
@(test)
more_portals_than_fit_rank_by_what_the_views_look_into :: proc(t:^testing.T) {
    w:=new(Lab_World)
    defer free(w)
    if !test_world_init(t,w) {return}
    defer test_world_destroy(w)
    COUNT :: 40
    exit:=core.create(&w.entities)
    core.add(&w.worlds,exit,core.World_Transform{transform={{0,0,900},1,{1,1,1}}})
    // Along -Z, one every 2 m, facing +Z: the last of the table is the nearest to the origin.
    rows:[COUNT]core.Entity
    for &e,i in rows {e=lab_portal(w,{{0,0,-2*f32(COUNT-i)},1,{1,1,1}},{exit=exit})}
    test_world_settle(w)
    back:=mm.quat_axis_angle({0,1,0},math.PI)
    looks:=core.View{position={0,0,0},rotation=1,fov=1,size={16,9}}
    Case :: struct {name:string,views:[]core.View,first,seen:int}
    cases:=[]Case{
        {"looking at them",{looks},39,PORTAL_CAPACITY},
        {"from the middle, those ahead before nearer ones behind",{{position={0,0,-61},rotation=1,fov=1,size={16,9}}},9,10},
        {"looking away, the nearest",{{position={0,0,0},rotation=back,fov=1,size={16,9}}},39,0},
        {"from behind them, none is looked into",{{position={0,0,-82},rotation=back,fov=1,size={16,9}}},0,0},
        {"a second player looks at them",{{position={0,0,500},rotation=back,fov=1,size={16,9}},looks},39,PORTAL_CAPACITY},
        {"orthographic",{{position={0,0,0},rotation=1,height=4,size={16,9},projection=.Orthographic}},39,PORTAL_CAPACITY},
    }
    for c in cases {
        views:[2]Gate_View
        for view,i in c.views {views[i]=gate_view(view)}
        ranking:=gates_ranked(core.read(&w.portals),core.read(&w.worlds),core.read(&w.sections),core.read(&w.hidden),core.read(&w.parents),{alpha=1},views[:len(c.views)])
        if !testing.expect_value(t,ranking.count,PORTAL_CAPACITY) {continue}
        testing.expectf(t,core.entity_at(&w.portals,ranking.items[0].row)==rows[c.first],"%s: row %d is the first",c.name,ranking.items[0].row)
        seen:=0
        for item,i in ranking.items {
            if !item.behind {seen+=1}
            if i==0 {continue}
            before:=ranking.items[i-1]
            testing.expectf(t,!before.behind && item.behind || before.behind==item.behind && before.distance2<=item.distance2,"%s: %d is after %d",c.name,i,i-1)
        }
        testing.expectf(t,seen==c.seen,"%s: %d are looked into, not %d",c.name,seen,c.seen)
    }
    // The order changes and two of them change: what stays keeps its slot, and the new ones take those left.
    last:[PORTAL_CAPACITY]Gate
    for &gate,i in last {gate.entity=rows[i]}
    now:[PORTAL_CAPACITY]core.Entity
    for &e,i in now {e=rows[(i+2)%PORTAL_CAPACITY]}
    now[3],now[7]=rows[30],rows[31]
    slots:=gate_slots(now[:],last[:])
    taken:[PORTAL_CAPACITY]bool
    for slot,i in slots {
        testing.expect(t,!taken[slot])
        taken[slot]=true
        if i!=3 && i!=7 {testing.expect_value(t,last[slot].entity,now[i])}
    }
    // Fewer gates leave no hole among them.
    slots=gate_slots(now[8:12],last[:])
    for slot in slots[:4] {testing.expect(t,slot>=0 && slot<4)}
}

// Nested views cost every view of a frame: it asks for them only while one of its views, or of those drawn into
// a texture, looks into a portal that is some pixels tall in it. The gates go to the shaders all the same.
@(test)
a_portal_no_view_sees_or_a_tiny_one_asks_for_no_nested_views :: proc(t:^testing.T) {
    back:=mm.quat_axis_angle({0,1,0},math.PI)
    look:=core.View{rotation=1,fov=1,size={1600,900}}
    away,shifted,wide:=look,look,look
    away.rotation=back
    shifted.shift={0.5,0}
    wide={rotation=1,projection=.Orthographic,height=10,size={1600,900}}
    small:=wide
    small.height=1000
    Case :: struct {name:string,at:mm.Transform,view:core.View,texture:bool,nested:bool}
    for c in ([]Case{
        {"near and in front",{{0,0,-5},1,{2,2,1}},look,false,true},
        {"behind the camera",{{0,0,5},1,{2,2,1}},look,false,false},
        {"beside the view",{{40,0,-5},1,{2,2,1}},look,false,false},
        {"inside the view as the window shifts it",{{-6,0,-4},1,{2,2,1}},shifted,false,true},
        {"outside it without the shift",{{-6,0,-4},1,{2,2,1}},look,false,false},
        {"from behind its front",{{0,0,-5},back,{2,2,1}},look,false,false},
        {"100 m away",{{0,0,-100},1,{2,2,1}},look,false,true},
        {"a few pixels",{{0,0,-400},1,{2,2,1}},look,false,false},
        {"as far and large",{{0,0,-400},1,{40,40,1}},look,false,true},
        {"at the eye",{{0,0,0},1,{2,2,1}},look,false,true},
        {"orthographic",{{0,0,-400},1,{2,2,1}},wide,false,true},
        {"orthographic, a few pixels",{{0,0,-5},1,{2,2,1}},small,false,false},
        {"seen by a monitor alone",{{0,0,-5},1,{2,2,1}},away,true,true},
        {"behind the monitor too",{{0,0,5},1,{2,2,1}},look,true,false},
    }) {
        state,r,extras:=new(Portals_Gpu),new(erender.Renderer),new(host.Frame_Extras)
        defer {free(state);free(r);free(extras)}
        normal:=mm.quat_rotate(c.at.rotation,[3]f32{0,0,1})
        state.gates[0]={entrance=c.at,exit=c.at,plane={normal.x,normal.y,normal.z,-linalg.dot(normal,c.at.position)}}
        state.count=1
        if c.texture {testing.expect(t,erender.view_texture_draw(extras,1,look,1600,900))}
        portals_node(state,r,extras,{gate_view(c.view)})
        testing.expectf(t,.Mask in r.node_stages,"%s: the gate goes to the shaders",c.name)
        testing.expectf(t,(.Nested_Views in r.node_uses)==c.nested && state.nested==c.nested,"%s: nested views asked for: %v",c.name,!c.nested)
    }
}

// The walls that open are those near the travelers, whoever looks and from
// where: here nothing does. The wall of a portal far from them stays whole,
// and what the last one carries in a tick finds the wall of its exit open.
@(test)
the_walls_nearest_to_the_travelers_open_without_any_view :: proc(t:^testing.T) {
    lab:=new(Lab)
    defer free(lab)
    if !lab_init(t,lab) {return}
    defer lab_destroy(lab)
    COUNT :: 24
    doors,walls:[COUNT]core.Entity
    for i in 0..<COUNT {
        x:=10*f32(i)
        walls[i]=lab_box(lab,.Static,{x,0,-0.15},{2,2,0.15})
        core.add(&lab.worlds,walls[i],core.World_Transform{transform={{x,0,-0.15},1,{1,1,1}}})
        doors[i]=lab_portal(&lab.w,{{x,0,0},1,{1.2,1.2,1}},{wall=walls[i]})
    }
    test_world_settle(&lab.w)
    for door,i in doors {core.edit(&lab.portals,door).exit=doors[COUNT-1-i]}
    cube:=lab_box(lab,.Dynamic,{0,50,0},{0.2,0.2,0.2}) // its body is away from every opening
    core.add(&lab.travelers,cube,Traveler{})
    lab_settle(lab)
    tick :: proc(lab:^Lab) {
        portals_collision(core.commands_of(test_world_ref(&lab.w)),core.read(&lab.portals),core.read(&lab.travelers),core.read(&lab.worlds),
            core.ref(&lab.crossings),core.ref(&lab.state),&lab.colliders,&lab.frames,&lab.cuts,&lab.twins,core.read(&lab.sections),{})
        test_world_settle(&lab.w)
    }
    for c in ([]struct{at:int,first,last:int}{{23,8,23},{0,0,15},{12,4,19}}) {
        lab_move(&lab.w,cube,{10*f32(c.at),0,1},{10*f32(c.at),0,1})
        tick(lab)
        testing.expect_value(t,core.count(&lab.frames),PORTAL_CAPACITY)
        testing.expect_value(t,core.count(&lab.cuts),PORTAL_CAPACITY)
        for i in 0..<COUNT {
            // Of two as far on either side, the first of the table opens.
            open:=core.has(&lab.cuts,walls[i])
            testing.expectf(t,open==(i>=c.first && i<=c.last),"a traveler at %d: the wall %d is open: %v",c.at,i,open)
        }
    }
    // At 0 its exit is 23, whose wall is far from it: the tick that carries it opens it.
    lab_move(&lab.w,cube,{0,0,0.1},{0,0,-0.1})
    tick(lab)
    testing.expect(t,!core.has(&lab.cuts,walls[COUNT-1]))
    core.push(&lab.crossings.queue,Crossing{who=cube,portal=doors[0],turn=1})
    tick(lab)
    testing.expect(t,core.has(&lab.cuts,walls[COUNT-1]) && core.has(&lab.cuts,walls[0]))
    testing.expect_value(t,lab.problems.count,0)
}

// A portal into a section that streams: the traveler that comes near loads it,
// goes nowhere until it is on, whatever exit it names, and through it then;
// far from it again nothing keeps it.
@(test)
a_portal_loads_the_section_of_its_exit_and_leads_nowhere_until_it_is_on :: proc(t:^testing.T) {
    lab:=new(Lab)
    defer free(lab)
    if !lab_init(t,lab) {return}
    defer lab_destroy(lab)
    ZONE :: base.Asset_Id{0x5e,0xc7}
    section,exit:=core.create(&lab.entities),core.create(&lab.entities)
    core.add(&lab.sections,section,scene.Scene_Reference{scene=ZONE,rule=.Spatial,streamed=.Unloaded,extents={20,20,20}})
    core.add(&lab.worlds,section,core.World_Transform{transform={{500,0,0},1,{1,1,1}}})
    core.add(&lab.worlds,exit,core.World_Transform{transform={{500,0,5},1,{1,1,1}}})
    door:=lab_portal(&lab.w,{{0,0,0},1,{2,2,1}},{exit=exit,exit_section=section,preload=20})
    cube:=lab_box(lab,.Dynamic,{0,0,30},{0.2,0.2,0.2})
    core.add(&lab.travelers,cube,Traveler{})
    core.add(&lab.bodies,cube,core.Motion{awake=true})
    lab_settle(lab)
    preload :: proc(lab:^Lab) {
        portals_preload(core.read(&lab.portals),core.read(&lab.travelers),core.read(&lab.worlds),core.read(&lab.remotes),&lab.sources,&lab.preloads,core.read(&lab.sections),core.ref(&lab.hierarchy))
        test_world_settle(&lab.w)
    }
    walk :: proc(lab:^Lab,cube:core.Entity,z:f32) {
        world,_:=core.get(&lab.worlds,cube)
        lab_move(&lab.w,cube,world.position,{0,0,z})
    }
    cross :: proc(lab:^Lab,cube:core.Entity) -> bool {
        lab_move(&lab.w,cube,{0,0,0.1},{0,0,-0.1})
        clear(&lab.crossings.items)
        portals_travel(core.read(&lab.portals),core.read(&lab.travelers),core.read(&lab.worlds),core.read(&lab.bodies),core.read(&lab.character_states),
            core.read(&lab.colliders),&lab.inputs,core.read(&lab.remotes),{&lab.transforms,core.read(&lab.parents),&lab.places,&lab.jumps},&lab.crossings,core.read(&lab.sections))
        return len(lab.crossings.items)==1
    }
    for c in ([]struct{name:string,z:f32,kept:bool}{{"far",30,false},{"near",15,true},{"a little farther",25,true},{"far again",31,false},{"near again",19,true}}) {
        walk(lab,cube,c.z)
        preload(lab)
        testing.expectf(t,core.has(&lab.sources,section)==c.kept && core.has(&lab.sources,exit)==c.kept,"%s, the section is kept: %v",c.name,!c.kept)
    }
    // The source stands in the box of the section, which the residency of the engine loads and turns on.
    simulation:scene.Simulation_Sources
    scene.scene_simulation_sources(&simulation,core.read(&lab.seats),core.read(&lab.sources),core.read(&lab.worlds),core.read(&lab.bodies),&lab.problems)
    near:=scene.sources_near_of(simulation.items[:simulation.count],mm.transform_matrix({{500,0,0},1,{1,1,1}}),80)
    testing.expect_value(t,scene.box_near(&near,{-20,-20,-20},{20,20,20}),f32(0))
    Case :: struct {name:string,streamed:scene.Section_State,loaded:base.Asset_Id,held,on:bool}
    for c in ([]Case{
        {"not loaded",.Unloaded,{},false,false},
        {"asked and loading",.Active,{},false,false},
        {"loaded and off",.Loaded,ZONE,true,false},
        {"turning on",.Active,ZONE,true,false},
        {"on",.Active,ZONE,false,true},
    }) {
        reference:=core.edit(&lab.sections,section)
        reference.streamed,reference.loaded,reference.held=c.streamed,c.loaded,c.held
        nearest:=portals_nearest(core.read(&lab.portals),core.read(&lab.travelers),core.read(&lab.worlds),core.read(&lab.sections),nil)
        testing.expectf(t,(nearest.count==1)==c.on,"%s: its wall opens and it is seen through: %v",c.name,!c.on)
        testing.expectf(t,cross(lab,cube)==c.on,"%s: the traveler goes through: %v",c.name,!c.on)
    }
    // An exit inside the section that is not there names nothing: closed too, without exit_section.
    config:=core.edit(&lab.portals,door)
    config.exit,config.exit_section=core.NONE,core.NONE
    testing.expect(t,!cross(lab,cube))
    // A Streaming_Source of the game is not taken away.
    config=core.edit(&lab.portals,door)
    config.exit=exit
    preload(lab);walk(lab,cube,90);preload(lab)
    testing.expect_value(t,core.count(&lab.sources),0)
    core.add(&lab.sources,exit,scene.Streaming_Source{distance=7});test_world_settle(&lab.w)
    walk(lab,cube,1);preload(lab);walk(lab,cube,90);preload(lab)
    own,kept:=core.get(&lab.sources,exit)
    testing.expect(t,kept && own.distance==7)
}

// A portal that names no section leads into that of its exit, on or off; one that names one, into that;
// one whose exit is beside it or in no section, into none.
@(test)
a_portal_finds_the_section_its_exit_hangs_from :: proc(t:^testing.T) {
    w:=new(Lab_World)
    defer free(w)
    if !test_world_init(t,w) {return}
    defer test_world_destroy(w)
    zone,inner,other:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    for section in ([3]core.Entity{zone,inner,other}) {core.add(&w.sections,section,scene.Scene_Reference{})}
    room,exit,deep,beside,outside:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    for link in ([?][2]core.Entity{{room,zone},{exit,room},{inner,zone},{deep,inner},{beside,zone}}) {core.add(&w.parents,link[0],core.Parent{entity=link[1]})}
    test_world_settle(w)
    core.hierarchy_settle(&w.hierarchy,&w.parents,&w.entities)
    for off in ([2]bool{false,true}) {
        if off {core.disable(&w.sections,zone);test_world_settle(w)}
        cases:=[?]struct {name:string,entity:core.Entity,portal:Portal,section:core.Entity}{
            {"of the exit",outside,{exit=exit},zone},
            {"the nearest",outside,{exit=deep},inner},
            {"from beside, that it does not share",beside,{exit=deep},inner},
            {"the same as the portal",beside,{exit=exit},core.NONE},
            {"named",outside,{exit=exit,exit_section=other},other},
            {"of the root",beside,{exit=outside},core.NONE},
            {"not loaded",outside,{},core.NONE},
            {"a mirror",outside,{exit=exit,mirror=true},core.NONE},
        }
        for c in cases {
            got:=exit_section_of(c.entity,c.portal,core.read(&w.sections),core.ref(&w.hierarchy))
            testing.expectf(t,got==c.section,"%s, with the zone off %v: %v, not %v",c.name,off,got,c.section)
        }
    }
    // While a traveler is near, the section stays, and goes with it.
    door:=lab_portal(w,{{0,0,0},1,{2,2,1}},{exit=exit,preload=20})
    core.enable(&w.sections,zone)
    walker:=core.create(&w.entities)
    core.add(&w.travelers,walker,Traveler{})
    for e in ([3]core.Entity{zone,exit,walker}) {core.add(&w.worlds,e,core.World_Transform{transform={{0,0,5},1,{1,1,1}}})}
    test_world_settle(w)
    for near in ([3]bool{true,false,true}) {
        core.edit(&w.worlds,walker).position.z=5 if near else 90
        portals_preload(core.read(&w.portals),core.read(&w.travelers),core.read(&w.worlds),core.read(&w.remotes),&w.sources,&w.preloads,core.read(&w.sections),core.ref(&w.hierarchy))
        test_world_settle(w)
        testing.expect(t,core.has(&w.portals,door) && core.has(&w.sources,zone)==near && core.has(&w.sources,exit)==near)
    }
}

// An opening that names no wall is cut into the only static collider whose face it lies whole on, and
// keeps it while the wall is cut and when it slides along it; off it, across two, askew or on what moves
// it stands free. A wall that is named is the one cut.
@(test)
an_opening_finds_the_wall_it_lies_on :: proc(t:^testing.T) {
    Wall :: struct {type:phys.Body_Type,position,half:[3]f32}
    plain:=Wall{.Static,{0,0,-0.15},{2,2,0.15}}
    crate:=Wall{.Dynamic,{0,0,0},{0.3,0.3,0.3}}
    tilted:=mm.quat_axis_angle({0,1,0},0.3)
    cases:=[?]struct {
        name:string,
        walls:[2]Wall, // without a half, none
        at:mm.Transform,
        named,cut:int, // of walls; -1: none
    }{
        {"on a wall",{plain,{}},{{0,0,0},1,{1.2,1.2,1}},-1,0},
        {"a little in front of it",{plain,{}},{{0,0,0.03},1,{1.2,1.2,1}},-1,0},
        {"with something in front of it",{plain,crate},{{0,0,0},1,{1.2,1.2,1}},-1,0},
        {"on a sensor over it",{plain,{.Static,{0,0,-0.15},{3,3,0.15}}},{{0,0,0},1,{1.2,1.2,1}},-1,0},
        {"on a floor",{{.Static,{0,-0.5,0},{5,0.5,5}},{}},{{0,0,0},mm.quat_axis_angle({1,0,0},-math.PI/2),{1.2,1.2,1}},-1,0},
        {"standing in a room",{plain,{}},{{0,0,1},1,{1.2,1.2,1}},-1,-1},
        {"past the edge of it",{plain,{}},{{1.6,0,0},1,{1.2,1.2,1}},-1,-1},
        {"across two",{{.Static,{-1,0,-0.15},{1,2,0.15}},{.Static,{1,0,-0.15},{1,2,0.15}}},{{0.2,0,0},1,{1.2,1.2,1}},-1,-1},
        {"askew",{plain,{}},{{0,0,0},tilted,{0.2,0.2,1}},-1,-1},
        {"on what moves",{{.Kinematic,{0,0,-0.15},{2,2,0.15}},{}},{{0,0,0},1,{1.2,1.2,1}},-1,-1},
        {"on what moves, named",{{.Kinematic,{0,0,-0.15},{2,2,0.15}},{}},{{0,0,0},1,{1.2,1.2,1}},0,0},
        {"on one, naming the other",{plain,{.Static,{0,0,-0.3},{3,3,0.1}}},{{0,0,0},1,{1.2,1.2,1}},1,1},
    }
    for c in cases {
        lab:=new(Lab)
        defer free(lab)
        if !lab_init(t,lab) {return}
        defer lab_destroy(lab)
        walls:[2]core.Entity
        for wall,i in c.walls {
            if wall.half=={} {continue}
            walls[i]=lab_box(lab,wall.type,wall.position,wall.half)
            if c.name=="on a sensor over it" && i==1 {
                zone:=phys.collider_box(wall.half)
                phys.collision_custom(&zone,1,phys.COLLISION_LAYERS_ALL,sensor=true)
                core.add(&lab.colliders,walls[i],zone)
            }
            core.add(&lab.worlds,walls[i],core.World_Transform{transform={wall.position,1,{1,1,1}}})
        }
        exit:=core.create(&lab.entities)
        core.add(&lab.worlds,exit,core.World_Transform{transform={{50,0,0},1,{1,1,1}}})
        door:=lab_portal(&lab.w,c.at,{exit=exit,wall=walls[c.named] if c.named>=0 else core.NONE})
        lab_settle(lab)
        tick :: proc(lab:^Lab) {
            portals_collision(core.commands_of(test_world_ref(&lab.w)),core.read(&lab.portals),core.read(&lab.travelers),core.read(&lab.worlds),
                core.ref(&lab.crossings),core.ref(&lab.state),&lab.colliders,&lab.frames,&lab.cuts,&lab.twins,core.read(&lab.sections),{})
            lab_settle(lab)
        }
        check :: proc(t:^testing.T,lab:^Lab,walls:[2]core.Entity,cut:int,name,when_:string) {
            for wall,i in walls {
                testing.expectf(t,wall==core.NONE || core.has(&lab.cuts,wall)==(i==cut),"%s, %s: the wall %d is cut: %v",name,when_,i,core.has(&lab.cuts,wall))
            }
        }
        tick(lab)
        check(t,lab,walls,c.cut,c.name,"at first")
        frame,_:=core.get(&lab.frames,door)
        for _ in 0..<3 {tick(lab)}
        check(t,lab,walls,c.cut,c.name,"with the wall cut")
        kept,_:=core.get(&lab.frames,door)
        testing.expectf(t,kept==frame,"%s: its frame is made once",c.name)
        if c.cut!=0 || c.named>=0 {continue}
        // Half its width along the wall, over the hole it left.
        moved:=c.at
        moved.position+=mm.quat_rotate(c.at.rotation,[3]f32{0.6,0,0})
        core.edit(&lab.worlds,door).transform=moved
        tick(lab)
        check(t,lab,walls,0,c.name,"moved along it")
        moved.position+=mm.quat_rotate(c.at.rotation,[3]f32{0,0,1})
        core.edit(&lab.worlds,door).transform=moved
        tick(lab)
        check(t,lab,walls,-1,c.name,"moved off it")
        testing.expect_value(t,core.count(&lab.frames),0)
    }
}
