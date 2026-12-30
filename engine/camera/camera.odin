package camera

import "core:math"
import "core:math/linalg"
import "mirai:core"
import input "mirai:engine/input"
import render "mirai:engine/render"
import mm "mirai:std/math"

// The camera each player sees through, and cameras that follow. The camera a
// seat sees through is its latest override, and otherwise the camera of its
// body: the active render.Camera on it or under it, first in the walk of its
// hierarchy, or else the first one; what rides it (core.Carried, a mount's
// rider) is not walked, so its own camera is not the vehicle's. The focused local player's is the view of the game
// (render.View_Camera, view.odin). The lens of an override goes to its camera
// while it stands. What the seat asks of its body comes from what it sees
// (drive.odin).
//
// A Camera_Follow on a camera entity moves it with a target. Follow keeps an
// offset from the target with a smoothed pivot; Orbit turns around the pivot
// at a distance, from over a shoulder when it has one, pulled in when a probe
// of the world (core.World_Queries) finds something in the way; Eyes sits at
// the offset and looks where the Move_Input of the target looks: a first
// person. An Orbit that aims turns with that look too. The pivot of Follow and
// Orbit leads a target that moves (look_ahead) and lets it move inside a box
// before it follows (dead_zone). Offset, orbit and look are in the frame of
// the vertical of the target (core.Vertical): around a planet the camera turns
// with the up of the character it follows. With frame, they turn with the
// heading of the target too (behind a boat), or with all of its rotation (on
// a turret, a hull that rolls). In Eyes the heading turns only the offset
// when Move_Input supplies the look. The component owns the Transform
// of its entity; what it is set to can change at run time (modes.odin).

OVERRIDE_CAPACITY :: 64
PITCH_LIMIT :: 1.5533 // radians
RECENTER_SPEED :: 0.5 // m/s a target moves at least for an Orbit to come back behind it
RECENTER_RATE :: 2    // 1/seconds of the exponential turn back

Camera_Mode :: enum u8 {Follow,Orbit,Eyes}

// The axes offset, orbit and look of a Camera_Follow are in.
Follow_Frame :: enum u8 {
    Vertical, // the up of the target, world axes without one
    Heading,  // and the yaw of the target about that up
    Rotation, // the whole rotation of the target
}

@(component,locks="core.Transform")
Camera_Follow :: struct {
    target:core.Entity `mirai:"section=Follow"`, // none: the body it hangs from (follow_target), or else the one of the focused local player
    mode:Camera_Mode,
    offset:[3]f32 `mirai:"unit=m"`, // from the target to the pivot, in the axes of its frame
    frame:Follow_Frame,             // what of the target offset, orbit and look turn with
    distance:f32 `mirai:"min=0,unit=m,mode=Orbit"`, // from the pivot to the camera
    half_life:f32 `mirai:"min=0,unit=s,mode=Follow|Orbit"`, // time the pivot takes to close half of its distance to the target; 0: rigid
    up_half_life:f32 `mirai:"min=0,unit=s,mode=Follow|Orbit"`, // the same along the up of the target; 0: half_life
    probe_radius:f32 `mirai:"min=-1,unit=m,mode=Orbit"`, // of the sphere kept clear from the pivot to the camera; 0: nothing pulls it in; PROBE_RADIUS_AUTO (-1): around the near plane of its lens (probe_radius_of)
    shoulder:[2]f32 `mirai:"unit=m,mode=Orbit"`, // right and up of the camera, from the pivot to where its arm starts
    look_up_offset:[3]f32 `mirai:"unit=m,mode=Orbit"`,   // right, up and back of the camera added to where its arm starts when it looks straight up, in proportion to the pitch
    look_down_offset:[3]f32 `mirai:"unit=m,mode=Orbit"`, // the same looking straight down
    dead_zone:[3]f32 `mirai:"min=0,unit=m,section=Framing,mode=Follow|Orbit"`, // half the box, along the right, up and back of the camera, the target moves in before the pivot follows
    look_ahead:f32 `mirai:"min=0,unit=s,mode=Follow|Orbit"`, // the pivot leads the target by how far it goes across the ground in this time
    look_ahead_max:f32 `mirai:"min=0,unit=m,mode=Follow|Orbit"`, // 0: no limit
    yaw:f32 `mirai:"angle,section=Look,mode=Orbit"`, // where it starts; aiming, what it adds to the look
    pitch:f32 `mirai:"angle,mode=Orbit|Eyes"`, // Orbit: where it starts, positive above the pivot looking down, negative below it looking up; aiming, what it adds to the look. Eyes: where it starts, positive looks up
    min_pitch,max_pitch:f32 `mirai:"angle,mode=Orbit|Eyes"`, // both 0: almost straight up and down
    turn:bool `mirai:"mode=Orbit"`, // without aim: the look action of the local player who drives its target turns it
    recenter:f32 `mirai:"min=0,unit=s,mode=Orbit"`, // without aim: this long after it was last turned, it comes back behind a target that moves away from it; 0: never
    look_at:bool `mirai:"mode=Follow"`, // the camera faces the target
    aim:bool `mirai:"mode=Orbit"`,  // it looks where the Move_Input of the target looks
    pull_grace:f32 `mirai:"min=0,unit=s,section=Advanced,mode=Orbit"`, // what only crosses between the pivot and the camera is let be this long before the camera comes in
    pull_time:f32 `mirai:"min=0,unit=s,mode=Orbit"`,    // half-life of coming in toward it; 0: at once
    return_delay:f32 `mirai:"min=0,unit=s,mode=Orbit"`, // it stays in this long after the way clears
    return_time:f32 `mirai:"min=0,unit=s,mode=Orbit"`,  // half-life of going back out; 0: at once
    arm_margin:f32 `mirai:"min=0,unit=m,mode=Orbit"`,   // kept between the camera and what it hit
    hide_within:f32 `mirai:"min=0,unit=m"`,  // the body it follows is not drawn in its view while the camera is nearer than this to its pivot, and fades out from twice as far; 0: always drawn
}

