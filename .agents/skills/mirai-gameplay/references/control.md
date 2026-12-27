# Seats, cameras and movement

- `engine/input` (`inp`): seats, actions, `Move_Input`; sole writer of `Seat.body`.
- `engine/camera` (`cam`): cameras of the seats, following cameras and transitions; sole writer of
  `render.View_Camera`, `Camera_Follow` and the lens of its cameras.
- Plugin `spawn`: [spawn points](#spawn-points) and player bodies.

A **seat** is a player, of this machine or of another end (`remote`), and exists also without a
body. Steering an AI is in [locomotion](../../mirai-physics/references/engine.md#what-drives-it).

## Seats

- The number of local seats is of the run (the Play selector or `--players`,
  [defaults](../../mirai-core/references/host.md#the-player)), never of the scene.
- Keyboard and mouse go to `Seats.focus`. One local player has every gamepad; of several, gamepad
  `i` is of slot `i`.
- While [the first view](../../mirai-core/references/host.md#the-frame) is pending local actions are
  blocked; UI still reads the devices. A held button waits for release when control starts.
- `inp.hold(r,seat,action,value,ticks)` presses an action from code (tests, `play.input`). It obeys
  contexts and blocks, does not show in `Frame_Actions`, and refuses remote seats.

## Actions

Declare them as an `@(actions)` `u8` enum with its defaults beside it: `<enum>_defaults()` or
`<ENUM>_DEFAULTS` ([named ids](../../mirai-core/references/core.md#named-ids)).

```odin
@(actions)
Action :: enum u8 { Use, Aim, Zoom, Save }

MENU_CONTEXT :: inp.Input_Context(1)

action_defaults :: proc "contextless" () -> [Action]inp.Action_Bindings {
    return {
        .Use  = inp.button(.E, .West),
        .Aim  = inp.button(.Mouse_Right),
        .Zoom = inp.axis(.Down, .Up, .Right_Y),
        // A chord needs the explicit binding.
        .Save = inp.action_default_in(MENU_CONTEXT, .Button,
            inp.binding_chord(inp.binding_key(.S), .Left_Control)),
    }
}
```

- **Reading:** a step takes `inp.Input_Of(E)`
  ([parameter group](../../mirai-core/references/generator.md#parameter-groups)) and asks for the
  focused seat (`inp.pressed(in,.Use)`), a body (`inp.pressed(in,body,.Use)`) or a seat
  (`inp.seat_pressed`). Presentation takes `inp.Frame_Input_Of(E)`.
- **Look:** a mouse axis is a delta and any other binding a rate per second; the look travels and
  replays as a delta per tick.
- **Settings:** `inp.Input_Settings` overrides the defaults
  ([settings](../../mirai-projects/references/projects.md#project-settings)); `input.get` lists the
  result.
- **Renaming:** rename the member in code, rebuild, then call `names.rename` on `Action`, which
  updates settings and documents.
- **Re-arming:** a change of body or focus and the release of a block wait for held buttons to be
  released; axes go on. Losing the keyboard fires `released`.
- **Blocks:** `inp.input_block(r,owner,seat,mask)`, one per owner and seat; `NONE` as seat is every
  local one. `input_unblock` gives back all of an owner, `input_unblock_seat` one.
  A blocked look frees the mouse, so a menu does not need to release the body.

### Contexts

An `inp.Input_Context` (`@(names)`) groups bindings that exist only while something enters it with
`inp.input_context_enter(r,owner,seat,context,modal)`. A request made in `intent` acts in the same
tick.

- The higher `priority` wins, then the latest. A higher context takes the controls it binds unless
  the action has `pass_through=true`; a modal one hides everything below.
- Each owner has one entry, which leaves when the owner dies. Only an explicit `NONE` seat means all
  local seats. Saves keep the stack.
- `ignore_held_until_release=true` makes the bindings that become active wait for the release of
  what was already down; the default lets axes answer at once.
- `input.duplicate_binding` names two actions with the same binding and chord in one context.
- A `UI_Screen` with `input_context` enters while it is active, and `Modal` then enters modal
  instead of blocking everything ([gui](libraries.md#gui)).

### Chords

`inp.binding_chord` (JSON `"chord": ["Left_Control"]`) asks for modifiers. The longer chord takes
its modifiers from shorter ones and keeps its trigger until it is released, so letting go of the
modifier first never fires the plain binding. A menu that binds Ctrl+S leaves S free until Ctrl is
down.

## Driving

- `^inp.Seat_Requests` (`drive`, `release`, `focus`, `mount`, `dismount`, blocks) apply in
  `input_drive`. A refused request changes nothing and reports `input.*`.
- **`Move_Input` is one request for any driver:** a move and a look. `Move_Input.frame` is authored
  on the prefab: `View` moves toward the view of the seat (what walks), `Body` along the axes of the
  body (what steers itself, [vehicles](../../../../docs/game/character/vehicles.md)).
- `camera_drive` writes it from the actions, toward the view of the seat (`input.Seat_View`), never
  from the transform of a camera: that is what makes a server and a replay agree. With no camera,
  forward is world `-Z`.
- AI and scripts write the bodies no seat drives with `move_set` and leave them with `move_release`.
- **Mounts:** an `inp.Mount` is a place a body rides while its seat drives `drives`. Only the server
  mounts and dismounts. Every end derives the parent, the context, the exit and `core.Carried` from
  it. A destroyed mount leaves the rider where it was, and a seat that goes lets its rider off.
- `body_of` gives the body of a seat, `seat_of` its seat (also of a rider that keeps its input),
  `driver_of` only what a seat drives. `Seats` is derived.

```odin
if inp.seat_pressed(actions, seat, .Use) { inp.drive(seat_requests, seat, target) }
cam.camera_override(camera_requests, seat, seat, shared_camera, blend = {seconds = 0.5})
cam.camera_mode(camera_changes, body_camera, .Third_Person)
```

## Spawn points

`Spawn_Point{prefab,players}`: with `players` it gives seats their body, without it only what the
game spawns (enemies). The prefab is that of the request, else of the point, else (seats only)
`Spawn_Settings.prefab`.

- `spawn.spawn(r,seat,path,point)` and `spawn.respawn(r,body,point)` act before `input_drive`, so
  the body drives in the same tick. With `seat=NONE` it is an entity of the game.
- Bodies of seats appear by themselves when any player point or the settings name a prefab. They are
  transient and go with their seat.
- **Editor Play** without a player point spawns at `scene.Play_Origin`; playing from a place puts
  there the first body of player 1.
- Clients never spawn (`spawn.client_spawn`). A replicated prefab gets the connection of its seat as
  owner ([replicated
  entities](../../mirai-networking/references/multiplayer.md#what-the-game-declares)).
- Collision presets go on the `Collider` of the prefab
  ([presets](../../mirai-physics/references/engine.md#collision-categories-and-presets)).

```odin
spawn.spawn(requests, seat)                           // next player point or project prefab
spawn.spawn(requests, core.NONE, "ai/Walker zombie.prefab")  // of the game, at a non-player point
spawn.respawn(requests, body)
```

## Cameras

- The camera of a seat is its latest valid override, else the active `render.Camera` on or under its
  body, never one of a rider. A change of body blends instead of cutting.
- `inp.aim(aims,body)` gives origin, direction and rotation of the aim, the same on every end: use
  it for shots, never the camera. `inp.look_kick` turns the look itself, so a recoil moves view and
  aim together.
- With no body and no active camera, editor Play gives a flying one until player 1 drives a body.
- **Overrides:** `camera_override`, one per owner and seat. `camera_override_remove` takes back all
  of an owner, `camera_override_remove_seat` one.
  `Camera_Activation` overrides while an action is held. A [shot](cinematics.md#shots-and-actions)
  asks `cinematic=true`, and only the override that wins sets `core.View.cinematic`.
- **Transitions** follow moving bodies and turn around the pivot of an orbit. A cut is marked `cut`;
  any other change keeps the temporal history of the renderer.

### Following cameras

`Camera_Follow` owns the `Transform` of its camera: writing it elsewhere is a `core.fail`.

| Mode | Behavior |
| --- | --- |
| `Follow` | Smoothed pivot at `offset`, with optional `look_at`, `dead_zone` and `look_ahead` |
| `Orbit` | Turns around the pivot at `distance` and `shoulder`, with an arm that shortens against the world and hides the body when very near; `aim` follows the look of `Move_Input` |
| `Eyes` | First person at `offset`, following the look of `Move_Input` |

- `target=NONE` resolves to the driven ancestor, the root or the focused player. `frame` says
  whether offset and look follow the vertical of the target, also its heading (behind a hull that
  turns) or its whole rotation (a turret). For `Eyes` with `Move_Input`, `Heading` turns the offset
  and keeps the look relative to the vertical, since the look already includes yaw.
- The arm ignores only the target: what carries it can shorten the arm.
- **Modes:** `camera_mode(changes,camera,preset or Camera_Setup,blend)` can be asked every tick and
  keeps the target and the free look.
- **Modifiers** (`camera_modifier`, by `id`) add `fov`, `distance`, `offset`, `shoulder` and a turn
  over the mode, each with its blends
  ([guide](../../../../docs/game/character/camera.md#add-to-the-view-without-changing-its-mode)).
- **Look holds** (`camera_look_hold`) stop the look action from turning the view without blocking
  it, so the game still reads it for a reticle or a minigame. `look_held` tells.
- **Reticle** (`reticle.odin`): the game keeps the point and steers it with `reticle_steer`;
  `reticle_direction` gives the ray from `inp.aim`.
- **Own body:** `own_hidden` of the lens hides layers of the body (the head,
  [animation](../../mirai-animation/references/animation.md#components-and-shared-data)) in its own
  view, once a blend arrives. Shadows, reflections and other views draw it whole.
- `Camera_Requests` is served per tick, from `fixed`; `Camera_Input` per frame, from `late`.
- Preview: [camera preview](../../mirai-editor/references/editor.md#camera-preview).

## Networking

- The server decides who drives and what spawns; `Seat.body` replicates. A client makes no seats: it
  plays at the replica it owns as slot 0 and the others are `remote`
  ([authority](../../mirai-networking/references/multiplayer.md#authority-and-players)).
- A client sends the actions and the `Seat_View` of slot 0, never its bindings. Other ends get only
  `Move_Input`.
- The seat of a lost connection waits disabled; past the timeout it goes with its body.
