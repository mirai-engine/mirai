# Camera of a player

The camera of a body is the entity with `render.Camera` under it (its first in the hierarchy),
with a `cam.Camera_Follow`. `Camera_Follow` has no target by default: it follows the body it hangs
from, so one prefab works for every player. What the camera does also says where the player walks:
forward is where it looks.

## First person

`Camera_Follow{mode=.Eyes,offset={0,1.6,0}}` on a child of the body (the prefab of
[character](../character.md#body)). The look action turns the body's look within `min_pitch` and
`max_pitch`, the camera looks where the body looks, and the body walks that way;
`Camera.own_hidden` leaves the head of that body out of its view.

### The weapon in view

Parent arms and held objects to the camera. Put `render.Viewmodel{fov}` on their root with a
vertical field of view in radians (55 degrees is `0.96`). The local camera draws them closer to
avoid walls, with world lighting, overlays and glass. Mirrors, shadows and other players see the
body alone. A camera outside a seat's body draws ordinary meshes.

Add `anim.Viewmodel_Eye` to a root with a free `Transform`. Start with `anim.VIEWMODEL_EYE_DEFAULT`.
Set `rig` to the root or a rig below it, `bone` to the eye bone and `offset.position` in bone space.
Each tick the root moves to center the eye. After `animation_place_viewmodel_eyes`, pass the
point from `anim.socket_world` to `render.viewmodel_world_place(view, viewmodel, point)` to align
world effects. Between ticks the rig and attachments follow the interpolated eye correction.

## Third person

```json
{"method":"scene.write","params":{"root":"Player view","entities":[{
 "components":{"Camera_Follow":{"mode":"Orbit","offset":[0,1.6,0],"distance":4.5,"pitch":0.3,
 "min_pitch":-0.4,"max_pitch":1.2,"aim":true,"probe_radius":0.2}}}]}}
```

`Orbit` checks the path from the pivot to the shoulder and from there to the camera. Moving
walls are checked at the same instant as the displayed target, including walls of a vehicle
carrying it. `offset` places the pivot over the feet. Pitches are in radians (the sign is below).
`aim` makes the camera look where the body looks.

- Shooter, the body turns with the look: `aim=true`.
- Free orbit, the body turns toward its movement: `turn=true` (the `look` action of the player who
  drives it turns the camera; with several players, each one's own), `recenter` seconds to swing
  back behind a body that moves away from it (walking toward it or across it keeps its yaw).
- Over the shoulder, smoothing, dead zones and fading the body up close are more fields of
  `Camera_Follow`. `.Follow` keeps `offset` from the body; `look_at` faces it.

## The sign of pitch

| Where | Positive `pitch` |
| --- | --- |
| `Orbit` `Camera_Follow.pitch` (start) | camera above the pivot, looking down |
| `Eyes` `Camera_Follow.pitch` (start) | looks up |
| `inp.Move_Input.look_pitch` | looks up |

An `aim` Orbit shows the body's look with the opposite sign: looking up lowers the Orbit's
pitch. `min_pitch` and `max_pitch` use the sign of the mode; both 0 means almost straight up and
down. Angles are radians.

## Change the view

```odin
cam.camera_mode(changes,camera,.Third_Person) // in a fixed step, changes:^cam.Camera_Changes
```

- `camera_mode(changes,camera,preset or setup,blend)`: presets `Isometric`, `Top_Down`, `Side`,
  `First_Person`, `Third_Person`, `Aim`. For a setup of your own: `setup:=cam.camera_preset(.Aim)`,
  change `setup.follow`, pass `setup`. Asking for the mode it has does nothing, so it may repeat.
- Aim as a second camera: a `cam.Camera_Activation` (its `action`, set in the inspector) on a
  camera that follows the same body; players see through it while they hold the action, and
  `inp.aim(aims,body)` gives the ray of the camera they see through.
- `cam.camera_override(requests,owner,seat,camera,blend={seconds,ease})` shows a seat another camera
  (a security feed), until `cam.camera_override_remove(requests,owner)`, or for one of its seats
  `cam.camera_override_remove_seat(requests,owner,seat)`. A cutscene does not call it: its shots are
  the markers of its clip on cameras ([a cutscene](../animation/props.md#a-cutscene)).
- `cam.camera_look(input,camera,yaw,pitch)` in `^cam.Camera_Input` turns an Orbit from code.
- Holding the view while the look steers a reticle over it: [look-hold.md](look-hold.md).

## Shake the view by keys

A swing or a landing moves the view the same way every time: a `cam.Shake_Sequence` is one track
of the keys every animation uses (`std/anim` `Keyframe`, with their ease, interpolation and
slopes), whose value is pitch, yaw, roll and the radians added to the vertical field of view.

```odin
nod:cam.Shake_Sequence
nod.keys[0]={time=0,value={}}
nod.keys[1]={time=0.08,value={0.06,0,0.02,0},ease=.Quad_Out}
nod.keys[2]={time=0.3,value={},interpolation=.Cubic}
nod.count,nod.length,nod.scale,nod.blend_out=3,0.3,1,0.1
cam.camera_shake(shakes,camera,nod) // shakes:^cam.Camera_Shakes
```

`rate`, `blend_in` and `blend_out` play it faster and fade it; `single` with an `id` restarts the
one that plays instead of adding another.

## Add to the view without changing its mode

A sprint that widens the lens, a crouch that lowers the pivot or an ability that pulls the arm out
each own a slot of the camera by an `id` of the game, so none undoes another or the mode:

```odin
sprint:=cam.Camera_Modifier{id=SPRINT,fov=0.12,distance=0.6,blend_in=0.3,blend_out=0.5}
cam.camera_modifier(modifiers,camera,sprint)  // while sprinting; asking every tick is fine
cam.camera_modifier_release(modifiers,camera,SPRINT) // modifiers:^cam.Camera_Modifiers
```

- What the modifiers add (`fov`, `distance`, `offset`, `shoulder`, `pitch`, `yaw`, `roll`) is summed
  by their weights over the `Camera_Follow` and the lens of the mode and the shakes: no priority.
- Asked, a modifier blends in over `blend_in` from the weight it has (also halfway out); released,
  it blends out over `blend_out` and frees its slot. A camera plays `cam.CAMERA_MODIFIERS` (8).
- `distance`, `offset` and `shoulder` move the arm before its probe, so a longer arm stops at a
  wall; `roll` turns the view after it. The lens stays within `CAMERA_FOV_MIN..CAMERA_FOV_MAX`
  radians and the arm at 0 or more.

## Pitfalls that fail silently

- `Camera.fov` is vertical, in radians (`70*mm.RAD_PER_DEG`).
- A `Camera_Follow` that asks for a mode it cannot take is a problem of the camera
  (`camera.mode_*`): `engine.diagnostics`.