// What a Camera_Follow derives as it runs.
@(component,life="runtime")
Camera_Follow_State :: struct {
    looking:[2]f32,       // yaw and pitch it looks with now, radians
    ahead:[2]f32,         // of a camera that looks with its target, radians the look action turned since tick, which the next one gives the Move_Input
    tick:u64,
    pivot:Follow,
    zone:[3]f32,          // the center of the dead zone
    arm:Spring_Arm,
    side:Spring_Arm, // from the pivot to the shoulder
    idle:f32,             // s since it was last turned
    changes:u32,          // the setups it took: a view through it blends when this changes
    blend:Camera_Blend,   // of the last setup
    handoff:[2]f32,       // yaw and pitch it starts with after a setup: where the camera looked
    handing:bool,
    ready:bool,
    written:core.Transform, // what the last frame left in the transform
    wrote:bool,
    shakes:[CAMERA_SHAKES]Shake_Playing, // the sequence shakes it plays over its view (camera_shake)
    modifiers:[CAMERA_MODIFIERS]Modifier_Playing, // what it adds to its setup (camera_modifier)
    fov_own:f32,          // the fov of its render.Camera without what shakes and modifiers add, while widened
    widened:bool,
}

PROBE_RADIUS_AUTO :: f32(-1)
// The widest view an automatic probe_radius holds, width over height: 32:9,
// so that no window lets a corner of the near plane into a wall.
PROBE_ASPECT :: f32(32.0/9)
PROBE_FOV_MAX :: 120*mm.RAD_PER_DEG // a wider lens probes as this one, or its sphere would fill a room

// The radius a Camera_Follow probes with: its own, or with PROBE_RADIUS_AUTO
// that of the sphere around the eye that holds the near plane of its lens,
// shifted or not. An orthographic view shows the same from any distance:
// nothing pulls it in.
probe_radius_of :: proc "contextless" (radius:f32,lens:render.Camera) -> f32 {
    if radius>=0 {return radius}
    if lens.projection!=.Perspective {return 0}
    near:=lens.near if lens.near>0 else render.CAMERA_DEFAULT.near
    fov:=lens.fov if lens.fov>0 && render.camera_fov_valid(lens.fov) else render.CAMERA_DEFAULT.fov
    corner:=([2]f32{PROBE_ASPECT,1})*(1+linalg.abs(lens.shift))*math.tan(min(fov,PROBE_FOV_MAX)*0.5)
    return near*linalg.length([3]f32{corner.x,corner.y,1})
}

CAMERA_FOLLOW_DEFAULT :: Camera_Follow{
    mode=.Orbit,offset={0,1.6,0},distance=4,half_life=0.08,probe_radius=PROBE_RADIUS_AUTO,
    pull_grace=SPRING_ARM_GRACE,pull_time=SPRING_ARM_PULL_TIME,return_delay=SPRING_ARM_HOLD,return_time=SPRING_ARM_RETURN_TIME,arm_margin=SPRING_ARM_MARGIN,
    hide_within=0.5,
}

Camera_Look :: struct {
    camera:core.Entity,
    yaw,pitch:f32, // radians to turn an Orbit camera by
}

@(storage,queue)
Camera_Input :: struct {
    looks:core.Queue(Camera_Look),
}

camera_look :: proc(input:^Camera_Input,camera:core.Entity,yaw,pitch:f32) {
    core.offer(&input.looks,Camera_Look{camera,yaw,pitch})
}

// Turns a free Orbit toward a world point from its pivot, in the vertical
// frame up. False until that camera has started following.
camera_look_toward :: proc(
    input:^Camera_Input,camera:core.Entity,follow:Camera_Follow,state:Camera_Follow_State,
    point:[3]f32,up:=mm.QUAT_IDENTITY,
) -> bool {
    if follow.mode!=.Orbit || follow.aim || !state.ready {return false}
    toward:=point-state.pivot.position
    if linalg.length(toward)<1e-4 {return true}
    want:=look_toward(mm.quat_rotate(conj(up),linalg.normalize(toward)))
    camera_look(input,camera,mm.angle_wrap(want.x-state.looking.x),want.y-state.looking.y)
    return true
}

