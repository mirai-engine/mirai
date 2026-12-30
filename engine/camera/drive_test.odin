package camera

import "core:math"
import "core:testing"
import "mirai:core"
import input "mirai:engine/input"
import render "mirai:engine/render"
import scene "mirai:engine/scene"
import "mirai:host"
import mm "mirai:std/math"

// What the seats read to drive their bodies and turn their cameras.
@(private)
@(test_world)
Drive_World :: struct {
    using world:Test_World,
    seats:core.Table(input.Seat),
    moves:core.Table(input.Move_Input),
    follows:core.Table(Camera_Follow),
    states:core.Table(Camera_Follow_State),
    cameras:core.Table(render.Camera),
    transforms:core.Table(core.Transform),
    worlds:core.Table(core.World_Transform),
    parents:core.Table(core.Parent),
    verticals:core.Table(core.Vertical),
    remotes:core.Table(core.Remote),
    hierarchy:core.Hierarchy,
    carried:core.Table(core.Carried),
    seat_state:input.Seats,
    seat_runtime:input.Seat_States,
    shown:Cameras,
    views:Camera_Views,
    frame:input.Frame_Actions,
    look_input:Camera_Input,
    changes:Camera_Changes,
    shakes:Camera_Shakes,
    modifiers:Camera_Modifiers,
    queries:core.World_Queries,
    bindings:input.Input_Map,
    free:Free_Camera,
    origin:scene.Play_Origin,
    seat_requests:input.Seat_Requests,
    network:core.Network,
    chosen:render.View_Camera,
    view_bodies:render.View_Bodies,
    slot_views:input.Slot_Views,
    requests:Camera_Requests,
    activations:core.Table(Camera_Activation),
}

@(private="file") DRIVE_LOOK :: input.Action(0)
@(private="file") DRIVE_MOVE :: input.Action(1)

@(private="file")
drive_init :: proc(t:^testing.T,w:^Drive_World) -> bool {
    test_world_init(t,w) or_return
    input.input_map_action(&w.bindings,DRIVE_LOOK,.Axis2)
    input.input_map_action(&w.bindings,DRIVE_MOVE,.Axis2)
    return true
}

// A body at the origin facing -Z, driven by a seat that pushes forward,
// moved the look 10 points right and saw the game through view; with a camera
// of mode under it, or none.
@(private="file")
drive_body :: proc(w:^Drive_World,camera_rotation:mm.Quat,follow:Maybe(Camera_Follow),camera:=true,view:=input.Seat_View{}) -> (seat,body,eye:core.Entity) {
    seat,body=core.create(&w.entities),core.create(&w.entities)
    actions:input.Actions
    actions.count=2
    actions.states[DRIVE_LOOK].vector={10,0}
    actions.states[DRIVE_MOVE].vector={0,1}
    core.add(&w.seats,seat,input.Seat{slot=1,remote=true,body=body})
    input.seat_runtime_edit(&w.seat_runtime,seat).actions=actions
    input.seat_runtime_edit(&w.seat_runtime,seat).view=view
    core.add(&w.worlds,body,core.World_Transform{transform={rotation=1,scale=1}})
    core.add(&w.moves,body,input.Move_Input{look_yaw=0.5})
    if !camera {return}
    eye=core.create(&w.entities)
    core.add(&w.parents,eye,core.Parent{entity=body})
    core.add(&w.cameras,eye,render.CAMERA_DEFAULT)
    core.add(&w.worlds,eye,core.World_Transform{transform={rotation=camera_rotation,scale=1}})
    if f,has:=follow.?;has {core.add(&w.follows,eye,f)}
    return
}

@(private="file")
drive_settle :: proc(w:^Drive_World) {
    test_world_settle(w)
    core.hierarchy_settle(&w.hierarchy,core.read(&w.parents),&w.entities)
}

@(private="file")
drive_run :: proc(w:^Drive_World,problems:^core.Problems) {
    drive_settle(w)
    camera_drive(
        &w.moves,
        {state=core.ref(&w.seat_state),runtime=core.ref(&w.seat_runtime),seats=core.read(&w.seats),base=DRIVE_MOVE},
        {state=core.ref(&w.seat_state),runtime=core.ref(&w.seat_runtime),seats=core.read(&w.seats),base=DRIVE_LOOK},
        core.ref(&w.bindings),
        {sight={shown=core.ref(&w.shown),seats=core.read(&w.seats),cameras=core.read(&w.cameras),
                hierarchy=core.ref(&w.hierarchy),carried=core.read(&w.carried),worlds=core.read(&w.worlds)},
         follows=core.read(&w.follows),parents=core.read(&w.parents),
         locals=core.read(&w.transforms),verticals=core.read(&w.verticals)},
        core.read(&w.remotes),problems,nil,
    )
}

@(private="file")
drive_holds :: proc(w:^Drive_World,problems:^core.Problems) {
    drive_settle(w)
    camera_select(core.ref(&w.entities),core.read(&w.cameras),&w.shown,&w.requests,core.read(&w.activations),core.read(&w.follows),core.read(&w.parents),core.read(&w.seats),core.ref(&w.seat_state),core.ref(&w.seat_runtime),problems)
}

@(private="file")
drive_follow :: proc(w:^Drive_World,problems:^core.Problems,dt:f32,tick:=u64(0)) {
    drive_settle(w)
    camera_follow(
        &w.follows,&w.states,&w.cameras,&w.transforms,
        {world=core.world_read(test_world_ref(w)),worlds=core.read(&w.worlds),parents=core.read(&w.parents),
         moves=core.read(&w.moves),shown=core.ref(&w.shown),
         look_actions={actions=core.ref(&w.frame),state=core.ref(&w.seat_state),runtime=core.ref(&w.seat_runtime),
                       seats=core.read(&w.seats),base=DRIVE_LOOK},
         queries=core.ref(&w.queries),verticals=core.read(&w.verticals)},
        &w.look_input,&w.changes,{dt=dt,alpha=1},{dt=dt,tick=tick},problems,&w.shakes,&w.modifiers,
    )
}

