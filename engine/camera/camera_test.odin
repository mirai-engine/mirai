package camera

import "core:math"
import "core:math/linalg"
import "core:testing"
import "mirai:core"
import input "mirai:engine/input"
import render "mirai:engine/render"
import "mirai:std/base"
import mm "mirai:std/math"

@(private="file")
Camera_Test :: struct {
    using w:Test_Cameras,
    problems:core.Problems,
}

@(private="file")
test_make :: proc(t:^testing.T) -> ^Camera_Test {
    f:=new(Camera_Test)
    if !test_world_init(t,&f.w) {
        free(f)
        return nil
    }
    return f
}

@(private="file")
test_free :: proc(f:^Camera_Test) {
    test_world_destroy(&f.w)
    free(f)
}

@(private="file")
test_place :: proc(f:^Camera_Test,e:core.Entity,position:[3]f32,rotation:=mm.Quat(1)) {
    placed:=core.World_Transform{transform={position=position,rotation=rotation,scale={1,1,1}}}
    placed.previous=placed.transform
    if row:=core.edit(&f.worlds,e);row!=nil {row^=placed} else {core.add(&f.worlds,e,placed)}
}

@(private="file")
first_of :: proc(camera:core.Entity,_:Camera_Blend) -> core.Entity {return camera}

@(private="file")
close :: proc(a,b:f32,epsilon:f32=1e-3) -> bool {return abs(a-b)<=epsilon}

@(private="file")
close_vec :: proc(a,b:[3]f32,epsilon:f32=1e-3) -> bool {return linalg.length(a-b)<=epsilon}

@(private="file")
has_problem :: proc(problems:^core.Problems,code:string) -> bool {
    for &p in problems.entries[:problems.count] {
        if base.text_equal(p.code[:],code) {return true}
    }
    return false
}

@(test)
every_preset_is_a_setup_a_camera_takes :: proc(t:^testing.T) {
    for preset in Camera_Preset {
        testing.expectf(t,setup_invalid(camera_preset(preset))=="","%v: %s",preset,setup_invalid(camera_preset(preset)))
    }
    iso:=camera_preset(.Isometric)
    testing.expect(t,iso.lens.projection==.Orthographic && iso.follow.min_pitch==iso.follow.max_pitch)
    testing.expect(t,close(math.tan(f32(ISOMETRIC_PITCH)),1/math.sqrt(f32(2))),"the isometric pitch sees a cube along its diagonal")
}

@(test)
a_camera_above_the_walls_it_sees_is_not_pulled_in_by_them :: proc(t:^testing.T) {
    for preset in ([]Camera_Preset{.Isometric,.Top_Down}) {
        follow:=camera_preset(preset).follow
        testing.expectf(t,follow.probe_radius==0,"%v looks down from above what it sees: it does not probe the world",preset)
    }
}

// Automatic, the probe is the sphere around the eye that holds the near plane
// of the lens, also shifted and as wide as 32:9; a radius given, 0 too, stays.
@(test)
an_automatic_probe_holds_the_near_plane_of_the_lens :: proc(t:^testing.T) {
    lens:=render.Camera{fov=1,near=0.1}
    Case :: struct {name:string,radius:f32,lens:render.Camera,want:f32} // want below 0: that of the corner
    for c in ([]Case{
        {"given",0.4,lens,0.4},
        {"none",0,lens,0},
        {"automatic",PROBE_RADIUS_AUTO,lens,-1},
        {"nearer",PROBE_RADIUS_AUTO,{fov=1,near=0.02},-1},
        {"narrow",PROBE_RADIUS_AUTO,{fov=0.4,near=0.1},-1},
        {"shifted",PROBE_RADIUS_AUTO,{fov=1,near=0.1,shift={0.5,-0.25}},-1},
        {"the default lens",PROBE_RADIUS_AUTO,{},-1},
        {"orthographic",PROBE_RADIUS_AUTO,{projection=.Orthographic,near=0.1,height=14},0},
    }) {
        want:=c.want
        if want<0 {
            near:=c.lens.near>0?c.lens.near:render.CAMERA_DEFAULT.near
            top:=near*math.tan((c.lens.fov>0?c.lens.fov:render.CAMERA_DEFAULT.fov)/2)
            want=linalg.length([3]f32{top*32/9*(1+abs(c.lens.shift.x)),top*(1+abs(c.lens.shift.y)),near})
        }
        got:=probe_radius_of(c.radius,c.lens)
        testing.expectf(t,close(got,want,1e-5),"%s: %v, not %v",c.name,got,want)
    }
    // Followed, the arm sweeps that sphere.
    f:=test_make(t)
    if f==nil {return}
    defer test_free(f)
    camera,body:=core.create(&f.entities),core.create(&f.entities)
    test_place(f,body,{});test_place(f,camera,{})
    core.add(&f.transforms,camera,core.Transform{rotation=1,scale={1,1,1}})
    test_world_settle(&f.w)
    follow:=CAMERA_FOLLOW_DEFAULT
    testing.expect_value(t,follow.probe_radius,PROBE_RADIUS_AUTO)
    follow.target=body
    state:Camera_Follow_State
    follow_one(camera,&follow,&state,body,&f.transforms,core.read(&f.worlds),core.read(&f.parents),core.read(&f.moves),1,nil,{dt=0.1,alpha=1},0.1,&lens)
    testing.expect_value(t,state.arm.probe_radius,probe_radius_of(PROBE_RADIUS_AUTO,lens))
    setup:=camera_preset(.Third_Person)
    for c in ([]struct {radius:f32,valid:bool}{{PROBE_RADIUS_AUTO,true},{0,true},{-0.5,false}}) {
        setup.follow.probe_radius=c.radius
        testing.expectf(t,(setup_invalid(setup)=="")==c.valid,"%v",c)
    }
}