// A camera the seat sees through for as long as the owner asks; the latest
// asked wins. A lens (fov above zero) is given to the camera while the
// override stands. With a blend, the view comes into it and back out over it.
// A held one shows no camera: it holds the look of the seat (camera_look_hold).
Camera_Override :: struct {
    owner,seat,camera:core.Entity,
    fov,near:f32,
    blend:Camera_Blend,
    order:u64,
    cinematic:bool, // the override shows a shot of a cinematic
    held:bool, // holds the look of seat instead of showing camera; each owner has one of each for each seat
    move:bool, // held: the body the seat drives stays too, its move 0
    active:bool,
}

// Players see through this camera while they hold action, as when aiming: the
// player who drives the target of its Camera_Follow, or without one the
// focused local player. The view comes into it and goes back out with blend.
@(component,description="Players see through this camera while they hold an action, as when aiming, coming into it and going back with a blend.")
Camera_Activation :: struct {
    action:input.Action,
    blend:Camera_Blend,
}

CAMERA_ACTIVATION_DEFAULT :: Camera_Activation{action=max(input.Action),blend={seconds=0.25,ease=.Cubic_Out}}

// What this library derives and is asked while the world runs. Loading a
// scene or a save starts it again: the libraries that asked for overrides ask again.
@(storage)
Cameras :: struct {
    overrides:[OVERRIDE_CAPACITY]Camera_Override,
    order:u64,
}

Camera_Request :: struct {
    add:bool, // off: what the owner of override asked for its seat goes; none: for any
    override:Camera_Override,
}

@(storage,queue)
Camera_Requests :: struct {
    using queue:core.Queue(Camera_Request),
}

// The seat sees through camera while owner asks, with its own lens or,
// with fov above zero, that one; the view blends into it and out of it as
// blend says. An owner shows one camera to each seat it asks for: asked again
// for the same seat, it changes that one.
camera_override :: proc(r:^Camera_Requests,owner,seat,camera:core.Entity,fov:f32=0,near:f32=0,
                        blend:=Camera_Blend{},cinematic:=false) {
    core.offer(&r.queue,Camera_Request{add=true,override={
        owner=owner,seat=seat,camera=camera,fov=fov,near=near,blend=blend,cinematic=cinematic,
    }})
}
// Owner shows no seat a camera anymore.
camera_override_remove :: proc(r:^Camera_Requests,owner:core.Entity) {
    core.offer(&r.queue,Camera_Request{override={owner=owner}})
}
// Owner shows that seat no camera anymore; the others go on.
camera_override_remove_seat :: proc(r:^Camera_Requests,owner,seat:core.Entity) {
    if seat!=core.NONE {core.offer(&r.queue,Camera_Request{override={owner=owner,seat=seat}})}
}

// Holds the look of seat until owner releases it, and with move what the body it drives does:
// the look action no longer turns the look of the body (Eyes, an Orbit that aims) nor an Orbit
// that turns, and an Orbit does not recenter; with move the body's move is 0. The look action
// itself is not blocked, so the game goes on reading it (a reticle over the still view,
// reticle.odin), and what it asks by code (camera_look, input.look_kick, modifiers, shakes)
// still turns or changes the view. Asked again by the same owner for the same seat, it changes
// what that owner holds. The seat is held while any owner holds it.
camera_look_hold :: proc(r:^Camera_Requests,owner,seat:core.Entity,move:=false) {
    core.offer(&r.queue,Camera_Request{add=true,override={owner=owner,seat=seat,held=true,move=move}})
}

// What owner held of any seat is let go: the look goes on from where it stayed, without a jump.
camera_look_release :: proc(r:^Camera_Requests,owner:core.Entity) {
    core.offer(&r.queue,Camera_Request{override={owner=owner,held=true}})
}

// Whether the look of seat is held, and whether its body stays too.
look_held :: proc "contextless" (cameras_state:core.Ref(Cameras),seat:core.Entity) -> (held,move:bool) {
    if cameras_state.ptr==nil || seat==core.NONE {return}
    for item in cameras_state.overrides {
        if !item.active || !item.held || item.seat!=seat {continue}
        held=true
        move||=item.move
    }
    return
}

// What the players see through, for a step to receive in one parameter.
@(params)
Sight :: struct {
    shown:core.Ref(Cameras),
    seats:^core.Table(input.Seat,.Read),
    seat_state:core.Ref(input.Seats),
    cameras:^core.Table(render.Camera,.Read),
    hierarchy:core.Ref(core.Hierarchy),
    carried:^core.Table(core.Carried,.Read),
    worlds:^core.Table(core.World_Transform,.Read),
}

// The camera a seat sees through: its latest override, and otherwise the
// camera of its body; none without a valid one. With the blend an override asked for.
camera_selected :: proc(cameras_state:core.Ref(Cameras),seats:^core.Table(input.Seat,.Read),
                       cameras:^core.Table(render.Camera,.Read),hierarchy:core.Ref(core.Hierarchy),
                       carried:^core.Table(core.Carried,.Read),seat:core.Entity,
                       cinematic:^bool=nil) -> (core.Entity,Camera_Blend) {
    chosen:=override_chosen(cameras_state,cameras,seat)
    if cinematic!=nil {cinematic^=chosen!=nil && chosen.cinematic}
    if chosen!=nil {return chosen.camera,chosen.blend}
    return body_camera(hierarchy,cameras,carried,input.body_of(seats,seat)),{}
}

