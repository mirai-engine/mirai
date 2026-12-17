package camera

import "core:math"
import "core:math/linalg"
import "mirai:core"
import "mirai:host"
import input "mirai:engine/input"
import render "mirai:engine/render"
import scene "mirai:engine/scene"
import mm "mirai:std/math"

// What a seat asks of the body it drives: its move and look actions toward
// the forward of the camera it sees through. A camera that looks with the
// body (Eyes, an Orbit that aims, or one on the body without a Camera_Follow)
// gives where the body looks, which the look action turns and tilts within the
// pitch limits of that camera; another gives where it looks, and the body
// faces where it goes; without a camera, -Z of the world. Forward is in the
// frame of the vertical of the body. One that changes to a camera that looks
// with the body starts looking where the camera it left looked. Where the
// camera looks is the view of the seat for the tick (input.Seat_View), an
// input as its actions are, never the cameras of this end: the server and a
// tick run again move a body as the end of its player did. Where another end
// decides the body, its Move_Input is that end's. A seat whose look is held
// (camera_look_hold) leaves the look of its body as it was, and with move asks
// it to stay.
//
// With no body for player 1 when the Play of the editor starts and no active
// camera, the player flies a camera of its own from where the editor looked:
// its seat drives it until it drives another body, and then it goes.

FREE_CAMERA_SPEED :: 8 // m/s

// The camera player 1 flies without a body of its own.
@(storage)
Free_Camera :: struct {
    entity:core.Entity,
    bodied:bool, // player 1 drove a body of the game: no free camera after
}

@(params)
Drive_View :: struct {
    sight:Sight,
    follows:^core.Table(Camera_Follow,.Read),
    parents:^core.Table(core.Parent,.Read),
    locals:^core.Table(core.Transform,.Read),
    verticals:^core.Table(core.Vertical,.Read),
}

@(step="fixed",stage="input",after="camera_select input_drive",stale="World_Transform")
camera_drive :: proc(
    moves:^core.Table(input.Move_Input),move_actions:input.Input_Of(input.Move_Action),
    look_actions:input.Input_Of(input.Look_Action),bindings:core.Ref(input.Input_Map),
    view:Drive_View,remotes:^core.Table(core.Remote,.Read),problems:^core.Problems,app:^host.App,
) {
    axes:=input.input_map_has(bindings.ptr,input.action_of(move_actions,.Move),.Axis2) && input.input_map_has(bindings.ptr,input.action_of(look_actions,.Look),.Axis2)
    local_moves:=core.Owned(input.Move_Input){moves,remotes}
    for row in 0..<core.count(view.sight.seats) {
        seat:=core.entity_at(view.sight.seats,row)
        source:=core.at(view.sight.seats,row)
        body:=source.body
        if body==core.NONE {continue}
        vertical:=core.vertical_of(view.verticals,body)
        move:=axes?core.edit(local_moves,body):nil
        if move==nil {
            // A failed edit can also mean a remote, locked or disabled row.
            if !core.owned(remotes,body) || core.owner(moves,body)!=0 {continue}
            if !axes {
                core.report(problems,body,"camera.seat_actions","a seat drives this body, and its actions move and look have another kind than Axis2 in the input map; give them that kind in Project Settings > Input (Input_Settings)")
                continue
            }
            if core.raw_row(core.raw(moves),body)>=0 {continue}
            // It starts looking where it faces: by its Transform, since a body spawned in this tick has no World_Transform yet.
            first:input.Move_Input
            if placed,ok:=core.world_of(view.locals,view.parents,body);ok {first.look_yaw=yaw_in(vertical,placed.rotation)}
            if !core.add(moves,body,first) {continue}
            move=core.staged(moves,body)
            if move==nil {continue}
        }
        if turned,ok:=core.get(view.verticals,body);ok {move.look_yaw=mm.angle_wrap(move.look_yaw+turned.turn)}
        move.buttons=input.seat_buttons(move_actions.runtime,seat,bindings)
        move.world_velocity=false
        wish:=input.seat_vector(move_actions,seat,.Move)
        held,stays:=look_held(view.sight.shown,seat)
        if stays {wish={}}
        if app!=nil && app.load_profile.control_pending && app.played_count==1 && !stays && input.seat_local(source) &&
           body==input.focused_body(move_actions) &&
           input.seat_can_receive(bindings.ptr,move_actions.runtime,seat,input.action_of(move_actions,.Move)) {
            app.load_profile.driven=body
        }
        seen:=input.seat_view(move_actions.runtime,seat)
        camera,_:=camera_selected(view.sight.shown,view.sight.seats,view.sight.cameras,view.sight.hierarchy,view.sight.carried,seat)
        follow,follows_it:=core.get(view.follows,camera)
        // In its own axes what moves it reads its own actions: the seat gives it where it looks.
        steers:=move.frame==.Body
        if looks_with(view.follows,view.parents,camera,body) {
            // Changing to it from one that turned apart, the body starts looking where that one looked.
            if !held && seen.kind==.Apart {
                move.look_yaw=seen.yaw
                move.look_pitch=seen.pitch+(follows_it && follow.mode==.Orbit?follow.pitch:0)
            }
            if !held {
                look:=input.seat_vector(look_actions,seat,.Look)*input.LOOK_SPEED
                low,high:f32=-PITCH_LIMIT,PITCH_LIMIT
                if follows_it {
                    low,high=pitch_limits(follow)
                    // An Orbit pitches the other way, from its own pitch.
                    if follow.mode==.Orbit {low,high=follow.pitch-high,follow.pitch-low}
                }
                move.look_yaw=mm.angle_wrap(move.look_yaw-look.x)
                move.look_pitch=clamp(move.look_pitch+look.y,low,high)
            }
            if !steers {move.move=mm.quat_rotate(vertical*mm.quat_axis_angle({0,1,0},move.look_yaw),[3]f32{wish.x,0,-wish.y})}
            continue
        }
        if steers {
            // It looks where the view looks; without one, where it looked.
            if seen.kind!=.None {move.look_yaw,move.look_pitch=seen.yaw,seen.pitch}
            continue
        }
        // Along where its view looks, -Z of the world without a camera; it faces where it goes.
        toward:=mm.quat_rotate(mm.quat_axis_angle({0,1,0},seen.yaw),[3]f32{wish.x,0,-wish.y})
        move.look_pitch,move.move=0,{}
        if amount:=linalg.length(toward);amount>0.001 {
            move.look_yaw=mm.yaw_of_direction(toward)
            move.move=mm.quat_rotate(vertical,toward/max(amount,1))
        }
    }
}