@(test)
a_blend_changes_the_layers_when_the_view_arrives_not_when_it_leaves :: proc(t:^testing.T) {
    from:=render.View_Pose{rotation=mm.Quat(1),fov=1,near=0.1,far=100}
    to:=from
    to.layers=~HEAD_LAYER
    testing.expect(t,pose_mix(from,to,{},false,0.5).layers==0,"the head stays while the camera goes to the eyes")
    to.own_hidden=HEAD_LAYER
    testing.expect(t,pose_mix(from,to,{},false,0.5).own_hidden==0 && pose_mix(from,to,{},false,1).own_hidden==HEAD_LAYER,"the own head leaves when the camera is at the eyes")
    testing.expect(t,pose_mix(from,to,{},false,1).layers==~HEAD_LAYER,"the head leaves when the camera is at the eyes")
    from,to=to,from
    testing.expect(t,pose_mix(from,to,{},false,0.5).layers==~HEAD_LAYER,"the head waits while the camera leaves the eyes")
    testing.expect(t,pose_mix(from,to,{},false,1).layers==0,"the head comes back when the camera is out")
}

@(test)
a_mode_is_taken_once_keeps_the_target_and_counts_for_the_views :: proc(t:^testing.T) {
    f:=test_make(t)
    if f==nil {return}
    defer test_free(f)
    camera,body:=core.create(&f.entities),core.create(&f.entities)
    core.add(&f.cameras,camera,render.CAMERA_DEFAULT)
    core.add(&f.follows,camera,Camera_Follow{target=body,mode=.Follow})
    // The camera looks with a yaw of 1 and a pitch of 0.2, as an Orbit does.
    test_place(f,camera,{},orbit_rotation(orbit_make({},4,1,0.2)))
    test_world_settle(&f.w)

    third:=camera_preset(.Third_Person)
    mode_take(&f.follows,&f.states,&f.cameras,core.read(&f.worlds),{camera,third,{0.5,.Linear}},&f.problems)
    follow:=core.edit(&f.follows,camera)
    state:=core.staged(&f.states,camera)
    want:=third.follow
    want.target=body
    testing.expect(t,follow^==want,"it takes the setup and keeps its target")
    testing.expect(t,state.changes==1 && state.blend.seconds==0.5)
    testing.expect(t,state.handing && close(state.handoff.x,1) && close(state.handoff.y,0.2),"a free Orbit goes on from where the camera looked")
    lens,_:=core.get(&f.cameras,camera)
    testing.expect(t,lens_on(lens,third.lens)==lens)

    mode_take(&f.follows,&f.states,&f.cameras,core.read(&f.worlds),{camera,third,{0.5,.Linear}},&f.problems)
    testing.expect(t,state.changes==1,"the mode it has does nothing")

    mode_take(&f.follows,&f.states,&f.cameras,core.read(&f.worlds),{camera,camera_preset(.Isometric),CAMERA_BLEND},&f.problems)
    testing.expect(t,state.changes==2 && !state.handing,"an Orbit with an angle of its own takes it")
    testing.expect(t,follow.target==body)

    broken:=third
    broken.follow.distance=-1
    mode_take(&f.follows,&f.states,&f.cameras,core.read(&f.worlds),{camera,broken,CAMERA_BLEND},&f.problems)
    testing.expect(t,has_problem(&f.problems,"camera.mode_invalid") && state.changes==2)
    testing.expect(t,follow.mode==.Orbit && follow.distance==camera_preset(.Isometric).follow.distance)

    lonely:=core.create(&f.entities)
    mode_take(&f.follows,&f.states,&f.cameras,core.read(&f.worlds),{lonely,third,CAMERA_BLEND},&f.problems)
    testing.expect(t,has_problem(&f.problems,"camera.mode_camera"),"a mode needs a render.Camera")
}

@(test)
a_mode_gives_a_camera_without_one_a_camera_follow :: proc(t:^testing.T) {
    f:=test_make(t)
    if f==nil {return}
    defer test_free(f)
    camera:=core.create(&f.entities)
    core.add(&f.cameras,camera,render.CAMERA_DEFAULT)
    test_world_settle(&f.w)
    mode_take(&f.follows,&f.states,&f.cameras,core.read(&f.worlds),{camera,camera_preset(.Side),CAMERA_BLEND},&f.problems)
    test_world_settle(&f.w)
    follow,ok:=core.get(&f.follows,camera)
    state,_:=core.get(&f.states,camera)
    testing.expect(t,ok && follow.target==core.NONE && state.changes==1 && state.blend==CAMERA_BLEND)
}

@(test)
the_dead_zone_lets_the_target_move_inside_it_along_the_axes_of_the_camera :: proc(t:^testing.T) {
    zone:=[3]f32{1,1,0}
    testing.expect(t,close_vec(dead_zone_follow({},{0.5,-0.5,0},zone,1),{}),"inside, the center stays")
    testing.expect(t,close_vec(dead_zone_follow({},{3,0,0},zone,1),{2,0,0}),"outside, it moves only what the target left it by")
    testing.expect(t,close_vec(dead_zone_follow({},{0,0,4},zone,1),{0,0,4}),"an axis without a zone follows")
    turned:=mm.quat_axis_angle({0,1,0},math.PI/2)
    testing.expect(t,close_vec(dead_zone_follow({},{0,0,-3},zone,turned),{0,0,-2}),"the box turns with the camera")
    testing.expect(t,close_vec(dead_zone_follow({1,2,3},{4,5,6},{},1),{4,5,6}),"without a zone it is the goal")
}

@(test)
the_pivot_leads_across_the_ground_up_to_its_limit :: proc(t:^testing.T) {
    follow:=Camera_Follow{look_ahead=0.5}
    testing.expect(t,close_vec(follow_lead(follow,{4,0,0}),{2,0,0}))
    follow.look_ahead_max=1
    testing.expect(t,close_vec(follow_lead(follow,{0,0,-4}),{0,0,-1}))
    testing.expect(t,follow_lead(Camera_Follow{},{9,0,9})==[3]f32{})
}