// Forward comes from what the seat sees: where the body looks for a camera
// that looks with it, which the look turns within its pitch limits, from where
// the camera it saw before looked when that one turned apart; where its view
// looks for another, and the body faces its move, whatever the cameras of this
// end did; -Z without a camera. What another end decides is left as it was.
@(test)
a_seat_drives_toward_the_forward_of_the_camera_it_sees :: proc(t:^testing.T) {
    w:=new(Drive_World)
    defer free(w)
    if !drive_init(t,w) {return}
    defer test_world_destroy(w)
    turned:=f32(0.5)-10*input.LOOK_SPEED
    with_body:=input.Seat_View{kind=.Body}
    // The camera of this end looks along -Z; the seat saw along +X.
    apart:=input.Seat_View{yaw=-math.PI/2,kind=.Apart}
    Case :: struct {name:string,follow:Maybe(Camera_Follow),camera:bool,view:input.Seat_View,yaw:f32,remote:bool,turn:f32,steers:bool}
    cases:=[]Case{
        {name="eyes",follow=Camera_Follow{mode=.Eyes},camera=true,view=with_body,yaw=turned},
        {name="an orbit that aims",follow=Camera_Follow{mode=.Orbit,aim=true},camera=true,view=with_body,yaw=turned},
        {name="an orbit that aims after one apart",follow=Camera_Follow{mode=.Orbit,aim=true},camera=true,view=apart,yaw=-math.PI/2-10*input.LOOK_SPEED},
        {name="a camera on the body",camera=true,view=with_body,yaw=turned},
        {name="an orbit",follow=Camera_Follow{mode=.Orbit,turn=true},camera=true,view=apart,yaw=-math.PI/2},
        {name="no camera",yaw=0},
        {name="ground that turns",follow=Camera_Follow{mode=.Eyes},camera=true,view=with_body,yaw=turned+0.1,turn=0.1},
        {name="another end decides it",follow=Camera_Follow{mode=.Eyes},camera=true,view=with_body,yaw=0.5,remote=true},
        // A boat behind its orbit: it looks where the view looks, and its move is its own to write.
        {name="a body that steers itself",follow=Camera_Follow{mode=.Orbit,turn=true},camera=true,view=apart,yaw=-math.PI/2,steers=true},
    }
    bodies:=make([]core.Entity,len(cases),context.temp_allocator)
    for c,i in cases {
        _,bodies[i],_=drive_body(w,1,c.follow,c.camera,c.view)
        if c.remote {core.add(&w.remotes,bodies[i],core.Remote{})}
        if c.turn!=0 {core.add(&w.verticals,bodies[i],core.Vertical{frame=1,turn=c.turn})}
        if c.steers {core.staged(&w.moves,bodies[i]).frame=.Body}
    }
    problems:core.Problems
    drive_run(w,&problems)
    for c,i in cases {
        move,_:=core.get(&w.moves,bodies[i])
        testing.expectf(t,abs(mm.angle_wrap(move.look_yaw-c.yaw))<1e-4,"%s: it looks at yaw %v, not %v",c.name,move.look_yaw,c.yaw)
        ahead:=c.remote || c.steers?[3]f32{}:mm.quat_rotate(mm.quat_axis_angle({0,1,0},c.yaw),[3]f32{0,0,-1})
        testing.expectf(t,linalg_close(move.move,ahead),"%s: it goes %v, not %v",c.name,move.move,ahead)
    }
    testing.expect_value(t,problems.count,0)

    // A look that is no Axis2 in the input map is a problem of the body, which is left as it was.
    input.input_map_action(&w.bindings,DRIVE_LOOK,.Button)
    before,_:=core.get(&w.moves,bodies[0])
    drive_run(w,&problems)
    after,_:=core.get(&w.moves,bodies[0])
    testing.expect(t,after==before && core.problem_find(&problems,bodies[0],"camera.seat_actions")!=nil)
}

@(test)
drive_creates_only_missing_local_moves :: proc(t:^testing.T) {
    w:=new(Drive_World)
    defer free(w)
    if !drive_init(t,w) {return}
    defer test_world_destroy(w)
    _,local,_:=drive_body(w,1,nil,false)
    _,remote,_:=drive_body(w,1,nil,false)
    _,locked,_:=drive_body(w,1,nil,false)
    _,off,_:=drive_body(w,1,nil,false)
    drive_settle(w)
    core.remove(&w.moves,local)
    core.remove(&w.moves,remote)
    core.add(&w.remotes,remote,{})
    core.disable(&w.moves,off)
    testing.expect(t,core.owner_set(&w.moves,locked,1))
    problems:core.Problems
    drive_run(w,&problems)
    testing.expect(t,core.staged_has(&w.moves,local) && !core.staged_has(&w.moves,remote))
    core.enable(&w.moves,off)
    drive_settle(w)
    for body in ([2]core.Entity{locked,off}) {
        move,ok:=core.get(&w.moves,body)
        testing.expect(t,ok && move==input.Move_Input{look_yaw=0.5})
    }
}

