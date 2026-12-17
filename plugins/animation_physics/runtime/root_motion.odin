package animation_physics

import "mirai:core"
import mm "mirai:std/math"
import anim "plugins:animation/runtime"
import locomotion "plugins:locomotion/runtime"

// One root sample per character. Explicit action movement owns its warped share. Otherwise
// a mantle uses the full root to reach the ledge, then ordinary clips use Root_Motion_Body.
BODY_ROOT_MOVE :: u32(0x41435452)
MANTLE_WINDOW :: "mantle"
MANTLE_ROOT_MOVE :: u32(0x4d4e544c) // the id of the layered moves of a climb
ROOT_MOTION_MOVE :: u32(0x524f4f54) // the id of those of a Root_Motion_Body

// Under this many radians of yaw in a tick, the root does not turn the body: the look does.
ROOT_TURN_MIN :: f32(1e-4)

@(component,replicated,description="The root motion of its whole animation (a clip that strides, steps or turns) moves and turns its Character every tick as a layered move of move: Additive keeps gravity and the ground, Override replaces them. Across its up unless vertical; while the root turns, the body faces as it does instead of its look. An action that moves the body (body_move) takes over while it plays.")
Root_Motion_Body :: struct {
    move:anim.Action_Body_Move, // None: it does not move the body
    vertical:bool,              // the root also moves it along its up
}

ROOT_MOTION_BODY_DEFAULT :: Root_Motion_Body{move=.Additive}

@(step="fixed",stage="apply",stale="Locomotion_State Vertical World_Transform")
animation_root_motion :: proc(
    bodies:^core.Table(Root_Motion_Body,.Read),states:^core.Table(locomotion.Locomotion_State,.Read),
    worlds:^core.Table(core.World_Transform,.Read),verticals:^core.Table(core.Vertical,.Read),
    paces:^core.Table(core.Own_Pace,.Read),playback:core.Ref(anim.Playback),
    moves:^locomotion.Locomotion_Requests,time:core.Time,clock:core.Clock,
) {
    if !time.playing || !(time.dt>0) {return}
    for row in 0..<core.count(states) {
        entity:=core.entity_at(states,row)
        sample,acting:=anim.animation_body_motion(playback,entity)
        id:=BODY_ROOT_MOVE
        yaw:f32
        if !acting {
            delta,rooted:=anim.animation_root_delta(playback,entity)
            if !rooted {continue}
            sample.translation=delta.translation
            if core.view_at(states,row).mode==locomotion.MODE_MANTLING {
                sample.move,sample.vertical,id=.Override,true,MANTLE_ROOT_MOVE
            } else {
                body,has:=core.get(bodies,entity)
                if !has || body.move==.None {continue}
                sample.move,sample.vertical,id=body.move,body.vertical,ROOT_MOTION_MOVE
                yaw=mm.yaw_of_direction(mm.quat_forward(delta.rotation))
            }
        }
        placed,ok:=core.get(worlds,entity)
        dt:=time.dt*core.pace_of(clock,paces,entity)
        if !ok || !(dt>0) {continue}
        move:=body_layered_move(sample,placed,core.vertical_of(verticals,entity),dt)
        move.id=id
        if abs(yaw)>=ROOT_TURN_MIN {move.turn=yaw/dt}
        locomotion.add_move(moves,entity,move)
    }
}

// Translation is in rig space. Velocity is in own time, but a sample always expires on the
// next fixed tick, even if the character is slowed or suspended.
body_layered_move :: proc "contextless" (
    body:anim.Body_Motion,placed:core.World_Transform,up_frame:mm.Quat,dt:f32,
) -> locomotion.Layered_Move {
    velocity:=mm.quat_rotate(placed.rotation,body.translation*placed.scale)/dt
    if !body.vertical {velocity=across_up(velocity,up_frame)}
    return {velocity=velocity,ticks=1,world_ticks=true,no_collide=body.no_collide,
        mix=.Override if body.move==.Override else .Additive}
}

// The target of the warping of a climb: the feet where it ends, facing as the body faces.
mantle_target :: proc "contextless" (climb:locomotion.Mantle_State,facing:mm.Quat) -> anim.Spatial_Target {
    return {kind=.World,position=climb.to,rotation=facing,scale=1}
}