@(test)
a_blend_turns_around_the_pivot_and_narrows_the_field_in_its_tangent :: proc(t:^testing.T) {
    from:=render.View_Pose{position={0,0,5},rotation=1,fov=40*mm.RAD_PER_DEG,near=0.1,far=1000}
    to:=render.View_Pose{position={5,0,0},rotation=mm.quat_axis_angle({0,1,0},math.PI/2),fov=80*mm.RAD_PER_DEG,near=0.1,far=1000}
    half:=pose_mix(from,to,{},true,0.5)
    testing.expect(t,close(linalg.length(half.position),5) && close(half.position.x,half.position.z),"it keeps its distance from the pivot")
    straight:=pose_mix(from,to,{},false,0.5)
    testing.expect(t,close_vec(straight.position,{2.5,0,2.5}))
    testing.expect(t,close(math.tan(half.fov/2),(math.tan(from.fov/2)+math.tan(to.fov/2))/2))
    testing.expect(t,close_vec(pose_mix(from,to,{},true,0).position,from.position) && close_vec(pose_mix(from,to,{},true,1).position,to.position))
    eyes:=from
    eyes.layers=~HEAD_LAYER
    testing.expect(t,pose_mix(eyes,to,{},true,0.9).layers==~HEAD_LAYER,"leaving the eyes it keeps the head out until it is out")
    testing.expect(t,pose_mix(to,eyes,{},true,0.1).layers==0,"coming to the eyes it keeps the head until it arrives")
    testing.expect(t,pose_mix(to,eyes,{},true,1).layers==~HEAD_LAYER)
}

@(test)
a_dolly_zoom_brings_a_perspective_view_to_the_framing_of_an_orthographic_one :: proc(t:^testing.T) {
    persp:=render.View_Pose{position={0,0,10},rotation=1,projection=.Perspective,fov=60*mm.RAD_PER_DEG,near=0.1,far=1000}
    ortho:=render.View_Pose{position={0,0,20},rotation=1,projection=.Orthographic,fov=45*mm.RAD_PER_DEG,near=0.1,far=1000,height=8}
    start:=pose_mix(persp,ortho,{},false,0)
    testing.expect(t,start.projection==.Perspective && close_vec(start.position,persp.position) && close(start.fov,persp.fov) && close(start.near,persp.near))
    end:=pose_mix(persp,ortho,{},false,0.999)
    depth:=linalg.dot(-end.position,[3]f32{0,0,-1})
    testing.expect(t,end.projection==.Perspective && end.fov<4*mm.RAD_PER_DEG)
    testing.expectf(t,close(2*depth*math.tan(end.fov/2),ortho.height,0.05),"it sees the height of the orthographic one at the pivot: %v",2*depth*math.tan(end.fov/2))
    testing.expectf(t,close(end.position.z-end.near,ortho.position.z-ortho.near,0.5),"nothing nearer than the orthographic camera: %v",end.position.z-end.near)
    back:=pose_mix(ortho,persp,{},false,0.001)
    testing.expect(t,close_vec(back.position,end.position,0.5) && close(back.fov,end.fov),"from orthographic it is the same way back")
}

@(test)
a_view_blends_into_a_new_mode_from_what_it_drew_and_travels_with_its_body :: proc(t:^testing.T) {
    f:=test_make(t)
    if f==nil {return}
    defer test_free(f)
    camera,body:=core.create(&f.entities),core.create(&f.entities)
    core.add(&f.cameras,camera,render.CAMERA_DEFAULT)
    core.add(&f.follows,camera,Camera_Follow{mode=.Follow})
    test_place(f,camera,{})
    test_place(f,body,{})
    test_world_settle(&f.w)
    frame:=core.Frame_Time{dt=0.125,alpha=1}
    v:Camera_View
    update:=proc(f:^Camera_Test,v:^Camera_View,camera,body:core.Entity,frame:core.Frame_Time) {
        view_update(v,camera,{},body,core.read(&f.cameras),core.read(&f.follows),core.read(&f.states),core.read(&f.worlds),frame)
    }
    update(f,&v,camera,body,frame)
    testing.expect(t,v.camera==camera && !v.blending)

    core.add(&f.states,camera,Camera_Follow_State{changes=1,blend={0.5,.Linear}})
    test_world_settle(&f.w)
    test_place(f,camera,{10,0,0})
    update(f,&v,camera,body,frame)
    testing.expectf(t,v.blending && !v.cut && close(v.pose.position.x,2.5),"it starts from what it drew: %v",v.pose.position)
    test_place(f,body,{1,0,0})
    update(f,&v,camera,body,frame)
    testing.expectf(t,close(v.pose.position.x,1+9*0.5),"what it left travels with the body: %v",v.pose.position)
    update(f,&v,camera,body,frame)
    testing.expect(t,v.blending && close(v.pose.position.x,1+9*0.75))
    update(f,&v,camera,body,frame)
    testing.expect(t,!v.blending && close_vec(v.pose.position,{10,0,0}))
}

// A player who looks around during a blend into a mode turns what the view left too: it keeps
// the same place beside the new camera instead of lagging behind the look.
@(test)
what_a_view_left_turns_with_the_camera_it_blends_into :: proc(t:^testing.T) {
    f:=test_make(t)
    if f==nil {return}
    defer test_free(f)
    camera,body:=core.create(&f.entities),core.create(&f.entities)
    core.add(&f.cameras,camera,render.CAMERA_DEFAULT)
    core.add(&f.follows,camera,Camera_Follow{mode=.Follow})
    test_place(f,camera,{0,0,2})
    test_place(f,body,{})
    test_world_settle(&f.w)
    frame:=core.Frame_Time{dt=0.125,alpha=1}
    v:Camera_View
    view_update(&v,camera,{},body,core.read(&f.cameras),core.read(&f.follows),core.read(&f.states),core.read(&f.worlds),frame)
    core.add(&f.states,camera,Camera_Follow_State{changes=1,blend={0.5,.Linear}})
    test_world_settle(&f.w)
    test_place(f,camera,{0,0,4})
    view_update(&v,camera,{},body,core.read(&f.cameras),core.read(&f.follows),core.read(&f.states),core.read(&f.worlds),frame)
    testing.expectf(t,v.blending && close_vec(v.pose.position,{0,0,2.5}),"a quarter of the way: %v",v.pose.position)
    quarter:=mm.quat_axis_angle({0,1,0},math.PI/2)
    test_place(f,camera,{4,0,0},quarter)
    view_update(&v,camera,{},body,core.read(&f.cameras),core.read(&f.follows),core.read(&f.states),core.read(&f.worlds),frame)
    testing.expectf(t,close_vec(v.pose.position,{3,0,0}),"halfway between both, turned with the look: %v",v.pose.position)
    testing.expectf(t,abs(linalg.dot(v.pose.rotation,quarter))>0.9999,"looking where the camera looks: %v",v.pose.rotation)
}