// The camera of a body: the active render.Camera on it or under it, the
// first in the walk of its hierarchy, or else the first one; none without
// one. What rides it (core.Carried) and hangs from that is not walked.
body_camera :: proc(hierarchy:core.Ref(core.Hierarchy),cameras:^core.Table(render.Camera,$A),carried:^core.Table(core.Carried,$B),body:core.Entity) -> core.Entity {
    if body==core.NONE {return core.NONE}
    first:=core.NONE
    riders:=carried!=nil && core.count(carried)>0
    for at:=body;at!=core.NONE; {
        if at!=body && riders && core.has(carried,at) {
            at=core.subtree_next(hierarchy,body,at,false)
            continue
        }
        if camera,ok:=core.get(cameras,at);ok && camera_valid(cameras,at) {
            if camera.active {return at}
            if first==core.NONE {first=at}
        }
        at=core.subtree_next(hierarchy,body,at)
    }
    return first
}

// Whether an owner shows any seat a camera now.
camera_overriding :: proc "contextless" (cameras_state:core.Ref(Cameras),owner:core.Entity) -> bool {
    if cameras_state.ptr==nil {return false}
    for item in cameras_state.overrides {
        if item.active && !item.held && item.owner==owner {return true}
    }
    return false
}

// The override a seat sees through: the latest asked of its active ones whose camera is valid;
// nil without one, when it sees through the camera of its body.
override_chosen :: proc(cameras_state:core.Ref(Cameras),cameras:^core.Table(render.Camera,$A),seat:core.Entity) -> (chosen:^Camera_Override) {
    if seat==core.NONE {return}
    if cameras_state.ptr==nil {return nil}
    for &item in cameras_state.ptr.overrides {
        if !item.active || item.held || item.seat!=seat || !camera_valid(cameras,item.camera) {continue}
        if chosen==nil || item.order>chosen.order {chosen=&item}
    }
    return
}

@(private)
camera_valid :: proc(cameras:^core.Table(render.Camera,$A),e:core.Entity) -> bool {
    camera,ok:=core.get(cameras,e)
    return ok && render.camera_fov_valid(camera.fov) && camera.near>=0
}

// The overrides and look holds as they were asked, and the overrides of the activations whose
// action is held: with who drives what, so a camera and a seat request land together, before the
// Move_Input of the seats.
@(step="fixed",stage="input")
camera_select :: proc(
    es:core.Ref(core.Entities),cameras:^core.Table(render.Camera,.Read),cameras_state:^Cameras,requests:^Camera_Requests,
    activations:^core.Table(Camera_Activation,.Read),follows:^core.Table(Camera_Follow,.Read),parents:^core.Table(core.Parent,.Read),
    seats:^core.Table(input.Seat,.Read),seat_state:core.Ref(input.Seats),runtime:core.Ref(input.Seat_States),problems:^core.Problems,
) {
    core.queue_serve(&requests.queue,core.QUEUE_FIRST_ROOM,problems,"camera.requests","camera overrides","the override request capacity")
    for request in core.take(&requests.queue) {
        r:=request.override
        if !request.add {
            for &item in cameras_state.overrides {
                if item.active && item.owner==r.owner && item.held==r.held && (r.seat==core.NONE || item.seat==r.seat) {item.active=false}
            }
            continue
        }
        switch {
        case r.held && (!core.alive(es.ptr,r.seat) || !core.has(seats,r.seat)):
            core.report(problems,r.owner,"camera.look_hold_seat","holding the look of entity 0x%016x was refused: it is not a live Seat; hold the seat of a player",u64(r.seat))
        case r.held:
            if !override_set(cameras_state,r) {
                core.report(problems,r.owner,"camera.overrides_full","holding a look was refused: %d camera overrides and look holds are active, as many as fit; release the ones no longer needed with camera_look_release",OVERRIDE_CAPACITY)
            }
        case !core.alive(es.ptr,r.seat):
            core.report(problems,r.owner,"camera.override_seat","a camera override for seat 0x%016x was refused: that seat is not alive; ask for one of a live seat",u64(r.seat))
        case !camera_valid(cameras,r.camera):
            core.report(problems,r.owner,"camera.override_invalid","a camera override through entity 0x%016x was refused: it has no render.Camera with a fov from 0 to %v radians (175°) and a near of 0 or more; give it one or pass another camera",u64(r.camera),render.CAMERA_FOV_MAX)
        case r.blend.seconds<0:
            core.report(problems,r.owner,"camera.override_blend","a camera override through entity 0x%016x was refused: its blend lasts %v seconds; give it 0 or more",u64(r.camera),r.blend.seconds)
        case !override_set(cameras_state,r):
            core.report(problems,r.owner,"camera.overrides_full","a camera override was refused: %d camera overrides are active, as many as fit; remove the ones no longer needed with camera_override_remove",OVERRIDE_CAPACITY)
        }
    }
    for &item in cameras_state.overrides {
        if !item.active {continue}
        if !core.alive(es.ptr,item.seat) || !item.held && !camera_valid(cameras,item.camera) || item.owner!=core.NONE && !core.alive(es.ptr,item.owner) {item.active=false}
    }
    player:=input.focused(seat_state,seats)
    for row in 0..<core.count(activations) {
        camera:=core.entity_at(activations,row)
        activation:=core.at(activations,row)
        configured:=activation.action!=max(input.Action)
        valid:=int(activation.action)<input.ACTION_CAPACITY && activation.blend.seconds>=0
        if configured && !valid {
            core.report(problems,camera,"camera.activation","the Camera_Activation of entity 0x%016x has an invalid action or blend; choose an action and a nonnegative blend time",u64(camera))
        }
        // The seat that sees through it now; none of another, as after its target changed hands.
        seat:=core.NONE
        if configured && valid {
            follow,_:=core.get(follows,camera)
            driver:=input.seat_of(seat_state,follow_target(camera,follow.target,parents,seats,seat_state,player))
            if driver!=core.NONE && camera_valid(cameras,camera) && input.seat_action(runtime,driver,activation.action).down {seat=driver}
        }
        for &item in cameras_state.overrides {
            if item.active && !item.held && item.owner==camera && item.seat!=seat {item.active=false}
        }
        if seat!=core.NONE && !override_set(cameras_state,{owner=camera,seat=seat,camera=camera,blend=activation.blend}) {
            core.report(problems,camera,"camera.overrides_full","the Camera_Activation of entity 0x%016x was not seen: %d camera overrides are active, as many as fit",u64(camera),OVERRIDE_CAPACITY)
        }
    }
}