// Where the camera each local slot is drawn from looks, in the frame of the
// vertical of the body of its seat, is the view that seat takes for the next
// tick: apart from the body for a free orbit, with it for eyes; nothing past
// the local players.
@(test)
the_view_each_slot_draws_is_the_view_its_seat_takes :: proc(t:^testing.T) {
    w:=new(Drive_World)
    defer free(w)
    if !drive_init(t,w) {return}
    defer test_world_destroy(w)
    w.seat_state.local_count=2
    w.slot_views.views[2]={yaw=1,kind=.Apart}
    // The camera of the first looks along +X, a quarter turn right. The second's tilts 0.3 rad up
    // from -Z, on a body whose up is +X (it walks on a wall): about that up it looks 0.3 rad left,
    // level.
    rotations:=[2]mm.Quat{mm.quat_axis_angle({0,1,0},-math.PI/2),mm.quat_axis_angle({1,0,0},0.3)}
    follows:=[2]Camera_Follow{{mode=.Orbit,turn=true},{mode=.Eyes}}
    for slot in 0..<2 {
        seat,body,eye:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
        core.add(&w.seats,seat,input.Seat{slot=u8(slot),body=body})
        core.add(&w.worlds,body,core.World_Transform{transform={rotation=1,scale=1}})
        if slot==1 {core.add(&w.verticals,body,core.Vertical{frame=mm.quat_axis_angle({0,0,1},-math.PI/2)})}
        core.add(&w.parents,eye,core.Parent{entity=body})
        core.add(&w.cameras,eye,render.CAMERA_DEFAULT)
        core.add(&w.follows,eye,follows[slot])
        core.add(&w.worlds,eye,core.World_Transform{transform={rotation=rotations[slot],scale=1}})
    }
    drive_settle(w)
    input.input_seat_index(core.ref(&w.entities),core.read(&w.seats),&w.seat_state,nil)
    camera_blend(&w.views,core.ref(&w.shown),core.ref(&w.seat_state),core.read(&w.seats),core.read(&w.parents),core.ref(&w.hierarchy),core.read(&w.carried),
        core.read(&w.cameras),core.read(&w.follows),core.read(&w.states),core.read(&w.worlds),&w.chosen,&w.view_bodies,&w.slot_views,core.read(&w.verticals),{dt=1.0/60,alpha=1},{},nil)
    first,second:=w.slot_views.views[0],w.slot_views.views[1]
    testing.expectf(t,first.kind==.Apart && abs(mm.angle_wrap(first.yaw+math.PI/2))<1e-4 && abs(first.pitch)<1e-4,"the free orbit: %v",first)
    testing.expectf(t,second.kind==.Body && abs(second.yaw-0.3)<1e-4 && abs(second.pitch)<1e-4,"the eyes: %v",second)
    testing.expect_value(t,w.slot_views.views[2],input.Seat_View{})
}

@(test)
only_the_seat_showing_the_selected_shot_has_a_cinematic_view :: proc(t:^testing.T) {
    w:=new(Drive_World)
    defer free(w)
    if !drive_init(t,w) {return}
    defer test_world_destroy(w)
    w.seat_state.local_count=2
    seats:[2]core.Entity
    for &seat,slot in seats {
        seat=core.create(&w.entities)
        core.add(&w.seats,seat,input.Seat{slot=u8(slot)})
    }
    camera:=core.create(&w.entities)
    core.add(&w.cameras,camera,render.CAMERA_DEFAULT)
    core.add(&w.worlds,camera,core.World_Transform{transform=mm.TRANSFORM_IDENTITY})
    timeline,aim:=core.create(&w.entities),core.create(&w.entities)
    drive_settle(w)
    input.input_seat_index(core.ref(&w.entities),core.read(&w.seats),&w.seat_state,nil)
    camera_override(&w.requests,seats[1],seats[1],camera)
    app:=host.App{drawable={1280,720},density=1}
    view:core.View
    local:Local_Views
    problems:core.Problems
    for c in ([]struct{owner:core.Entity,add,cinematic,shown:bool}{
        {timeline,true,true,true},
        {aim,true,false,false},
        {aim,false,false,true},
        {timeline,false,false,false},
    }) {
        if c.add {
            camera_override(&w.requests,c.owner,seats[0],camera,cinematic=c.cinematic)
        } else {camera_override_remove(&w.requests,c.owner)}
        drive_holds(w,&problems)
        camera_blend(&w.views,core.ref(&w.shown),core.ref(&w.seat_state),core.read(&w.seats),
            core.read(&w.parents),core.ref(&w.hierarchy),core.read(&w.carried),
            core.read(&w.cameras),core.read(&w.follows),core.read(&w.states),core.read(&w.worlds),
            &w.chosen,&w.view_bodies,&w.slot_views,core.read(&w.verticals),core.FRAME_TIME_DEFAULT,{},nil)
        render.camera_view(core.read(&w.cameras),core.read(&w.worlds),
            core.ref(&w.chosen),&view,&app,&problems,core.read(&w.parents),{},core.FRAME_TIME_DEFAULT,nil)
        testing.expect_value(t,view.camera,camera)
        testing.expect_value(t,host.camera_from_view(view).cinematic,c.shown)
        camera_local_views(&local,core.ref(&w.seat_state),core.ref(&w.views),
            core.read(&w.cameras),core.read(&w.worlds),&app,
            nil,nil,core.read(&w.parents),nil,nil,&problems,{},core.FRAME_TIME_DEFAULT,nil)
        testing.expect_value(t,app.views[0].camera.cinematic,c.shown)
        testing.expect(t,!app.views[1].disabled && !app.views[1].camera.cinematic)
    }
    testing.expect(t,problems.count==0)
}