@(test)
a_view_enters_and_leaves_an_override_with_its_blend_and_cuts_without_one :: proc(t:^testing.T) {
    f:=test_make(t)
    if f==nil {return}
    defer test_free(f)
    a,b,c:=core.create(&f.entities),core.create(&f.entities),core.create(&f.entities)
    for e,i in ([3]core.Entity{a,b,c}) {
        core.add(&f.cameras,e,render.CAMERA_DEFAULT)
        test_place(f,e,{0,f32(i)*10,0})
    }
    test_world_settle(&f.w)
    frame:=core.Frame_Time{dt=0.1,alpha=1}
    v:Camera_View
    update:=proc(f:^Camera_Test,v:^Camera_View,camera:core.Entity,through:Camera_Blend,frame:core.Frame_Time) {
        view_update(v,camera,through,core.NONE,core.read(&f.cameras),core.read(&f.follows),core.read(&f.states),core.read(&f.worlds),frame)
    }
    update(f,&v,a,{},frame)
    override:=Camera_Blend{0.4,.Linear}
    update(f,&v,b,override,frame)
    testing.expect(t,v.blending && close(v.pose.position.y,2.5),"it comes into the override")
    for _ in 0..<4 {update(f,&v,b,override,frame)}
    testing.expect(t,!v.blending && close(v.pose.position.y,10))
    update(f,&v,a,{},frame)
    testing.expect(t,v.blending && close(v.pose.position.y,7.5),"and leaves it with the same blend")
    for _ in 0..<4 {update(f,&v,a,{},frame)}
    update(f,&v,c,{},frame)
    testing.expect(t,!v.blending && v.cut && close(v.pose.position.y,20),"without a blend it cuts")
}

@(test)
a_camera_with_an_activation_is_seen_while_its_player_holds_the_action :: proc(t:^testing.T) {
    f:=test_make(t)
    if f==nil {return}
    defer test_free(f)
    base,aim,body,seat,stray:=core.create(&f.entities),core.create(&f.entities),core.create(&f.entities),core.create(&f.entities),core.create(&f.entities)
    AIM :: 5
    core.add(&f.cameras,base,render.CAMERA_DEFAULT)
    core.add(&f.cameras,aim,render.CAMERA_DEFAULT)
    core.add(&f.cameras,stray,render.CAMERA_DEFAULT)
    core.add(&f.follows,aim,Camera_Follow{mode=.Orbit,target=body})
    core.add(&f.activations,aim,Camera_Activation{action=AIM,blend={0.25,.Cubic_Out}})
    core.add(&f.activations,stray,CAMERA_ACTIVATION_DEFAULT)
    core.add(&f.parents,base,core.Parent{entity=body})
    core.add(&f.seats,seat,input.Seat{body=body})
    input.seat_runtime_edit(&f.seat_runtime,seat).actions.count=input.ACTION_CAPACITY
    test_world_settle(&f.w)
    core.hierarchy_settle(&f.hierarchy,core.read(&f.parents),&f.entities)
    select:=proc(f:^Camera_Test) {
        input.input_seat_index(core.ref(&f.entities),core.read(&f.seats),&f.seat_state,&f.problems)
        camera_select(core.ref(&f.entities),core.read(&f.cameras),&f.selected,&f.requests,core.read(&f.activations),core.read(&f.follows),core.read(&f.parents),core.read(&f.seats),core.ref(&f.seat_state),core.ref(&f.seat_runtime),&f.problems)
    }

    select(f)
    testing.expect(t,first_of(camera_selected(core.ref(&f.selected),core.read(&f.seats),core.read(&f.cameras),core.ref(&f.hierarchy),core.read(&f.carried),seat))==base,"without the action, the camera of the body")
    testing.expect(t,!has_problem(&f.problems,"camera.activation"),"an unassigned activation waits for an action")
    core.edit(&f.activations,stray).action=input.Action(input.ACTION_CAPACITY)
    select(f)
    testing.expect(t,has_problem(&f.problems,"camera.activation"),"an invalid action is reported")

    held:=input.seat_runtime_edit(&f.seat_runtime,seat)
    held.actions.states[AIM].down=true
    select(f)
    chosen,blend:=camera_selected(core.ref(&f.selected),core.read(&f.seats),core.read(&f.cameras),core.ref(&f.hierarchy),core.read(&f.carried),seat)
    testing.expect(t,chosen==aim && blend.seconds==0.25,"while it is held, the camera it brings, with its blend")

    held.actions.states[AIM].down=false
    select(f)
    testing.expect(t,first_of(camera_selected(core.ref(&f.selected),core.read(&f.seats),core.read(&f.cameras),core.ref(&f.hierarchy),core.read(&f.carried),seat))==base,"and back once it is let go")
}

// On the side of a planet, where the up of a character is +X, the eyes sit
// above its feet along that up and look level with its ground; between two
// ticks in which its up turned, the camera turns with its place, not at once.
@(test)
the_eyes_sit_along_the_vertical_of_a_character_on_a_planet :: proc(t:^testing.T) {
    f:=test_make(t)
    if f==nil {return}
    defer test_free(f)
    camera,body:=core.create(&f.entities),core.create(&f.entities)
    side:=mm.quat_between({0,1,0},{1,0,0})
    test_place(f,body,{20,0,0},side)
    test_place(f,camera,{})
    core.add(&f.transforms,camera,core.Transform{rotation=1,scale={1,1,1}})
    test_world_settle(&f.w)
    follow:=Camera_Follow{target=body,mode=.Eyes,offset={0,1.6,0}}
    state:Camera_Follow_State
    follow_one(camera,&follow,&state,body,&f.transforms,core.read(&f.worlds),core.read(&f.parents),
               core.read(&f.moves),side,nil,core.FRAME_TIME_DEFAULT,1.0/60)
    eyes,_:=core.get(&f.transforms,camera)
    testing.expectf(t,close_vec(eyes.position,{21.6,0,0}),"the eyes are along the up of the character: %v",eyes.position)
    testing.expect(t,close_vec(mm.quat_rotate(eyes.rotation,{0,1,0}),{1,0,0}),"the eyes look level with its ground")

    // The up turned from +Y to +X in the last tick: halfway through the frame the camera is halfway.
    placed:=core.World_Transform{transform={position={20,0,0},rotation=side,scale={1,1,1}}}
    placed.previous={position={20,0,0},rotation=1,scale={1,1,1}}
    halfway:=vertical_between(side,placed,0.5)
    up:=mm.quat_rotate(halfway,{0,1,0})
    testing.expectf(t,close_vec(up,linalg.normalize([3]f32{1,1,0})),"halfway between the ups of its ticks: %v",up)
    testing.expect(t,vertical_between(side,placed,1)==side && close_vec(mm.quat_rotate(vertical_between(side,placed,0),{0,1,0}),{0,1,0}))
}