@(private)
override_set :: proc(cameras_state:^Cameras,r:Camera_Override) -> bool {
    free:^Camera_Override
    for &item in cameras_state.overrides {
        if item.active && item.owner==r.owner && item.seat==r.seat && item.held==r.held {
            free=&item
            break
        }
        if !item.active && free==nil {free=&item}
    }
    if free==nil {return false}
    // The same override asked again keeps its order: it is the same choice.
    order:=free.order
    if !free.active || free.camera!=r.camera {
        cameras_state.order+=1
        order=cameras_state.order
    }
    free^=r
    free.order,free.active=order,true
    return true
}

// The modes asked for, the lens of the overrides, the turns asked for and
// every camera that follows: the only writer of Camera_Follow and of the lens.
@(params)
Follow_View :: struct {
    world:core.World_Read,
    worlds:^core.Table(core.World_Transform,.Read),
    propagation:core.Ref(core.Propagation),
    parents:^core.Table(core.Parent,.Read),
    moves:^core.Table(input.Move_Input,.Read),
    shown:core.Ref(Cameras),
    look_actions:input.Frame_Input_Of(input.Look_Action),
    queries:core.Ref(core.World_Queries),
    verticals:^core.Table(core.Vertical,.Read),
    clock:core.Ref(core.Clock),
}

@(step="late",stale="Propagation")
camera_follow :: proc(
    follows:^core.Table(Camera_Follow),states:^core.Table(Camera_Follow_State),
    cameras:^core.Table(render.Camera),transforms:^core.Table(core.Transform),
    view:Follow_View,look_input:^Camera_Input,changes:^Camera_Changes,
    frame:core.Frame_Time,time:core.Time,problems:^core.Problems,shakes:^Camera_Shakes,modifiers:^Camera_Modifiers,
) {
    seats,seat_state:=view.look_actions.seats,view.look_actions.state
    // Restore the lens before changing its mode or adding a shake.
    for e,row in states.entities {
        if states.values[row].widened {
            if camera:=core.edit(cameras,e);camera!=nil {
                lens_restore(camera,core.edit_at(states,row))
            }
        }
        if core.raw_row(core.raw(follows),e)<0 {core.remove(states,e)}
    }
    for change in core.take(&changes.queue) {mode_take(follows,states,cameras,view.worlds,change,problems)}
    shakes_take(follows,states,shakes,problems)
    modifiers_take(follows,states,modifiers,problems)
    for item in view.shown.overrides {
        if !item.active || item.held || item.fov<=0 {continue}
        if camera:=core.edit(cameras,item.camera);camera!=nil && (camera.fov!=item.fov || camera.near!=item.near) {camera.fov,camera.near=item.fov,item.near}
    }
    core.queue_serve(&look_input.looks,core.QUEUE_FIRST_ROOM,problems,"camera.looks","camera looks","the look request capacity")
    for look in core.take(&look_input.looks) {
        follow,ok:=core.get(follows,look.camera)
        state:=core.staged(states,look.camera)
        if !ok || state==nil || !state.ready {continue}
        low,high:=pitch_limits(follow)
        state.looking={mm.angle_wrap(state.looking.x+look.yaw),clamp(state.looking.y+look.pitch,low,high)}
        state.idle=0
    }
    player:=input.focused(seat_state,seats)
    query:=core.world_query_read(view.world,view.queries)
    sample:=core.World_Sample{worlds=view.worlds,propagation=view.propagation,alpha=frame.alpha}
    for row in 0..<core.count(follows) {
        e:=core.entity_at(follows,row)
        follow:=&follows.values[row]
        target:=follow_target(e,follow.target,view.parents,seats,seat_state,player)
        state:=follow_state(states,e,problems)
        if state==nil {continue}
        // The look of the local seat that drives its target turns it, from the devices of its slot,
        // unless that seat's look is held.
        driver:=input.seat_of(seat_state,target)
        held,_:=look_held(view.shown,driver)
        paused:=view.clock.ptr!=nil && view.clock.paused
        turn:[2]f32
        if seat,local:=core.get(seats,driver);local && !held && !paused && input.seat_local(seat) {
            turn=input.slot_frame_state(view.look_actions,int(seat.slot),.Look).vector*input.LOOK_SPEED
        }
        if turn!={} && follow.turn && state.ready && follow.mode==.Orbit && !follow.aim {
            low,high:=pitch_limits(follow^)
            state.looking={mm.angle_wrap(state.looking.x-turn.x),clamp(state.looking.y-turn.y,low,high)}
            state.idle=0
        }
        // On a tick the body consumes only the look past its input delay. Show the
        // remaining motion immediately, then add each frame until the next tick.
        if !paused {
            source:=input.seat_runtime(view.look_actions.runtime,driver)
            if held || source==nil || source.view.kind!=.Body {
                state.ahead,state.tick={},time.tick
            } else if state.tick!=time.tick {
                state.ahead,state.tick=source.pending_look*input.LOOK_SPEED,time.tick
            } else {state.ahead+=turn}
        }
        vertical:=core.vertical_of(view.verticals,target)
        if core.has(view.verticals,target) {
            if placed,ok:=core.get(view.worlds,target);ok {vertical=vertical_between(vertical,placed,frame.alpha)}
        }
        probe:=Arm_Probe{query,&sample,target}
        follow_one(e,follow,state,target,transforms,view.worlds,view.parents,view.moves,
                   vertical,&probe,frame,time.dt,core.edit(cameras,e),held)
    }
}