// One owner shows a camera of its own to each seat, changes one and takes it
// back without touching the others; its look holds are apart. A
// Camera_Activation whose target changes hands leaves the seat it had.
@(test)
an_owner_shows_each_seat_its_camera :: proc(t:^testing.T) {
    w:=new(Drive_World)
    defer free(w)
    if !drive_init(t,w) {return}
    defer test_world_destroy(w)
    seats,cameras,owners:[2]core.Entity
    for slot in 0..<2 {
        seats[slot],cameras[slot],owners[slot]=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
        core.add(&w.seats,seats[slot],input.Seat{slot=u8(slot)})
        core.add(&w.cameras,cameras[slot],render.CAMERA_DEFAULT)
    }
    drive_settle(w)
    problems:core.Problems
    Step :: struct {name:string,ask:proc(r:^Camera_Requests,owner:core.Entity,seats,cameras:[2]core.Entity),seen:[2]int,held:[2]bool} // seen: of cameras; -1: none
    steps:=[]Step{
        {"one each",proc(r:^Camera_Requests,owner:core.Entity,seats,cameras:[2]core.Entity) {for seat,i in seats {camera_override(r,owner,seat,cameras[i])}},{0,1},{}},
        {"asked again, one changes",proc(r:^Camera_Requests,owner:core.Entity,seats,cameras:[2]core.Entity) {camera_override(r,owner,seats[0],cameras[1])},{1,1},{}},
        {"the looks of both are held",proc(r:^Camera_Requests,owner:core.Entity,seats,cameras:[2]core.Entity) {for seat in seats {camera_look_hold(r,owner,seat)}},{1,1},{true,true}},
        {"one is taken back",proc(r:^Camera_Requests,owner:core.Entity,seats,cameras:[2]core.Entity) {camera_override_remove_seat(r,owner,seats[0])},{-1,1},{true,true}},
        {"no seat takes none back",proc(r:^Camera_Requests,owner:core.Entity,seats,cameras:[2]core.Entity) {camera_override_remove_seat(r,owner,core.NONE);camera_look_release(r,owner)},{-1,1},{}},
        {"all are taken back",proc(r:^Camera_Requests,owner:core.Entity,seats,cameras:[2]core.Entity) {camera_override(r,owner,seats[0],cameras[0]);camera_override_remove(r,owner)},{-1,-1},{}},
    }
    for step in steps {
        step.ask(&w.requests,owners[0],seats,cameras)
        drive_holds(w,&problems)
        for seat,i in seats {
            chosen:=override_chosen(core.ref(&w.shown),core.read(&w.cameras),seat)
            testing.expectf(t,(chosen==nil)==(step.seen[i]<0) && (chosen==nil || chosen.camera==cameras[step.seen[i]]),"%s: seat %d sees through %v",step.name,i,chosen)
            held,_:=look_held(core.ref(&w.shown),seat)
            testing.expectf(t,held==step.held[i],"%s: the look of seat %d is held: %v",step.name,i,held)
        }
    }
    // The body the camera follows goes from the first seat to the second.
    body:=core.create(&w.entities)
    core.add(&w.follows,cameras[0],Camera_Follow{target=body,mode=.Orbit})
    core.add(&w.activations,cameras[0],Camera_Activation{action=DRIVE_LOOK})
    for seat,i in seats {
        for one,k in seats {core.edit(&w.seats,one).body=body if k==i else core.NONE}
        drive_settle(w)
        input.input_seat_index(core.ref(&w.entities),core.read(&w.seats),&w.seat_state,nil)
        for one in seats {
            actions:=&input.seat_runtime_edit(&w.seat_runtime,one).actions
            actions.count,actions.states[DRIVE_LOOK].down=1,true
        }
        drive_holds(w,&problems)
        testing.expect(t,override_chosen(core.ref(&w.shown),core.read(&w.cameras),seat)!=nil)
        testing.expect(t,override_chosen(core.ref(&w.shown),core.read(&w.cameras),seats[1-i])==nil,"the seat that let go of the body sees through its own camera")
    }
    testing.expect_value(t,problems.count,0)
}

@(private="file")
linalg_close :: proc(a,b:[3]f32) -> bool {return abs(a.x-b.x)<1e-4 && abs(a.y-b.y)<1e-4 && abs(a.z-b.z)<1e-4}

// With several players at the machine, the orbit of each turns with the look
// of its own seat alone, from the devices of its slot.
@(test)
each_orbit_turns_with_the_look_of_its_own_seat :: proc(t:^testing.T) {
    w:=new(Drive_World)
    defer free(w)
    if !drive_init(t,w) {return}
    defer test_world_destroy(w)
    w.seat_state.local_count=2
    eyes:[2]core.Entity
    for slot in 0..<2 {
        seat,body:=core.create(&w.entities),core.create(&w.entities)
        core.add(&w.seats,seat,input.Seat{slot=u8(slot),body=body})
        core.add(&w.worlds,body,core.World_Transform{transform={position={f32(slot)*10,0,0},rotation=1,scale=1}})
        eyes[slot]=core.create(&w.entities)
        core.add(&w.parents,eyes[slot],core.Parent{entity=body})
        core.add(&w.cameras,eyes[slot],render.CAMERA_DEFAULT)
        core.add(&w.transforms,eyes[slot],core.Transform{rotation=1,scale=1})
        follow:=Camera_Follow{mode=.Orbit,turn=true,distance=4}
        core.add(&w.states,eyes[slot],Camera_Follow_State{ready=true})
        core.add(&w.follows,eyes[slot],follow)
    }
    // The pad of the second player looks right; the first one does nothing.
    w.frame.slots[1].count=1
    w.frame.slots[1].states[DRIVE_LOOK].vector={10,0}
    drive_settle(w)
    problems:core.Problems
    input.input_seat_index(core.ref(&w.entities),core.read(&w.seats),&w.seat_state,&problems)
    authored:=w.follows.version
    camera_follow(
        &w.follows,&w.states,&w.cameras,&w.transforms,
        {world=core.world_read(test_world_ref(w)),worlds=core.read(&w.worlds),parents=core.read(&w.parents),
         moves=core.read(&w.moves),shown=core.ref(&w.shown),
         look_actions={actions=core.ref(&w.frame),state=core.ref(&w.seat_state),runtime=core.ref(&w.seat_runtime),
                       seats=core.read(&w.seats),base=DRIVE_LOOK},
         queries=core.ref(&w.queries),verticals=core.read(&w.verticals)},
        &w.look_input,&w.changes,{dt=1.0/60,alpha=1},{dt=1.0/60},&problems,&w.shakes,&w.modifiers,
    )
    testing.expect(t,w.follows.version==authored && !core.table_has_edits(&w.follows),"following and turning leave the authored table untouched")
    first,_:=core.get(&w.states,eyes[0])
    second,_:=core.get(&w.states,eyes[1])
    testing.expectf(t,first.looking.x==0,"the first orbit stays: %v",first.looking)
    testing.expectf(t,abs(second.looking.x+10*input.LOOK_SPEED)<1e-5,"the second turns with its own pad: %v",second.looking)
}