// The offset grows with the pitch toward look_up_offset looking up (negative pitch of the orbit)
// and look_down_offset looking down, and a pitch that is not a number adds nothing.
@(test)
look_offset_follows_the_pitch :: proc(t:^testing.T) {
    follow:=Camera_Follow{look_up_offset={0,0.25,-0.1},look_down_offset={0.1,-0.2,0}}
    Case :: struct {pitch:f32,offset:[3]f32}
    cases:=[]Case{
        {0,{}},
        {-0.5*math.PI,{0,0.25,-0.1}},
        {-math.PI,{0,0.25,-0.1}},
        {0.25*math.PI,{0.05,-0.1,0}},
        {math.nan_f32(),{}},
    }
    for c in cases {
        got:=look_offset(follow,c.pitch)
        testing.expectf(t,linalg.length(got-c.offset)<1e-5,"pitch %v gives %v",c.pitch,got)
    }
}

// The keys of a shake are std/anim keys: cubic ones with their slopes give the samples of a cubic
// Hermite through them, and outside them it holds their first and last values.
@(test)
a_shake_joins_its_keys_by_their_slopes :: proc(t:^testing.T) {
    s:=Shake_Sequence{length=10,scale=1,count=3}
    s.keys[0]={time=0.5,interpolation=.Cubic,tangents=true}
    s.keys[1]={time=1.5,value={2,0,0,0},interpolation=.Cubic,tangents=true}
    s.keys[2]={time=2.5,interpolation=.Cubic,tangents=true,in_slope={-4,0,0,0},out_slope={-4,0,0,0}}
    pitch :: proc(s:Shake_Sequence,time:f32) -> f32 {
        s:=s
        turn,_:=shake_sequence_at(&s,time)
        return 2*math.asin(clamp(imag(turn),-1,1))
    }
    // The samples of the cubic Hermite of the same keys, flat at the first two.
    cases:=[]struct{time,pitch:f32}{{0,0},{1,1},{1.5,2},{2,1.5},{3,0}}
    for c in cases {testing.expectf(t,abs(pitch(s,c.time)-c.pitch)<1e-4,"at %v s: %v",c.time,pitch(s,c.time))}
    s.count=0
    testing.expect(t,pitch(s,1)==0,"a shake without keys adds nothing")
}

// A camera turns its view and widens its perspective lens by the shakes asked of it, at their rate
// and scale, blended in and out, until they end; one asked again while it plays starts over when
// single and adds another when not.
@(test)
a_camera_plays_sequence_shakes_over_its_view_until_they_end :: proc(t:^testing.T) {
    f:=test_make(t)
    if f==nil {return}
    defer test_free(f)
    camera,body:=core.create(&f.entities),core.create(&f.entities)
    test_place(f,body,{})
    test_place(f,camera,{})
    core.add(&f.transforms,camera,core.Transform{rotation=1,scale={1,1,1}})
    core.add(&f.follows,camera,Camera_Follow{target=body,mode=.Eyes,offset={0,1.6,0}})
    test_world_settle(&f.w)
    problems:core.Problems
    nod:Shake_Sequence
    nod.keys[0]={value={0.1,0,0,0}}
    nod.count=1
    nod.length,nod.rate,nod.scale,nod.blend_in,nod.blend_out=1,2,0.5,0.1,0.1
    camera_shake(&f.shakes,camera,nod)
    shakes_take(&f.follows,&f.states,&f.shakes,&problems)
    // 0.05 s in, a quarter of the way through blend_in 0.1 at weight 0.5 x 0.1 rad.
    testing.expectf(t,abs(shake_test_look(f,camera,body,0.05)-0.025)<1e-4,"blending in")
    testing.expectf(t,abs(shake_test_look(f,camera,body,0.2)-0.05)<1e-4,"at full weight: scale times its key")
    // The sequence lasts 1 s at rate 2: 0.5 s of play, the last 0.1 blending out.
    testing.expectf(t,abs(shake_test_look(f,camera,body,0.2)-0.025)<1e-4,"blending out at 0.45 s")
    testing.expect(t,shake_test_look(f,camera,body,0.1)==0,"ended: the view is its own again")
    state:=core.staged(&f.states,camera)
    testing.expect(t,state.shakes[0].sequence.length==0,"and its slot is free")

    swing:=nod
    swing.single,swing.id=true,7
    camera_shake(&f.shakes,camera,swing)
    camera_shake(&f.shakes,camera,swing)
    camera_shake(&f.shakes,camera,nod)
    shakes_take(&f.follows,&f.states,&f.shakes,&problems)
    playing:=0
    slots:=state.shakes
    for p in slots {
        if p.sequence.length>0 {playing+=1}
    }
    testing.expect_value(t,playing,2)
    // A change of mode (a dash camera) does not cut what plays.
    core.add(&f.cameras,camera,render.Camera{fov=1,near=0.1,active=true})
    test_world_settle(&f.w)
    setup:=Camera_Setup{follow={mode=.Eyes,offset={0,1.5,0}},lens={fov=1.2,near=0.1}}
    mode_take(&f.follows,&f.states,&f.cameras,core.read(&f.worlds),{camera=camera,setup=setup},&problems)
    following,_:=core.get(&f.follows,camera)
    state=core.staged(&f.states,camera)
    kept:=state.shakes
    still:=0
    for p in kept {
        if p.sequence.length>0 {still+=1}
    }
    testing.expect(t,following.offset.y==1.5 && still==2,"the mode is taken and its shakes go on")

    camera_shake(&f.shakes,camera,{})
    camera_shake(&f.shakes,body,nod)
    shakes_take(&f.follows,&f.states,&f.shakes,&problems)
    testing.expect(t,core.problem_find(&problems,camera,"camera.shake")!=nil,"a shake without length is a problem")
    testing.expect(t,core.problem_find(&problems,body,"camera.shake")!=nil,"and one asked of what does not follow")

    zoom:Shake_Sequence
    zoom.keys[0]={value={0,0,0,0.2}}
    zoom.count=1
    zoom.length,zoom.scale=1,0.5
    camera_shake(&f.shakes,camera,zoom)
    shakes_take(&f.follows,&f.states,&f.shakes,&problems)
    lens:=core.edit(&f.cameras,camera)
    shake_test_look(f,camera,body,0.1)
    testing.expectf(t,close(lens.fov,1.3,1e-5),"the lens of its mode plus scale times its key: %v",lens.fov)
    shake_test_look(f,camera,body,0.1)
    testing.expectf(t,close(lens.fov,1.3,1e-5),"and not more each frame: %v",lens.fov)
    lens.projection=.Orthographic
    shake_test_look(f,camera,body,0.1)
    testing.expect(t,lens.fov==1.2,"an orthographic lens keeps its own")
    lens.projection=.Perspective
    for &p in state.shakes {
        if p.sequence.keys[0].value.w>0 {p.sequence.scale=100}
    }
    shake_test_look(f,camera,body,0.1)
    testing.expect(t,lens.fov==render.CAMERA_FOV_MAX,"and a perspective one stays below pi")
    shake_test_look(f,camera,body,1)
    testing.expect(t,lens.fov==1.2,"ended: the lens is its own again")
}