// The axes a Camera_Follow is in, from the frame of the vertical of its
// target and where the target is between its last two ticks.
follow_frame :: proc "contextless" (kind:Follow_Frame,vertical:mm.Quat,placed:core.World_Transform,alpha:f32) -> mm.Quat {
    rotation:=placed.rotation
    if alpha<1 {rotation=mm.quat_slerp(placed.previous.rotation,placed.rotation,max(alpha,0))}
    switch kind {
    case .Vertical:
    case .Heading:
        forward:=mm.quat_rotate(conj(vertical),mm.quat_forward(rotation))
        if forward.x*forward.x+forward.z*forward.z>1e-8 {return vertical*mm.quat_axis_angle({0,1,0},mm.yaw_of_direction(forward))}
    case .Rotation:
        return rotation
    }
    return vertical
}

// The frame of the vertical of a body whose rotation has its up (a
// Character) in this frame, between its last two ticks as its place is: it
// turns from the up of its previous rotation to the one it has.
vertical_between :: proc "contextless" (vertical:mm.Quat,placed:core.World_Transform,alpha:f32) -> mm.Quat {
    if !(alpha<1) {return vertical}
    back:=mm.quat_between(mm.quat_rotate(placed.rotation,{0,1,0}),mm.quat_rotate(placed.previous.rotation,{0,1,0}))
    return mm.quat_slerp(back,mm.QUAT_IDENTITY,max(alpha,0))*vertical
}

@(private)
follow_state :: proc(states:^core.Table(Camera_Follow_State),e:core.Entity,problems:^core.Problems) -> ^Camera_Follow_State {
    if state:=core.staged(states,e);state!=nil {return state}
    if core.add(states,e,Camera_Follow_State{}) {return core.staged(states,e)}
    core.report(problems,e,"camera.state","out of memory for the camera follow state; free memory or use fewer cameras")
    return nil
}

// A setup keeps the target and what its camera derived; a free Orbit goes on
// looking where the camera looked, and one with an angle of its own takes it.
@(private)
mode_take :: proc(follows:^core.Table(Camera_Follow),states:^core.Table(Camera_Follow_State),cameras:^core.Table(render.Camera),worlds:^core.Table(core.World_Transform,$A),change:Camera_Change,problems:^core.Problems) {
    camera:=core.edit(cameras,change.camera)
    if camera==nil {
        core.report(problems,change.camera,"camera.mode_camera","a camera mode for entity 0x%016x was refused: it has no render.Camera; give it one, or ask for the mode of a camera",u64(change.camera))
        return
    }
    if why:=setup_invalid(change.setup);why!="" {
        core.report(problems,change.camera,"camera.mode_invalid","a camera mode for entity 0x%016x was refused: %s; correct its Camera_Setup",u64(change.camera),why)
        return
    }
    if change.blend.seconds<0 {
        core.report(problems,change.camera,"camera.mode_blend","a camera mode for entity 0x%016x was refused: its blend lasts %v seconds; give it 0 or more",u64(change.camera),change.blend.seconds)
        return
    }
    want:=change.setup.follow
    follow,following:=core.get(follows,change.camera)
    want.target=follow.target
    lens:=lens_on(camera^,change.setup.lens)
    if following && follow==want && lens==camera^ {return}
    state:=follow_state(states,change.camera,problems)
    if state==nil {return}
    if following {
        core.edit(follows,change.camera)^=want
    } else if !core.add(follows,change.camera,want) {
        core.report(problems,change.camera,"camera.mode_memory","out of memory for Camera_Follow; free memory or use fewer cameras")
        return
    }
    looked:=state.looking
    if own,ok:=core.get(worlds,change.camera);ok {looked=look_of(own.rotation)}
    state.changes+=1
    state.blend=change.blend
    state.ready=false
    state.handing=following && want.mode==.Orbit && !want.aim && (want.min_pitch!=want.max_pitch || want.min_pitch==0)
    if state.handing {state.handoff=looked}
    camera^=lens
}