// In the Play of the editor, player 1 without a body flies a camera from where
// the editor looked, until it drives a body of the game; never in a game, nor
// with an active camera in the scene.
@(test)
player_1_without_a_body_flies_a_free_camera_in_play :: proc(t:^testing.T) {
    w:=new(Drive_World)
    defer free(w)
    if !drive_init(t,w) {return}
    defer test_world_destroy(w)
    w.seat_state.local_count=1
    seat:=core.create(&w.entities)
    core.add(&w.seats,seat,input.Seat{})
    test_world_settle(w)
    commands:=core.commands(w,test_world_info(w))
    run :: proc(w:^Drive_World,commands:core.Commands) {
        camera_free(commands,&w.free,core.read(&w.seats),core.ref(&w.seat_state),&w.seat_requests,&w.cameras,&w.transforms,core.read(&w.moves),core.ref(&w.origin),core.ref(&w.network),{dt=0.5})
        test_world_settle(w)
    }
    run(w,commands)
    testing.expect(t,w.free.entity==core.NONE,"a game without the Play of the editor has none")
    w.origin={position={1,2,3},rotation=1,set=true}
    run(w,commands)
    flown:=w.free.entity
    placed,_:=core.get(&w.transforms,flown)
    testing.expect(t,flown!=core.NONE && core.has(&w.cameras,flown) && placed.position==[3]f32{1,2,3},"it starts where the editor looked")
    asked:=core.take(&w.seat_requests.queue)
    testing.expect(t,len(asked)==1 && asked[0]==input.Seat_Request{kind=.Drive,seat=seat,entity=flown})
    core.edit(&w.seats,seat).body=flown
    core.add(&w.moves,flown,input.Move_Input{move={0,0,-1}})
    test_world_settle(w)
    run(w,commands)
    placed,_=core.get(&w.transforms,flown)
    testing.expectf(t,abs(placed.position.z-(3-FREE_CAMERA_SPEED*0.5))<1e-4,"its move flies it: %v",placed.position)
    body:=core.create(&w.entities)
    core.edit(&w.seats,seat).body=body
    test_world_settle(w)
    run(w,commands)
    testing.expect(t,!core.alive(&w.entities,flown) && w.free.entity==core.NONE,"driving a body of the game, it goes")
    core.edit(&w.seats,seat).body=core.NONE
    test_world_settle(w)
    run(w,commands)
    testing.expect(t,w.free.entity==core.NONE,"once it had a body, it gets no other free camera")
}

// A submarine with a dashboard camera and an active chase camera carries a
// diver whose own camera is active too: the seat that drives the hull sees
// through the chase camera, never the diver's. When the seat drives the hull
// instead of the diver, the view comes into it over BODY_BLEND, and back.
@(test)
a_vehicle_shows_its_active_camera_and_the_body_change_blends :: proc(t:^testing.T) {
    w:=new(Drive_World)
    defer free(w)
    if !drive_init(t,w) {return}
    defer test_world_destroy(w)
    w.seat_state.local_count=1
    seat,diver,hull,hatch:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    dash,chase,eyes:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    core.add(&w.seats,seat,input.Seat{body=diver})
    for e in ([7]core.Entity{seat,diver,hull,hatch,dash,chase,eyes}) {core.add(&w.worlds,e,core.World_Transform{transform={rotation=1,scale=1}})}
    core.add(&w.worlds,chase,core.World_Transform{transform={position={0,3,8},rotation=1,scale=1}})
    hang :: proc(w:^Drive_World,e,parent:core.Entity) {core.add(&w.parents,e,core.Parent{entity=parent})}
    hang(w,dash,hull)
    hang(w,hatch,hull)
    hang(w,chase,hull)
    hang(w,diver,hatch)
    hang(w,eyes,diver)
    core.add(&w.cameras,dash,render.Camera{fov=1,near=0.1})
    core.add(&w.cameras,chase,render.CAMERA_DEFAULT)
    core.add(&w.cameras,eyes,render.CAMERA_DEFAULT)
    // The diver rides the hatch: the hull shows its active camera and none of what rides it.
    core.add(&w.carried,diver,core.Carried{by=hatch})
    drive_settle(w)
    sight:=core.ref(&w.hierarchy)
    testing.expect_value(t,body_camera(sight,core.read(&w.cameras),core.read(&w.carried),hull),chase)
    testing.expect_value(t,body_camera(sight,core.read(&w.cameras),core.read(&w.carried),diver),eyes)
    core.edit(&w.cameras,chase).active=false
    drive_settle(w)
    testing.expect_value(t,body_camera(sight,core.read(&w.cameras),core.read(&w.carried),hull),dash)
    core.edit(&w.cameras,chase).active=true
    drive_settle(w)

    blend :: proc(w:^Drive_World) {
        input.input_seat_index(core.ref(&w.entities),core.read(&w.seats),&w.seat_state,nil)
        camera_blend(&w.views,core.ref(&w.shown),core.ref(&w.seat_state),core.read(&w.seats),core.read(&w.parents),core.ref(&w.hierarchy),core.read(&w.carried),
            core.read(&w.cameras),core.read(&w.follows),core.read(&w.states),core.read(&w.worlds),&w.chosen,&w.view_bodies,&w.slot_views,core.read(&w.verticals),{dt=0.1,alpha=1},{},nil)
    }
    core.remove(&w.carried,diver)
    drive_settle(w)
    blend(w)
    testing.expect(t,w.chosen.entity==eyes && w.chosen.cut,"it starts through the eyes of the diver")
    core.add(&w.carried,diver,core.Carried{by=hatch})
    core.edit(&w.seats,seat).body=hull
    drive_settle(w)
    blend(w)
    testing.expectf(t,w.chosen.entity==chase && !w.chosen.cut && w.chosen.posed,"entering, the view blends into the chase camera: %v",w.chosen)
    testing.expectf(t,w.views.slots[0].blend==BODY_BLEND,"over BODY_BLEND: %v",w.views.slots[0].blend)
    for _ in 0..<8 {blend(w)}
    testing.expect(t,!w.chosen.posed,"and arrives")
    core.edit(&w.seats,seat).body=diver
    core.remove(&w.carried,diver)
    drive_settle(w)
    blend(w)
    testing.expect(t,w.chosen.entity==eyes && !w.chosen.cut,"getting off blends back")

    // Behind a hull that turned and rolls: the heading frame keeps its yaw and leaves the roll out.
    hull_turn:=mm.quat_axis_angle({0,1,0},1)*mm.quat_axis_angle({0,0,1},0.4)
    placed:=core.World_Transform{transform={rotation=hull_turn,scale=1},previous={rotation=hull_turn,scale=1}}
    heading:=follow_frame(.Heading,mm.QUAT_IDENTITY,placed,1)
    testing.expectf(t,abs(mm.angle_wrap(mm.yaw_of_direction(mm.quat_forward(heading))-1))<1e-4 && abs(mm.quat_rotate(heading,[3]f32{0,1,0}).y-1)<1e-4,"heading: %v",heading)
    testing.expect(t,follow_frame(.Rotation,mm.QUAT_IDENTITY,placed,1)==hull_turn && follow_frame(.Vertical,mm.QUAT_IDENTITY,placed,1)==mm.QUAT_IDENTITY)
}