// How far up the camera looks after following its body dt seconds.
@(private="file")
shake_test_look :: proc(f:^Camera_Test,camera,body:core.Entity,dt:f32) -> f32 {
    following,_:=core.get(&f.follows,camera)
    state:=core.staged(&f.states,camera)
    follow_one(camera,&following,state,body,&f.transforms,core.read(&f.worlds),
               core.read(&f.parents),
               core.read(&f.moves),1,nil,{dt=dt,alpha=1},dt,core.edit(&f.cameras,camera))
    placed,_:=core.get(&f.transforms,camera)
    ahead:=mm.quat_forward(placed.rotation)
    return math.asin(ahead.y) // how far up it looks
}

// An Orbit asked to look at a point turns by what takes it from where it looks
// now to where its pivot sees the point; what does not orbit by itself refuses.
@(test)
an_orbit_turns_to_look_at_a_point_from_its_pivot :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    input_queue:Camera_Input
    follow:=Camera_Follow{mode=.Orbit}
    state:=Camera_Follow_State{ready=true,looking={0.3,0.1}}
    state.pivot.position={0,2,0}
    testing.expect(t,camera_look_toward(&input_queue,core.Entity(1),follow,state,{5,2,0}))
    looks:=input_queue.looks.items
    if !testing.expect_value(t,len(looks),1) {return}
    testing.expect(t,close(looks[0].yaw,-f32(math.PI)/2-0.3) && close(looks[0].pitch,-0.1))
    for mode in ([]Camera_Mode{.Follow,.Eyes}) {
        other:=follow
        other.mode=mode
        testing.expect(t,!camera_look_toward(&input_queue,core.Entity(1),other,state,{5,2,0}))
    }
    follow.aim=true
    testing.expect(t,!camera_look_toward(&input_queue,core.Entity(1),follow,state,{5,2,0}))
}

// Some time after it was last turned, an Orbit comes back behind a target that
// goes away from it, and keeps its yaw while the target walks toward it or
// across it relative to the camera, which chasing would spin without end.
@(test)
an_orbit_recenters_only_behind_a_target_that_goes_away :: proc(t:^testing.T) {
    f:=test_make(t)
    if f==nil {return}
    defer test_free(f)
    camera,body:=core.create(&f.entities),core.create(&f.entities)
    core.add(&f.transforms,camera,core.Transform{rotation=1,scale={1,1,1}})
    test_place(f,body,{})
    test_world_settle(&f.w)
    TICK :: f32(1.0/60)
    Case :: struct {name:string,heading:f32,relative,turns:bool} // heading: yaw of the walk, from the camera's when relative
    cases:=[?]Case{
        {"away along a heading of the world",1,false,true},
        {"diagonally away from the camera",math.PI/4,true,true},
        {"toward the camera",math.PI,true,false},
        {"across the camera",math.PI/2,true,false},
        {"diagonally toward the camera",-3*math.PI/4,true,false},
    }
    for c in cases {
        follow:=Camera_Follow{target=body,mode=.Orbit,distance=4,recenter=0.5}
        state:Camera_Follow_State
        position:[3]f32
        for _ in 0..<180 {
            heading:=c.heading+(c.relative?state.looking.x:0)
            step:=mm.quat_rotate(mm.quat_axis_angle({0,1,0},heading),[3]f32{0,0,-1})*3*TICK
            placed:=core.World_Transform{transform={position=position+step,rotation=1,scale={1,1,1}}}
            placed.previous={position=position,rotation=1,scale={1,1,1}}
            core.edit(&f.worlds,body)^=placed
            position+=step
            follow_one(camera,&follow,&state,body,&f.transforms,core.read(&f.worlds),
                       core.read(&f.parents),core.read(&f.moves),mm.QUAT_IDENTITY,nil,
                       core.Frame_Time{dt=TICK,alpha=1},TICK)
        }
        switch {
        case !c.turns:
            testing.expectf(t,close(state.looking.x,0,1e-5),"%s: the camera keeps its yaw, not %v",c.name,state.looking.x)
        case c.relative:
            testing.expectf(t,abs(state.looking.x)>0.5,"%s: the camera comes around behind, at %v",c.name,state.looking.x)
        case:
            testing.expectf(t,close(state.looking.x,c.heading,0.05),"%s: the camera comes behind, at %v",c.name,state.looking.x)
        }
    }
}

// A wall 5 m from where the arm starts, along any direction.
@(private="file")
wall_probe :: proc(
    user:rawptr,sample:^core.World_Sample,from,to:mm.Vec3,radius:f32,ignore:core.Entity,
) -> (f32,bool) {
    length:=linalg.length(to-from)
    if length<5 {return 0,false}
    return 5/length,true
}