// The yaw and pitch of an Orbit that looks as rotation does.
@(private)
look_of :: proc "contextless" (rotation:mm.Quat) -> [2]f32 {
    return look_toward(mm.quat_forward(rotation))
}

// The yaw and pitch of an Orbit that looks along forward, a unit vector.
@(private)
look_toward :: proc "contextless" (forward:[3]f32) -> [2]f32 {
    return {mm.yaw_of_direction(forward),math.asin(clamp(-forward.y,-1,1))}
}

@(private)
pitch_limits :: proc(follow:Camera_Follow) -> (low,high:f32) {
    low,high=follow.min_pitch,follow.max_pitch
    if low==0 && high==0 {low,high=-PITCH_LIMIT,PITCH_LIMIT}
    return
}

@(private)
Arm_Probe :: struct {
    query:core.World_Query,
    sample:^core.World_Sample,
    ignore:core.Entity,
}

@(private)
arm_query :: proc(user:rawptr,from,to:mm.Vec3,radius:f32) -> (fraction:f32,hit:bool) {
    arm:=cast(^Arm_Probe)user
    if arm.query.sweep_drawn==nil {return}
    return arm.query.sweep_drawn(arm.query.user,arm.sample,from,to,radius,arm.ignore)
}

// Its target, or without one the body it hangs from: the nearest entity above
// it that a seat drives, or else the root of its hierarchy. A camera that
// hangs from nothing follows the body of the focused local player.
follow_target :: proc(e,target:core.Entity,parents:^core.Table(core.Parent,$A),seats:^core.Table(input.Seat,$B),state:core.Ref(input.Seats),player:core.Entity) -> core.Entity {
    if target!=core.NONE {return target}
    root:=core.NONE
    at:=e
    for _ in 0..<core.HIERARCHY_DEPTH {
        parent,ok:=core.get(parents,at)
        if !ok || parent.entity==core.NONE {break}
        at=parent.entity
        if input.seat_of(state,at)!=core.NONE {return at}
        root=at
    }
    return root!=core.NONE?root:input.body_of(seats,player)
}

// How far ahead of the target the pivot goes for a velocity across the ground.
@(private)
follow_lead :: proc "contextless" (follow:Camera_Follow,ground:[3]f32) -> [3]f32 {
    lead:=ground*follow.look_ahead
    if length:=linalg.length(lead);follow.look_ahead_max>0 && length>follow.look_ahead_max {lead*=follow.look_ahead_max/length}
    return lead
}

// The center of a dead zone: it moves only as far as the goal leaves the box
// around it, along the axes of rotation.
@(private)
dead_zone_follow :: proc "contextless" (center,goal,zone:[3]f32,rotation:mm.Quat) -> [3]f32 {
    if zone=={} {return goal}
    moved:=center
    axes:=[3][3]f32{{1,0,0},{0,1,0},{0,0,1}}
    for axis,i in axes {
        along:=mm.quat_rotate(rotation,axis)
        d:=linalg.dot(goal-center,along)
        if d>zone[i] {moved+=along*(d-zone[i])} else if d< -zone[i] {moved+=along*(d+zone[i])}
    }
    return moved
}

// What the pitch adds to where the arm of an Orbit starts, in the axes of the
// camera: look_up_offset looking straight up (the camera below the pivot,
// negative pitch), look_down_offset straight down, nothing level.
look_offset :: proc "contextless" (follow:Camera_Follow,pitch:f32) -> [3]f32 {
    share:f32=pitch/(0.5*math.PI)
    if !(abs(share)<=1) {share=share>0?1:(share<0?-1:0)}
    return share<0?follow.look_up_offset*(-share):follow.look_down_offset*share
}

@(private)
arm_tune :: proc "contextless" (arm:^Spring_Arm,follow:Camera_Follow) {
    arm.probe_radius,arm.margin=follow.probe_radius,follow.arm_margin
    arm.grace,arm.pull_time,arm.hold,arm.return_time=follow.pull_grace,follow.pull_time,follow.return_delay,follow.return_time
}