@(test)
the_heading_turns_the_eye_offset_once_even_when_the_body_faces_its_look :: proc(t:^testing.T) {
    w:=new(Drive_World)
    defer free(w)
    if !drive_init(t,w) {return}
    defer test_world_destroy(w)
    _,body,eye:=drive_body(w,1,Camera_Follow{mode=.Eyes,frame=.Heading,offset={0,1,-2.2}})
    yaw:=f32(math.PI/2)
    turn:=mm.quat_axis_angle({0,1,0},yaw)
    core.staged(&w.worlds,body).rotation=turn
    core.add(&w.transforms,body,core.Transform{rotation=turn,scale=1})
    core.add(&w.transforms,eye,core.Transform{rotation=1,scale=1})
    problems:core.Problems
    for look in ([2]f32{yaw,0}) {
        core.staged(&w.moves,body).look_yaw=look
        drive_follow(w,&problems,1.0/60)
        pose,ok:=core.world_of(&w.transforms,&w.parents,eye)
        testing.expectf(t,ok && linalg_close(pose.position,{-2.2,1,0}),"eye position: %v",pose.position)
        forward:=mm.quat_forward(pose.rotation)
        testing.expectf(t,linalg_close(forward,{-math.sin(look),0,-math.cos(look)}),"look %v: %v",look,forward)
    }
}

// A seat whose look is held leaves the look of its body as it was under the look action, for Eyes,
// an Orbit that aims and a camera on the body, while the game still reads all of that action; with
// move, the body is asked to stay. The seat beside it, not held, turns. Released, the look goes on
// from where it stayed: nothing without look, one tick of it with look.
@(test)
a_held_look_leaves_the_body_looking_where_it_did :: proc(t:^testing.T) {
    w:=new(Drive_World)
    defer free(w)
    if !drive_init(t,w) {return}
    defer test_world_destroy(w)
    with_body:=input.Seat_View{kind=.Body}
    Case :: struct {name:string,follow:Maybe(Camera_Follow),move:bool}
    cases:=[]Case{
        {name="eyes",follow=Camera_Follow{mode=.Eyes}},
        {name="an orbit that aims",follow=Camera_Follow{mode=.Orbit,aim=true,pitch=0.2}},
        {name="a camera on the body"},
        {name="eyes that stay",follow=Camera_Follow{mode=.Eyes},move=true},
    }
    Pair :: struct {held_seat,held,free_seat,free:core.Entity}
    pairs:=make([]Pair,len(cases),context.temp_allocator)
    owner:=core.create(&w.entities)
    owners:=make([]core.Entity,len(cases),context.temp_allocator)
    for c,i in cases {
        p:=&pairs[i]
        p.held_seat,p.held,_=drive_body(w,1,c.follow,true,with_body)
        p.free_seat,p.free,_=drive_body(w,1,c.follow,true,with_body)
        owners[i]=core.create(&w.entities)
        camera_look_hold(&w.requests,owners[i],p.held_seat,c.move)
    }
    problems:core.Problems
    // A hold of what is no seat is refused.
    camera_look_hold(&w.requests,owner,owner)
    drive_holds(w,&problems)
    testing.expect(t,core.problem_find(&problems,owner,"camera.look_hold_seat")!=nil,"a hold of no seat is refused")
    problems={}
    looks:=input.Input_Of(input.Look_Action){state=core.ref(&w.seat_state),runtime=core.ref(&w.seat_runtime),seats=core.read(&w.seats),base=DRIVE_LOOK}
    for _ in 0..<3 {drive_run(w,&problems)}
    turned:=f32(0.5)-3*10*input.LOOK_SPEED
    for c,i in cases {
        p:=pairs[i]
        held,_:=core.get(&w.moves,p.held)
        free,_:=core.get(&w.moves,p.free)
        testing.expectf(t,held.look_yaw==0.5 && held.look_pitch==0,"%s: the held look stays: %v %v",c.name,held.look_yaw,held.look_pitch)
        testing.expectf(t,abs(mm.angle_wrap(free.look_yaw-turned))<1e-4,"%s: the seat beside it turns: %v",c.name,free.look_yaw)
        testing.expectf(t,input.seat_vector(looks,p.held_seat,.Look)==[2]f32{10,0},"%s: the game reads the whole look",c.name)
        ahead:=c.move?[3]f32{}:mm.quat_rotate(mm.quat_axis_angle({0,1,0},0.5),[3]f32{0,0,-1})
        testing.expectf(t,linalg_close(held.move,ahead),"%s: it goes %v, not %v",c.name,held.move,ahead)
        stays,_:=look_held(core.ref(&w.shown),p.free_seat)
        testing.expectf(t,!stays,"%s: the seat beside it is not held",c.name)
    }
    // Released without look, nothing moves; with look, one tick of it.
    for c,i in cases {
        camera_look_release(&w.requests,owners[i])
        input.seat_runtime_edit(&w.seat_runtime,pairs[i].held_seat).actions.states[DRIVE_LOOK].vector={}
    }
    drive_holds(w,&problems)
    drive_run(w,&problems)
    for c,i in cases {
        held,_:=core.get(&w.moves,pairs[i].held)
        testing.expectf(t,held.look_yaw==0.5 && held.look_pitch==0,"%s: released, it does not jump: %v %v",c.name,held.look_yaw,held.look_pitch)
        input.seat_runtime_edit(&w.seat_runtime,pairs[i].held_seat).actions.states[DRIVE_LOOK].vector={10,0}
    }
    drive_run(w,&problems)
    for c,i in cases {
        held,_:=core.get(&w.moves,pairs[i].held)
        testing.expectf(t,abs(mm.angle_wrap(held.look_yaw-(0.5-10*input.LOOK_SPEED)))<1e-6,"%s: then it turns from there: %v",c.name,held.look_yaw)
    }
    testing.expect_value(t,problems.count,0)

    // An owner holds a look and shows a camera apart: releasing one keeps the other.
    _,_,eye:=drive_body(w,1,nil)
    camera_look_hold(&w.requests,owner,pairs[0].held_seat)
    camera_override(&w.requests,owner,pairs[0].held_seat,eye)
    camera_look_release(&w.requests,owner)
    drive_holds(w,&problems)
    released,_:=look_held(core.ref(&w.shown),pairs[0].held_seat)
    testing.expect(t,!released && camera_overriding(core.ref(&w.shown),owner),"released, its camera stays")
    camera_override_remove(&w.requests,owner)

    // An owner that is gone lets go.
    camera_look_hold(&w.requests,owner,pairs[0].held_seat)
    drive_holds(w,&problems)
    stays,_:=look_held(core.ref(&w.shown),pairs[0].held_seat)
    testing.expect(t,stays,"held again")
    core.destroy(&w.entities,owner)
    drive_holds(w,&problems)
    stays,_=look_held(core.ref(&w.shown),pairs[0].held_seat)
    testing.expect(t,!stays,"its owner gone, the seat is let go")
}