// Whether a camera looks with a body: Eyes, an Orbit that aims, or one on the
// body without a Camera_Follow.
looks_with :: proc(follows:^core.Table(Camera_Follow,$A),parents:^core.Table(core.Parent,$B),camera,body:core.Entity) -> bool {
    if camera==core.NONE {return false}
    follow,follows_it:=core.get(follows,camera)
    return follows_it?follow.mode==.Eyes || follow.mode==.Orbit && follow.aim:core.is_under(parents,camera,body)
}

// The yaw of where a rotation looks about the up of a vertical frame.
@(private)
yaw_in :: proc "contextless" (vertical,rotation:mm.Quat) -> f32 {
    return mm.yaw_of_direction(mm.quat_rotate(conj(vertical),mm.quat_forward(rotation)))
}

// The free camera of player 1: made where the Play of the editor put the
// player while its seat drives nothing, flown by its Move_Input, and gone
// once the seat drives something else.
@(step="fixed",stage="input",after="camera_drive")
camera_free :: proc(
    es:core.Commands,free:^Free_Camera,seats:^core.Table(input.Seat,.Read),seat_state:core.Ref(input.Seats),requests:^input.Seat_Requests,
    cameras:^core.Table(render.Camera),transforms:^core.Table(core.Transform),moves:^core.Table(input.Move_Input,.Read),
    origin:core.Ref(scene.Play_Origin),network:core.Ref(core.Network),time:core.Time,
) {
    seat:=seat_state.local_count>0?input.local_seat(seats,0):core.NONE
    body:=input.body_of(seats,seat)
    if body!=core.NONE && body!=free.entity {free.bodied=true}
    if free.entity!=core.NONE {
        if body!=free.entity && body!=core.NONE || seat==core.NONE || !core.alive(es.entities,free.entity) {
            core.destroy(es,free.entity)
            free.entity=core.NONE
        } else if row:=core.edit(transforms,free.entity);row!=nil && body==free.entity {
            move,_:=core.get(moves,free.entity)
            look:=mm.quat_from_euler({move.look_pitch,move.look_yaw,0})
            across:=mm.quat_rotate(mm.quat_axis_angle({0,1,0},-move.look_yaw),move.move)
            row.position+=mm.quat_rotate(look,across)*FREE_CAMERA_SPEED*time.dt
            row.rotation=look
        }
        return
    }
    if !origin.set || free.bodied || network.role==.Client || seat==core.NONE || body!=core.NONE {return}
    for camera in cameras.values[:core.count(cameras)] {
        if camera.active {return}
    }
    e:=core.create(es)
    core.add(transforms,e,core.Transform{origin.position,origin.rotation,{1,1,1}})
    core.add(cameras,e,render.CAMERA_DEFAULT)
    input.drive(requests,seat,e)
    free.entity=e
}