// vertical: the frame of the vertical of the target. tick: seconds of a fixed
// tick, which the velocity of the target is measured over. camera: its lens,
// which its shakes and modifiers widen; nil without one. held: the look of the
// seat that drives the target is held, and an Orbit does not recenter. It
// follows as setup says with what its modifiers add.
@(private)
follow_one :: proc(
    e:core.Entity,setup:^Camera_Follow,s:^Camera_Follow_State,target:core.Entity,transforms:^core.Table(core.Transform),
    worlds:^core.Table(core.World_Transform,$A),parents:^core.Table(core.Parent,$B),
    moves:^core.Table(input.Move_Input,$C),vertical:mm.Quat,probe:^Arm_Probe,
    frame:core.Frame_Time,tick:f32,
    camera:^render.Camera=nil,held:=false,
) {
    placed,has_target:=core.get(worlds,target)
    row:=core.edit(transforms,e)
    if !has_target || row==nil {return}
    add:=modifiers_advance(s,frame.dt)
    follow:=modifiers_on(setup^,add)
    lens:=camera^ if camera!=nil else render.CAMERA_DEFAULT
    if add.fov!=0 {lens.fov=clamp((lens.fov if lens.fov>0 else render.CAMERA_DEFAULT.fov)+add.fov,CAMERA_FOV_MIN,render.CAMERA_FOV_MAX)}
    follow.probe_radius=probe_radius_of(follow.probe_radius,lens)
    position:=placed.position
    if frame.alpha<1 {position=mm.lerp(placed.previous.position,placed.position,frame.alpha)}
    axes:=follow_frame(follow.frame,vertical,placed,frame.alpha)
    up:=mm.quat_rotate(axes,{0,1,0})
    ground:[3]f32
    if tick>0 {
        ground=(placed.position-placed.previous.position)/tick
        ground-=up*linalg.dot(ground,up)
    }
    offset_position:=position+mm.quat_rotate(axes,follow.offset)
    goal:=offset_position+follow_lead(follow,ground)
    if !s.ready {
        s.pivot=Follow{position=goal}
        s.zone=goal
        s.arm=spring_arm_make(max(follow.distance,0.01),follow.probe_radius)
        s.side=spring_arm_make(linalg.length(follow.shoulder),follow.probe_radius)
        s.side.min_length=0
        s.looking={follow.yaw,follow.pitch}
        if s.handing {
            low,high:=pitch_limits(follow)
            s.looking={s.handoff.x,clamp(s.handoff.y,low,high)}
        }
        s.handing,s.idle,s.ready=false,0,true
    }
    if s.wrote && row^!=s.written {
        core.fail("Camera_Follow owns the Transform of entity %v and another library wrote it: move the camera through its Camera_Follow, or remove the component",e)
    }
    dt:=frame.dt
    facing:=row.rotation
    if own,found:=core.get(worlds,e);found {facing=own.rotation}
    s.zone=dead_zone_follow(s.zone,goal,follow.dead_zone,facing)
    pivot:=follow_update_split(&s.pivot,s.zone,follow.half_life,follow.up_half_life,up,dt)
    world_position:[3]f32
    world_rotation:mm.Quat
    look,aiming:=core.get(moves,target)
    low,high:=pitch_limits(follow)
    switch follow.mode {
    case .Follow:
        world_position=pivot
        world_rotation=facing
        if follow.look_at && position!=pivot {world_rotation=mm.quat_look(position-pivot,up)}
    case .Orbit:
        if aiming && follow.aim {
            s.looking={mm.angle_wrap(look.look_yaw-s.ahead.x+follow.yaw),clamp(follow.pitch-look.look_pitch-s.ahead.y,low,high)}
        } else if held {
            s.idle=0
        } else if follow.recenter>0 {
            s.idle+=dt
            if s.idle>=follow.recenter && linalg.length(ground)>RECENTER_SPEED {
                // Only going away from the camera brings it behind, the more the straighter:
                // walking toward it or across it keeps its yaw, since a walk relative to the
                // camera turns with it and chasing it would spin the camera without end.
                along:=mm.yaw_of_direction(mm.quat_rotate(conj(axes),ground))
                if away:=math.cos(mm.angle_delta(s.looking.x,along));away>0 {
                    turned:=mm.damp_angle(s.looking.x,along,RECENTER_RATE*away,dt)
                    s.looking.x=mm.angle_wrap(turned)
                }
            }
        }
        orbit:=orbit_make(pivot,follow.distance,s.looking.x,s.looking.y)
        world_rotation=axes*orbit_rotation(orbit)
        collide:=probe!=nil && follow.probe_radius>0?arm_query:nil
        origin:=pivot+mm.quat_rotate(world_rotation,look_offset(follow,s.looking.y))
        if side:=mm.quat_rotate(world_rotation,[3]f32{follow.shoulder.x,follow.shoulder.y,0});follow.shoulder!={} {
            // What stands beside the target brings the shoulder in, as the arm.
            arm_tune(&s.side,follow)
            s.side.length=linalg.length(side)
            origin=spring_arm_update(&s.side,pivot,side/s.side.length,collide,probe,dt)
        }
        arm_tune(&s.arm,follow)
        s.arm.length=follow.distance
        direction:=mm.quat_rotate(axes,orbit_direction(orbit))
        world_position=spring_arm_update(&s.arm,origin,direction,collide,probe,dt)
    case .Eyes:
        if aiming {s.looking={mm.angle_wrap(look.look_yaw-s.ahead.x),clamp(look.look_pitch+s.ahead.y,low,high)}}
        world_position=offset_position
        // Move_Input yaw is already measured from the vertical frame.
        look_frame:=aiming && follow.frame==.Heading?vertical:axes
        world_rotation=look_frame*mm.quat_from_euler({s.looking.y,s.looking.x,0})
    }
    turn,widen:=shakes_advance(s,dt)
    world_rotation*=turn*mm.quat_from_euler({add.pitch,add.yaw,add.roll})
    if camera!=nil {lens_widen(camera,s,widen+add.fov)}
    if core.world_set(row,transforms,parents,e,world_position,world_rotation) {
        s.written,s.wrote=row^,true
    }
}