// Between two ticks, as in most frames of a display faster than them, the view of a camera that
// looks with its body turns on with the look action, as a free orbit does, and the tick that takes
// that look leaves the view where it was. Held, it stays, as one its seat does not look through.
@(test)
a_camera_that_looks_with_its_body_turns_in_every_frame :: proc(t:^testing.T) {
    Case :: struct {name:string,follow:Camera_Follow,view:input.View_Kind,held,turns:bool}
    for c in ([]Case{
        {"eyes",{mode=.Eyes},.Body,false,true},
        {"an orbit that aims",{mode=.Orbit,aim=true,distance=4},.Body,false,true},
        {"held eyes",{mode=.Eyes},.Body,true,false},
        {"eyes seen through by nobody",{mode=.Eyes},.Apart,false,false},
    }) {
        w:=new(Drive_World)
        defer free(w)
        if !drive_init(t,w) {return}
        defer test_world_destroy(w)
        w.seat_state.local_count=1
        seat,_,eye:=drive_body(w,1,c.follow,true,{kind=c.view,yaw=0.5})
        core.add(&w.transforms,eye,core.Transform{rotation=1,scale=1})
        problems:core.Problems
        drive_settle(w)
        local:=core.edit(&w.seats,seat)
        local.slot,local.remote=0,false
        input.input_seat_index(core.ref(&w.entities),core.read(&w.seats),&w.seat_state,&problems)
        if c.held {
            camera_look_hold(&w.requests,seat,seat)
            drive_holds(w,&problems)
        }
        drive_follow(w,&problems,1.0/144,1)
        STEP :: [2]f32{10,4}
        w.frame.slots[0].count=1
        w.frame.slots[0].states[DRIVE_LOOK].vector=STEP
        turned,untaken,queued:[2]f32
        tick:=u64(1)
        // 144 Hz over 60 Hz ticks: 5 ticks in 12 frames.
        for ran,frame in ([12]bool{false,false,true,false,true,false,false,true,false,true,false,true}) {
            untaken+=STEP
            if ran && c.turns {
                // Hold one sample, then consume two together, as input delay changes.
                state:=input.seat_runtime_edit(&w.seat_runtime,seat)
                next:=tick%2==1?untaken:[2]f32{}
                state.actions.states[DRIVE_LOOK].vector=queued+untaken-next
                queued,state.pending_look=next,next
                drive_run(w,&problems)
            }
            if ran {tick+=1;untaken={}}
            drive_follow(w,&problems,1.0/144,tick)
            if c.turns {turned+=STEP*input.LOOK_SPEED}
            placed,_:=core.get(&w.transforms,eye)
            forward:=mm.quat_forward(placed.rotation)
            testing.expectf(t,abs(mm.angle_wrap(mm.yaw_of_direction(forward)-(0.5-turned.x)))<1e-4 && abs(math.asin(forward.y)-turned.y)<1e-4,
                "%s, frame %d: it looks along %v, not turned by %v",c.name,frame,forward,turned)
        }
        testing.expect_value(t,problems.count,0)
    }
}

