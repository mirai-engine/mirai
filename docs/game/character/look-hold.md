# Hold the look and steer a reticle

A slow-motion aim, a stroke drawn over a still world or a radial menu holds the view where it looks
while the player moves a reticle with the same look action:

```odin
// requests:^cam.Camera_Requests; move: the body stays too
cam.camera_look_hold(requests,owner,seat,move=true)
cam.camera_look_release(requests,owner) // the look goes on from where it stayed
```

- While held, the look action turns neither the body's look (`Eyes`, an `Orbit` that `aim`s) nor
  an `Orbit` that `turn`s, and an `Orbit` does not `recenter`; the action is not blocked, so the
  game reads all of it. Modifiers (a lens that widens), shakes and `camera_look` still apply.
- An owner holds each seat it asks for until it releases them, or until it or the seat is gone.
- The reticle is a `[2]f32` the game keeps, where it points on the plane one meter ahead of the
  camera, so it stays on what it points at while the lens changes:

```odin
at=cam.reticle_steer(at,inp.seat_vector(looks,seat,.Look),fov,aspect) // kept inside the view
if origin,_,rotation,ok:=inp.aim(aims,body);ok {
    direction:=cam.reticle_direction(at,rotation) // the ray from origin
}
drawn:=cam.reticle_screen(at,fov,aspect) // -1..1 of the width and height of the view
```