// Modifiers add to the setup of a camera by their weights, each blending in and out on its own: one
// asked again while it blends out goes back up from where it was, a released one leaves its slot.
// The field of view and the arm stay within their limits, the arm a modifier lengthens stops at
// what the probe finds, and the lens of the setup, the shakes and the modifiers add up without
// one frame adding to the last.
@(test)
camera_modifiers_add_up_with_their_own_blends :: proc(t:^testing.T) {
    f:=test_make(t)
    if f==nil {return}
    defer test_free(f)
    camera,body:=core.create(&f.entities),core.create(&f.entities)
    test_place(f,body,{})
    test_place(f,camera,{})
    core.add(&f.transforms,camera,core.Transform{rotation=1,scale={1,1,1}})
    orbit:=Camera_Follow{target=body,mode=.Orbit,offset={0,1.6,0},distance=4,probe_radius=0.2}
    core.add(&f.follows,camera,orbit)
    core.add(&f.cameras,camera,render.Camera{projection=.Perspective,fov=1,near=0.1,active=true})
    test_world_settle(&f.w)
    problems:core.Problems
    // One frame as camera_follow runs it: the lens back to its own, then what was asked, then the view.
    Seen :: struct {fov,arm,roll,pivot_y:f32,ahead:[3]f32}
    frame :: proc(f:^Camera_Test,camera,body:core.Entity,dt:f32,problems:^core.Problems,query:core.World_Query={}) -> Seen {
        lens:=core.edit(&f.cameras,camera)
        state:=follow_state(&f.states,camera,problems)
        lens_restore(lens,state)
        shakes_take(&f.follows,&f.states,&f.shakes,problems)
        modifiers_take(&f.follows,&f.states,&f.modifiers,problems)
        following,_:=core.get(&f.follows,camera)
        probe:=Arm_Probe{query=query,ignore=body}
        follow_one(camera,&following,state,body,&f.transforms,core.read(&f.worlds),
                   core.read(&f.parents),core.read(&f.moves),1,&probe,{dt=dt,alpha=1},dt,lens)
        placed,_:=core.get(&f.transforms,camera)
        pivot:=[3]f32{0,following.offset.y,0}
        for p in state.modifiers {if p.weight>0 {pivot.y+=p.modifier.offset.y*p.weight}}
        up:=mm.quat_rotate(placed.rotation,{0,1,0})
        return {lens.fov,linalg.length(placed.position-pivot),math.atan2(-up.x,up.y),pivot.y,mm.quat_forward(placed.rotation)}
    }
    sprint:=Camera_Modifier{id=1,fov=0.2,distance=2,blend_in=0.4,blend_out=0.4}
    crouch:=Camera_Modifier{id=2,fov=0.1,offset={0,-0.5,0},roll=0.1,blend_in=0.1,blend_out=0.2}
    camera_modifier(&f.modifiers,camera,sprint)
    camera_modifier(&f.modifiers,camera,crouch)
    Step :: struct {ask,release:[]u32,fov,arm,roll:f32,what:string}
    steps:=[]Step{
        {ask={1,2},fov=1.15,arm=4.5,roll=0.1,what="the sprint a quarter in, the crouch whole"},
        {fov=1.2,arm=5,roll=0.1,what="the sprint halfway in"},
        {release={1},fov=1.15,arm=4.5,roll=0.1,what="the sprint released blends out from where it was"},
        {ask={1},fov=1.2,arm=5,roll=0.1,what="asked again, it goes back up from there, not from 0"},
        {release={2},fov=1.2,arm=5.5,roll=0.05,what="the crouch blends out over its own blend_out"},
        {fov=1.2,arm=6,roll=0,what="the crouch left, the sprint whole"},
    }
    for s,i in steps {
        if i>0 {
            for id in s.ask {camera_modifier(&f.modifiers,camera,sprint if id==1 else crouch)}
            for id in s.release {camera_modifier_release(&f.modifiers,camera,id)}
        }
        seen:=frame(f,camera,body,0.1,&problems)
        testing.expectf(t,close(seen.fov,s.fov,1e-4) && close(seen.arm,s.arm,1e-3) && close(seen.roll,s.roll,1e-3),"%s: %v",s.what,seen)
    }
    state:=core.staged(&f.states,camera)
    playing:=0
    for p in state.modifiers {if modifier_playing(p) {playing+=1}}
    testing.expect_value(t,playing,1)
    // A turn moves the view and not the arm.
    before,_:=core.get(&f.transforms,camera)
    camera_modifier(&f.modifiers,camera,{id=3,pitch=0.1,yaw=0.2})
    frame(f,camera,body,0,&problems)
    after,_:=core.get(&f.transforms,camera)
    testing.expect(t,linalg.length(after.position-before.position)<1e-4)
    ahead:=mm.quat_rotate(linalg.quaternion_inverse(before.rotation)*after.rotation,[3]f32{0,0,-1})
    testing.expect(t,close(math.asin(ahead.y),0.1,1e-3) && close(math.atan2(-ahead.x,-ahead.z),0.2,1e-3))
    camera_modifier_release(&f.modifiers,camera,3)

    // The lens stays within its limits and the arm is 0 or more.
    camera_modifier(&f.modifiers,camera,{id=3,fov=10,distance=-100})
    seen:=frame(f,camera,body,0.1,&problems)
    testing.expectf(t,seen.fov==render.CAMERA_FOV_MAX && close(seen.arm,0),"the widest lens and no arm: %v",seen)
    camera_modifier(&f.modifiers,camera,{id=3,fov=-10})
    seen=frame(f,camera,body,0.1,&problems)
    testing.expectf(t,seen.fov==CAMERA_FOV_MIN && close(seen.arm,6),"the narrowest lens: %v",seen)
    // The yaw and pitch of a modifier turn the view left and up, and the arm stays where it was.
    camera_modifier(&f.modifiers,camera,{id=3,yaw=0.3,pitch=0.2})
    seen=frame(f,camera,body,0.1,&problems)
    turned:=mm.quat_forward(mm.quat_from_euler({0.2,0.3,0}))
    testing.expectf(t,linalg.length(seen.ahead-turned)<1e-4 && close(seen.arm,6),"it looks to %v: %v",turned,seen)
    camera_modifier_release(&f.modifiers,camera,3)
    frame(f,camera,body,0.1,&problems)

    // The arm the sprint lengthens to 6 m stops at a wall 5 m away.
    seen=frame(f,camera,body,0.1,&problems,{sweep_drawn=wall_probe})
    testing.expectf(t,seen.arm<=5+1e-3,"the probe sees the arm with what the modifiers add: %v",seen)
    seen=frame(f,camera,body,0.1,&problems)

    // The lens of a setup, a shake and the modifiers add up, and do not grow frame to frame.
    zoom:Shake_Sequence
    zoom.keys[0]={value={0,0,0,0.05}}
    zoom.count,zoom.length,zoom.scale=1,10,1
    camera_shake(&f.shakes,camera,zoom)
    seen=frame(f,camera,body,0.1,&problems)
    testing.expectf(t,close(seen.fov,1.25,1e-4),"the lens, the shake and the sprint: %v",seen.fov)
    seen=frame(f,camera,body,0.1,&problems)
    testing.expectf(t,close(seen.fov,1.25,1e-4),"and not more the next frame: %v",seen.fov)
    lens_restore(core.edit(&f.cameras,camera),core.staged(&f.states,camera))
    setup:=Camera_Setup{follow=orbit,lens={projection=.Perspective,fov=0.8,near=0.1}}
    mode_take(&f.follows,&f.states,&f.cameras,core.read(&f.worlds),{camera=camera,setup=setup},&problems)
    seen=frame(f,camera,body,0.1,&problems)
    testing.expectf(t,close(seen.fov,1.05,1e-4),"a new setup takes the place of the lens, under what is added: %v",seen.fov)

    camera_modifier(&f.modifiers,body,sprint)
    camera_modifier(&f.modifiers,camera,{id=4,blend_in=-1})
    for id in u32(10)..<u32(10+CAMERA_MODIFIERS) {camera_modifier(&f.modifiers,camera,{id=id})}
    frame(f,camera,body,0.1,&problems)
    testing.expect(t,core.problem_find(&problems,body,"camera.modifier")!=nil,"one asked of what does not follow is a problem")
    testing.expect(t,core.problem_find(&problems,camera,"camera.modifier")!=nil,"and one with a negative blend")
    testing.expect(t,core.problem_find(&problems,camera,"camera.modifiers_full")!=nil,"and one more than fit")
}