// With two players, the free orbit of the one whose look is held stays still under its pad, its
// transform the same frame after frame, and does not recenter behind a body that walks away; the
// other one turns and recenters. A modifier widens and narrows the lens of the held one smoothly
// over its fov_own, and the look goes on without a jump once let go.
@(test)
a_held_look_keeps_an_orbit_still_and_its_lens_free :: proc(t:^testing.T) {
    w:=new(Drive_World)
    defer free(w)
    if !drive_init(t,w) {return}
    defer test_world_destroy(w)
    w.seat_state.local_count=2
    DT :: f32(1.0/60)
    seats,bodies,eyes:[2]core.Entity
    for slot in 0..<2 {
        seats[slot],bodies[slot]=core.create(&w.entities),core.create(&w.entities)
        core.add(&w.seats,seats[slot],input.Seat{slot=u8(slot),body=bodies[slot]})
        core.add(&w.worlds,bodies[slot],core.World_Transform{transform={position={f32(slot)*10,0,0},rotation=1,scale=1},previous={position={f32(slot)*10,0,0},rotation=1,scale=1}})
        eyes[slot]=core.create(&w.entities)
        core.add(&w.parents,eyes[slot],core.Parent{entity=bodies[slot]})
        core.add(&w.cameras,eyes[slot],render.CAMERA_DEFAULT)
        core.add(&w.transforms,eyes[slot],core.Transform{rotation=1,scale=1})
        core.add(&w.follows,eyes[slot],Camera_Follow{mode=.Orbit,turn=true,distance=4,recenter=0.01})
    }
    for slot in 0..<2 {
        w.frame.slots[slot].count=1
        w.frame.slots[slot].states[DRIVE_LOOK].vector={10,5}
    }
    owner:=core.create(&w.entities)
    camera_look_hold(&w.requests,owner,seats[0])
    problems:core.Problems
    drive_settle(w)
    input.input_seat_index(core.ref(&w.entities),core.read(&w.seats),&w.seat_state,&problems)
    drive_holds(w,&problems)
    drive_follow(w,&problems,DT)
    first,_:=core.get(&w.states,eyes[0])
    still,_:=core.get(&w.transforms,eyes[0])
    for _ in 0..<5 {
        drive_follow(w,&problems,DT)
        now,_:=core.get(&w.transforms,eyes[0])
        testing.expectf(t,now==still,"the held orbit stays where it was: %v, not %v",now,still)
    }
    held,_:=core.get(&w.states,eyes[0])
    other,_:=core.get(&w.states,eyes[1])
    testing.expectf(t,held.looking==first.looking && first.looking=={0,0},"the held orbit does not turn: %v",held.looking)
    // The first frame starts them following; the five after it turn the other one.
    testing.expectf(t,abs(other.looking.x+5*10*input.LOOK_SPEED)<1e-4,"the other one turns with its pad: %v",other.looking)

    // Both bodies walk away from cameras that look aside: only the other one recenters.
    for slot in 0..<2 {
        w.frame.slots[slot].states[DRIVE_LOOK].vector={}
        core.edit(&w.states,eyes[slot]).looking={1,0}
        core.edit(&w.worlds,bodies[slot]).previous.position+={0,0,DT}
    }
    drive_follow(w,&problems,DT)
    drive_follow(w,&problems,DT)
    held,_=core.get(&w.states,eyes[0])
    other,_=core.get(&w.states,eyes[1])
    testing.expectf(t,held.looking=={1,0},"the held orbit does not recenter: %v",held.looking)
    testing.expectf(t,other.looking.x<1,"the other one recenters: %v",other.looking)
    for slot in 0..<2 {core.edit(&w.worlds,bodies[slot]).previous.position=core.at(&w.worlds,core.row_of(&w.worlds,bodies[slot])).position}
    drive_follow(w,&problems,DT)
    still,_=core.get(&w.transforms,eyes[0])

    // A modifier widens the held lens and narrows it back, over the fov of its mode.
    WIDEN :: 7
    camera_modifier(&w.modifiers,eyes[0],{id=WIDEN,fov=0.3,blend_in=0.1,blend_out=0.1})
    last:=render.CAMERA_DEFAULT.fov
    for _ in 0..<8 {
        drive_follow(w,&problems,DT)
        lens,_:=core.get(&w.cameras,eyes[0])
        testing.expectf(t,lens.fov>=last && lens.fov<=render.CAMERA_DEFAULT.fov+0.3+1e-5,"it widens smoothly: %v after %v",lens.fov,last)
        last=lens.fov
        now,_:=core.get(&w.transforms,eyes[0])
        testing.expectf(t,now.rotation==still.rotation,"and keeps looking where it did")
    }
    testing.expectf(t,abs(last-(render.CAMERA_DEFAULT.fov+0.3))<1e-5,"it reaches its fov: %v",last)
    camera_modifier_release(&w.modifiers,eyes[0],WIDEN)
    for _ in 0..<8 {
        drive_follow(w,&problems,DT)
        lens,_:=core.get(&w.cameras,eyes[0])
        testing.expectf(t,lens.fov<=last,"it narrows smoothly: %v after %v",lens.fov,last)
        last=lens.fov
    }
    testing.expect_value(t,last,render.CAMERA_DEFAULT.fov)

    // Let go without look, it stays; with look, it turns from there.
    camera_look_release(&w.requests,owner)
    drive_holds(w,&problems)
    drive_follow(w,&problems,DT)
    held,_=core.get(&w.states,eyes[0])
    testing.expectf(t,held.looking=={1,0},"let go, it does not jump: %v",held.looking)
    w.frame.slots[0].states[DRIVE_LOOK].vector={10,0}
    drive_follow(w,&problems,DT)
    held,_=core.get(&w.states,eyes[0])
    testing.expectf(t,abs(held.looking.x-(1-10*input.LOOK_SPEED))<1e-5,"then it turns from there: %v",held.looking)
    testing.expect_value(t,problems.count,0)
}

@(test)
a_paused_clock_stops_frame_mouse_look_from_turning_the_camera :: proc(t:^testing.T) {
    w:=new(Drive_World)
    defer free(w)
    if !drive_init(t,w) {return}
    defer test_world_destroy(w)
    w.seat_state.local_count=1
    seat,body,eye:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    core.add(&w.seats,seat,input.Seat{slot=0,body=body})
    core.add(&w.worlds,body,core.World_Transform{transform={rotation=1,scale=1}})
    core.add(&w.moves,body,input.Move_Input{})
    core.add(&w.parents,eye,core.Parent{entity=body})
    core.add(&w.cameras,eye,render.CAMERA_DEFAULT)
    core.add(&w.transforms,eye,core.Transform{rotation=1,scale=1})
    core.add(&w.follows,eye,Camera_Follow{mode=.Eyes})
    core.add(&w.states,eye,Camera_Follow_State{ready=true})
    input.seat_runtime_edit(&w.seat_runtime,seat).view={kind=.Body}
    w.frame.slots[0].count=1
    w.frame.slots[0].states[DRIVE_LOOK].vector={25,-10}
    drive_settle(w)
    problems:core.Problems
    input.input_seat_index(core.ref(&w.entities),core.read(&w.seats),&w.seat_state,&problems)
    clock:=core.Clock{paused=true,scale=1}
    camera_follow(
        &w.follows,&w.states,&w.cameras,&w.transforms,
        {world=core.world_read(test_world_ref(w)),worlds=core.read(&w.worlds),parents=core.read(&w.parents),
         moves=core.read(&w.moves),shown=core.ref(&w.shown),
         look_actions={actions=core.ref(&w.frame),state=core.ref(&w.seat_state),runtime=core.ref(&w.seat_runtime),
                       seats=core.read(&w.seats),base=DRIVE_LOOK},
         queries=core.ref(&w.queries),verticals=core.read(&w.verticals),clock=core.ref(&clock)},
        &w.look_input,&w.changes,{dt=1.0/60,alpha=1},{dt=1.0/60,tick=1},&problems,&w.shakes,&w.modifiers,
    )
    state,_:=core.get(&w.states,eye)
    testing.expect_value(t,state.ahead,[2]f32{})
}
