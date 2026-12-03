package camera

import "core:math"
import "core:math/linalg"
import input "mirai:engine/input"
import render "mirai:engine/render"
import mm "mirai:std/math"

// A reticle the player steers over the view with the look action: free aim over a view whose look
// is held (camera_look_hold), a stroke drawn over a still world, a radial menu. It is plain data
// the game keeps: where it points from the eye, as the point it crosses on the plane one meter
// ahead of the camera, x right and y up in meters, 0 at the center. So it stays on what it points
// at while the lens widens or narrows, and is kept inside the view of a perspective lens. A step
// of the game steers it with the look of its seat and aims along it:
//
//     at=cam.reticle_steer(at,inp.seat_vector(looks,seat,.Look),fov,aspect)
//     if origin,_,rotation,ok:=inp.aim(aims,body);ok {
//         direction:=cam.reticle_direction(at,rotation) // the ray from origin
//     }
//     drawn:=cam.reticle_screen(at,fov,aspect) // -1..1 of the width and height of the view
//
// fov is the vertical field of view the view is drawn with, radians (0: that of
// render.CAMERA_DEFAULT), and aspect its width over its height (not above 0: 1).

// at moved by look, the points of the look action, at the speed the look turns a view
// (input.LOOK_SPEED radians a point) about each axis, and kept within the view; look 0 only keeps
// it within the view, as after the lens narrows.
reticle_steer :: proc "contextless" (at,look:[2]f32,fov,aspect:f32) -> [2]f32 {
    half:=reticle_half(fov,aspect)
    out:=at
    for i in 0..<2 {
        angle:=math.atan(at[i] if abs(at[i])<math.F32_MAX else 0)
        if abs(look[i])<math.F32_MAX {angle+=look[i]*input.LOOK_SPEED}
        edge:=math.atan(half[i])
        out[i]=math.tan(clamp(angle,-edge,edge))
    }
    return out
}

// Where at is drawn: -1..1 of the width and the height of the view, x right and y up.
reticle_screen :: proc "contextless" (at:[2]f32,fov,aspect:f32) -> [2]f32 {
    return at/reticle_half(fov,aspect)
}

// The world direction, a unit vector, of at from a camera turned by rotation (it looks along -Z).
reticle_direction :: proc "contextless" (at:[2]f32,rotation:mm.Quat) -> [3]f32 {
    return linalg.normalize(mm.quat_rotate(rotation,[3]f32{at.x,at.y,-1}))
}

// Half the width and height of the view on the plane one meter ahead.
@(private)
reticle_half :: proc "contextless" (fov,aspect:f32) -> [2]f32 {
    lens:=fov if fov>0 else render.CAMERA_DEFAULT.fov
    lens=clamp(lens,CAMERA_FOV_MIN,render.CAMERA_FOV_MAX)
    wide:=aspect if aspect>0 && aspect<math.F32_MAX else 1
    y:=math.tan(lens/2)
    return {y*wide,y}
}