// The side probe shortens the shoulder. The arm must start there and use the
// same sample even when the orbit turns between ticks.
@(test)
both_orbit_segments_probe_at_the_displayed_pivot :: proc(t:^testing.T) {
    f:=test_make(t)
    if f==nil {return}
    defer test_free(f)
    camera,body:=core.create(&f.entities),core.create(&f.entities)
    core.add(&f.transforms,camera,core.TRANSFORM_IDENTITY)
    test_place(f,body,{3,0,0})
    test_world_settle(&f.w)
    core.edit(&f.worlds,body).previous.position={1,0,0}
    Calls :: struct {starts,ends:[2]mm.Vec3,count:int}
    sweep :: proc(
        user:rawptr,sample:^core.World_Sample,from,to:mm.Vec3,radius:f32,ignore:core.Entity,
    ) -> (f32,bool) {
        calls:=cast(^Calls)user
        if sample==nil || sample.alpha!=0.5 || radius!=0.2 || ignore==core.NONE {return 0,false}
        if calls.count>=2 {return 0,false}
        calls.starts[calls.count],calls.ends[calls.count]=from,to
        calls.count+=1
        return 0.5,true
    }
    calls:Calls
    sample:=core.World_Sample{worlds=core.read(&f.worlds),alpha=0.5}
    probe:=Arm_Probe{{user=&calls,sweep_drawn=sweep},&sample,body}
    follow:=Camera_Follow{mode=.Orbit,shoulder={1,0},distance=4,probe_radius=0.2,yaw=math.PI/2}
    state:Camera_Follow_State
    follow_one(camera,&follow,&state,body,&f.transforms,core.read(&f.worlds),core.read(&f.parents),
               core.read(&f.moves),1,&probe,{dt=1.0/120,alpha=sample.alpha},1.0/60)
    testing.expect_value(t,calls.count,2)
    testing.expect(t,close_vec(calls.starts[0],{2,0,0}) && close_vec(calls.ends[0],{2,0,-1}))
    testing.expect(t,close_vec(calls.starts[1],{2,0,-0.5}) && close_vec(calls.ends[1],{6,0,-0.5}))
    placed,_:=core.get(&f.transforms,camera)
    testing.expect(t,close_vec(placed.position,{4,0,-0.5}))
}

@(test)
shake_replay_starts_only_new_content :: proc(t:^testing.T) {
    f:=test_make(t)
    if f==nil {return}
    defer test_free(f)
    camera:=core.create(&f.entities)
    core.add(&f.follows,camera,Camera_Follow{mode=.Eyes})
    test_world_settle(&f.w)
    time:=core.Time{playing=true,tick=7}
    nod:=Shake_Sequence{length=1,count=1,scale=1}
    nod.keys[0].value.x=0.1
    camera_shake(&f.shakes,camera,nod)
    camera_shake(&f.shakes,camera,nod)
    camera_shakes_filter(&f.shakes,time)
    testing.expect_value(t,len(f.shakes.queue.items),2)
    shakes_take(&f.follows,&f.states,&f.shakes,nil)
    time.resimulating=true
    other:=nod
    other.keys[0].value.x=0.2
    for _ in 0..<2 {
        camera_shake(&f.shakes,camera,nod)
        camera_shake(&f.shakes,camera,nod)
        camera_shake(&f.shakes,camera,other)
        camera_shakes_filter(&f.shakes,time)
        testing.expect_value(t,len(f.shakes.queue.items),1)
    }
    shakes_take(&f.follows,&f.states,&f.shakes,nil)
    state:=core.staged(&f.states,camera)
    if !testing.expect(t,state!=nil) {return}
    testing.expect(t,state.shakes[0].sequence==nod && state.shakes[1].sequence==nod &&
                     state.shakes[2].sequence==other && state.shakes[3].sequence.length==0)
}
