# Seats, cameras and movement

Control splits across three packages:
- `engine/input` (`inp`): seats, actions, sole writer of `Seat.body` (`Seat_Requests`), and
  `Move_Input` (shared by camera, networking, replay).
- `engine/camera` (`cam`): seat cameras, following cameras, transitions, `camera_drive`, sole
  writer of `render.View_Camera`, `Camera_Follow`, and camera lenses (`Camera_Requests`,
  `Camera_Changes`, `Camera_Input`).
- `spawn` plugin: [spawn points](#spawn-points) and player bodies.

A **seat** (`Seat{slot, remote, body}`) is a player — local (`seat_local`) or of another end
(`remote`, set by the network) — and exists even without a body. For AI steering, see
[locomotion](../../mirai-physics/references/engine.md#what-drives-it).

## Seats

`input_seats` (`fixed`, `input`) creates local seats and updates tick actions.

- **Local count** comes from `Run_Players` (`life="keep"`, Play selector or `--players`).
  See [player defaults](../../mirai-core/references/host.md#the-player). The input system
  reuses scene seats per slot or spawns them at runtime.
- **Devices**: keyboard/mouse go to `Seats.focus`; 1 local player gets all gamepads, multiple get
  gamepad `i` -> slot `i`.
- **State**: `Seat` replicates with game children (`peer`, `player`, `body` stay `local`).
  `Seat_States` holds tick state (`seat_feed` local, `seat_receive` remote); `Frame_Actions`
  holds per-slot presentation actions.
- While [the first view](../../mirai-core/references/host.md#the-frame) is pending, local
  `Input_Of` and `Frame_Input_Of` actions are blocked. UI reads the devices and its own actions.
  Remote seats keep their received actions. Held buttons wait for release when control starts.
- **Holds**: `inp.hold(r, seat, action, value, ticks)` / `inp.let_go` in `^inp.Hold_Requests`
  inject action input by action id (tests, `play.input`). `input_holds` (`fixed`, `begin`)
  applies them for whole ticks before devices; they obey contexts/blocks/re-arming, skip
  `Frame_Actions`, and reject remote seats (`input.hold_remote_seat`).

## Actions

Declare actions as `@(actions)` `u8` enums (lowercase member names) with sibling defaults
`<enum>_defaults() -> [E]inp.Action_Bindings` or `<ENUM>_DEFAULTS` (generator registers via
`core.Actions_Info.defaults` into `inp.Action`, engine -> plugins -> game; structs holding
`[E]Action_Bindings` are rejected). See [named ids](../../mirai-core/references/core.md#named-ids).

```odin
@(actions)
Action :: enum u8 { Use, Aim, Zoom, Save }

MENU_CTX :: inp.Input_Context(1)

action_defaults :: proc "contextless" () -> [Action]inp.Action_Bindings {
    return {
        .Use  = inp.button(.E, .West),
        .Aim  = inp.button(.Mouse_Right),
        .Zoom = inp.axis(.Down, .Up, .Right_Y),
        // A chord needs the explicit binding.
        .Save = inp.action_default_in(MENU_CTX, .Button,
            inp.binding_chord(inp.binding_key(.S), .Left_Control)),
    }
}
```

- **Reading**: pass `inp.Input_Of(E)` (generator
  [parameter group](../../mirai-core/references/generator.md#parameter-groups)) for focused seat
  (`inp.pressed(in, .Use)`, `down`, `released`, `tapped`, `holding`, `value`, `vector`), body
  (`inp.pressed(in, body, .Use)`), or seat (`inp.seat_pressed(in, seat, .Use)`). Presentation:
  `inp.Frame_Input_Of(E)` / `inp.slot_frame_state`. Dynamic `inp.Action`: `inp.action_of`,
  `inp.action`, `seat_action`, `body_action`. In `fixed`, `inp.focused_body(in)` returns the
  body of the focused local seat or `core.NONE`.
- **Scale & rates**: `scale` applies after dead zone. In mouse-axis actions (`Look`), non-mouse
  bindings are rates per second; look travels/replays as per-tick delta.
- **Settings & rebuild**: `inp.Input_Settings` in `settings.mirai`
  ([settings](../../mirai-projects/references/projects.md#project-settings)) overrides defaults
  (`input_settings_put`/`input_settings_remove`). `input_map_build` rebuilds on revision change.
  Problems: `input.settings` (refused by `settings.set` via `input_settings_problem`),
  `input.action_unbound`, `input.default_*`. `input.get` lists entries.
- **Renaming**: rename enum member in code, rebuild, then run `names.rename` on `Action` (updates
  `Input_Settings` and project documents; refuses if old remains or new is absent; `names.create`
  cannot declare actions).
- **Re-arming & blocks**: switching body/focus or releasing a block re-arms held buttons (context
  change re-arms newly pressed buttons; losing keyboard fires `released`; axes keep moving).
  `inp.input_block(r, owner, seat, mask)` / `input_unblock(r, owner)` (`seat=NONE` = all local;
  1 block/owner; applied in `input_drive` to `Seat_State.blocked`). A blocked look frees the mouse
  (`gui.mouse_wanted`), so a menu need not release the body. Pending block and context requests
  each keep one slot per owner. The latest request replaces the previous one in place, even
  while the clock is paused. Other seat requests keep their order.

### Contexts

`inp.Input_Context` (`@(names)`, `< CONTEXT_CAPACITY`; always in `CONTEXT_BASE`, `CONTEXT_ALWAYS`
reserved) groups bindings via `button_in`, `action_default_in` or `"context"` in `Input_Settings`.

- `input.duplicate_binding` names two actions sharing a binding and chord in the same context
  after overrides. An any-pad binding overlaps each specific pad. Chord order does not matter.
- `inp.input_context_enter(r, owner, seat, ctx, modal)` / `inp.input_context_leave(r, owner)` in
  `^inp.Context_Requests` apply at `begin` and again in `apply` for requests from `intent`.
  Mounts switch in `input`. Changed local seats reuse the tick's sample and advance holds once.
  Received network samples keep their recorded actions.
- Pass `ignore_held_until_release=true` to `input_context_enter` to filter keys, mouse buttons
  and gamepad buttons already down when the context opens or closes. Only newly active bindings
  wait for release, including chords and digital directions. Other bindings of the same action
  remain usable. The default keeps the usual button re-arming and immediate axis response.
  The seat sample carries held controls through replay. `Saved_Context_Buttons` restores them
  before sampling, even after the context owner has left.
- Each owner has one entry. Dead owners leave automatically. Higher `priority` wins, with the
  latest entry on top for ties. Pass `priority=10` to `input_context_enter` to rank above the
  default of zero. Even negative priorities stay above the base context.
  `Saved_Input_Context` preserves priority and entry order in the snapshot. At `begin`,
  `input_contexts_restore` rebuilds the stack with remapped owners and seats before sampling.
  A seat lost across a load drops its entry. Only an explicit `NONE` seat means all local seats.
- Higher contexts take matching controls by default. A specific pad overlaps an any-pad binding.
  Set `Action_Bindings.pass_through=true` to let lower contexts read the same controls.
  A modal context still hides lower layers. `Frame_Actions` follow seat contexts without re-arming.
- `UI_Screen` with `input_context` enters while active (`Modal` enters modal instead of full
  block; see [gui](libraries.md#gui)). Evaluated only where devices live.

### Chords

`inp.binding_chord(binding, inp.code_key(.Left_Control))` (JSON `"chord": ["Left_Control"]`, up to
`CHORD_CAPACITY`) requires the modifiers to be held. While active, a longer chord takes its
modifiers from shorter chords and latches consumed trigger buttons until release, so releasing a
modifier first never leaks a shorter binding while keeping shared modifiers usable for shorter
chords once the longer chord ends. A non-modal menu binding Ctrl+S leaves S and WASD available
until Ctrl+S is pressed. For matching modifier sets on a shared control, the higher context wins.

## Driving

- `^inp.Seat_Requests` (`drive`, `release`, `focus`, blocks, `mount`, `dismount`) apply in
  `input_drive` (`fixed`, `input`). Released bodies zero move/buttons and keep look. Invalid
  requests make no partial changes and report problems (`input.body_taken`, `body_gone`,
  `server_decides`, `mount_taken`, `mount_blocked`, `not_riding`).
- **Frames**: `Move_Input.frame` (authored on the prefab) is `View` (a world move toward the
  seat's view: what walks) or `Body` (the body's own axes, right/up/back: what steers itself,
  [vehicles](../../../../docs/game/character/vehicles.md)); for a `Body` frame `camera_drive`
  writes only the look and the buttons, and `move_set` keeps the frame of an existing row.
- **Forward**: `camera_drive` (`fixed`, `input`, after `camera_select` + `input_drive`) writes
  `Move_Input` from seat actions in the `core.Vertical` frame (+ `Vertical.turn`) toward the
  seat's tick view (`input.Seat_View`: yaw, pitch and the eye from the body; `camera_blend` writes
  `Slot_Views` as it draws,
  `input_seats` gives it to the seat, the network to remote seats), never camera transforms.
  Look-with-body cameras (`Eyes`, aiming `Orbit`, body camera without `Camera_Follow`) turn body
  look, from the view when the seat comes from an `Apart` camera; others face movement along the
  view; no camera uses world `-Z`.
- **Mounts** (`engine/input/mounts.odin`): `inp.Mount{drives,input_context,hide,keep_input,
  exits,rider}` is a place a body rides while its seat drives `drives` (none: the mount). The
  server applies `mount`/`dismount` atomically (`Mount.rider` and `Seat.body`, both replicated);
  `input_mounts` derives on every end the rider's `Parent`, `core.Carried` (physics: no body;
  multiplayer: no pose; render: hidden with `hide`), the input context and the exit place (first
  of `exits` a `core.World_Queries` probe finds clear). A destroyed mount leaves its rider where
  it was (core settle); a seat that is released or disconnects lets its rider off.
  `Mount_Events` tells presentation.
- **1:1 index**: `body_of` reads `Seat`; `seat_of` reads `core.Ref(inp.Seats)` (also a rider that
  keeps its input), `driver_of` only what a seat drives. `Seats` is
  derived (reset on load); dead owners/seats auto-clean. AI and scripts write the `Move_Input` of
  bodies no seat drives with `move_set` (`world_velocity` for m/s) and drop it with
  `move_release`; seated bodies are the seat's.

```odin
@(step="fixed")
swap_body :: proc(
    seats:^core.Table(inp.Seat,.Read), actions:inp.Input_Of(Action),
    seat_req:^inp.Seat_Requests, cam_req:^cam.Camera_Requests,
    cam_chg:^cam.Camera_Changes, cam_state:core.Ref(cam.Cameras),
    target, shared_cam, body_cam:core.Entity,
) {
    seat := core.entity_at(seats, 0)
    if inp.seat_pressed(actions, seat, .Use) { inp.drive(seat_req, seat, target) }
    if inp.seat_pressed(actions, seat, .Aim) {
        if cam.camera_overriding(cam_state, seat) {
            cam.camera_override_remove(cam_req, seat)
        } else {
            cam.camera_override(cam_req, seat, seat, shared_cam, blend={seconds=0.5})
        }
        cam.camera_mode(cam_chg, body_cam, .Third_Person)
    }
}
```

## Spawn points

`spawn` plugin manages `Spawn_Point{prefab, players}` (`players=true` for seats, `false` for game
spawns; disabled points skipped; round-robin when `point=NONE`). Prefab order: request `path` ->
point `prefab` -> `Spawn_Settings.prefab` (seats only).

- `^spawn.Spawn_Requests` (`spawn.spawn(r, seat, path="", point=NONE)`, `spawn.respawn(r, body,
  point=NONE)` using [`core.place`](../../mirai-core/references/core.md#requested-places)) run in
  `spawn_step` (`fixed`, `input`) before `input_drive`, so spawned bodies drive the same tick.
- Seat bodies are `transient` + `Seat_Body` (auto-destroyed by `spawn_seat_bodies` when seat
  leaves); game spawns (`seat=NONE`) keep `Id`. Auto-spawn runs whenever `Spawn_Settings.prefab`
  or any player point names a prefab (retrying after `SPAWN_RETRY`).
- During a standalone opening, `spawn_opening` previews the local slots' automatic destinations
  for streaming. It reads the round-robin without advancing it. Seats with bodies already stream
  from their own positions. Only the first fixed tick creates the missing players.
- **Editor Play**: with no player point, spawns at `scene.Play_Origin`; `Play_Origin.asked` places
  player 1's first body there (`Spawning.asked_given`) and emits `Spawned_At_Origin`
  (`spawn_physics` rests collider on ground).
- **Problems & limits**: `SPAWN_CAPACITY`/tick (`spawn.spawns_full`), `spawn.no_spawn_point`,
  `scene.spawn`, `spawn.client_spawn` (clients never spawn). Replicated prefabs receive their
  seat's connection as `owner` (see
  [replicated entities](../../mirai-networking/references/multiplayer.md#what-the-game-declares)).
  Collision presets live on the prefab's `Collider`
  ([presets](../../mirai-physics/references/engine.md#collision-categories-and-presets)).

```odin
spawn.spawn(spawn_req, seat)                          // next player point or project prefab
spawn.spawn(spawn_req, core.NONE, "ai/Zombie.scene")  // game entity at non-player point
spawn.respawn(spawn_req, body)                        // reset body to next point
inp.hold(hold_req, seat, inp.action_of(actions, .Use), {1, 0}, ticks=2)
```

## Cameras

- `camera_selected` picks latest valid override else `body_camera` (the active `render.Camera`
  on/under the body, else the first; subtrees of riders, `core.Carried`, are skipped). A change of
  the seat's body blends over `BODY_BLEND` instead of cutting. `inp.aim(aims, body)`
  (`engine/input/aim.odin`) is the seat's `Seat_View` placed on the body: origin, direction and
  rotation alike on every end (a server aims a remote seat by the view it sent; `view_test.odin`
  in `plugins/multiplayer/runtime`). `inp.look_kick` (`look.odin`,
  `Look_Kicks`) turns the `Move_Input` look of a body from the next fixed tick, which a camera that
  looks with the body follows, so a recoil moves the view and the aim alike on every end; a camera
  that turns apart is not turned.
- **Free camera**: in editor Play (`Play_Origin`), if player 1 has no body and scene has no active
  `Camera`, `camera_free` spawns a flying camera; gone permanently once player 1 drives a body
  (never in shipped builds).
- **Overrides & activation**: `camera_override`/`camera_override_remove` (`Camera_Requests`;
  failures report `camera.*`) settle in `camera_select` (`fixed`, `input`); `Cameras` is derived.
  `Camera_Activation{action, blend}` (`Aim` preset) overrides while holding `action`.
- **Views & transitions**: `camera_blend` (`late`, `end`) writes `Camera_Views`, `input.Slot_Views`
  and
  `render.View_Camera` (`posed` preserves temporal history; no blend marks `cut`). Transitions
  track moving bodies, orbit around pivots, dolly-zoom between perspective and ortho, and set
  `core.View.focus` at orbit pivot for
  [GI](../../mirai-rendering/references/gi.md#probe-volume). Split-screen uses `camera_local_views`
  (`host.app_player_rect`, `host.app_views_set`,
  [Play](../../mirai-editor/references/editor.md#play)).

### Following cameras

`Camera_Follow` (`locks="core.Transform"`; runtime `Camera_Follow_State`; `target=NONE` resolves
to driven ancestor/root/focused player; writing its transform elsewhere triggers `core.fail`).

| Mode | Behavior |
| --- | --- |
| `Follow` | Smoothed pivot at `offset` (`half_life`, `up_half_life`), optional `look_at`, `dead_zone`, `look_ahead`/`look_ahead_max` |
| `Orbit` | Orbits pivot at `distance`/`shoulder` (`yaw`/`pitch`/`min_pitch`/`max_pitch`), `look_up_offset`/`look_down_offset`, `Spring_Arm` probe (`probe_radius` via [`core.World_Queries`](../../mirai-core/references/core.md#world-queries), `pull_grace`/`pull_time`/`return_delay`/`return_time`/`arm_margin`, `engine/camera/rigs.odin` also has `Follow`/`Orbit`/`Shake`), `hide_within` fades `<2x` and hides `<1x`; `aim` follows `Move_Input` look, else `turn`/`recenter`/`camera_look` |
| `Eyes` | First-person at `offset` following `Move_Input` look |

`Camera_Follow.frame`: offset, orbit and look in the target's vertical (`Vertical`), also its
heading (`Heading`, behind a hull that turns) or its whole rotation (`Rotation`, a turret).

An Orbit uses `World_Query.sweep_drawn` at the frame's alpha for both legs, pivot to shoulder and
the resulting shoulder to camera. They ignore only the target body. Other bodies, including
the one carrying the target, can shorten either leg.

- **Modifiers**: `camera_modifier`/`camera_modifier_release` (`Camera_Modifiers`, by `id`, up to
  `CAMERA_MODIFIERS` a camera) add `fov`, `distance`, `offset`, `shoulder` and `roll` by their
  weights over the mode, each with its own `blend_in`/`blend_out` (asked again mid blend-out it
  resumes from its weight). Distance, offset and shoulder go in before the arm probe, roll after;
  the lens of the mode, the shakes and the modifiers sum into `render.Camera.fov` each frame from
  `Camera_Follow_State.fov_own`, within `CAMERA_FOV_MIN..CAMERA_FOV_MAX`
  ([guide](../../../../docs/game/character/camera.md#add-to-the-view-without-changing-its-mode)).
- **Look holds**: `camera_look_hold(&Camera_Requests, owner, seat, move)` /
  `camera_look_release(owner)`, served by `camera_select` into `Cameras.overrides` as a `held`
  `Camera_Override` (no camera; each owner has one held and one shown entry, sharing
  `OVERRIDE_CAPACITY`; a dead owner or seat lets go; `camera.look_hold_seat`). While held the look
  action turns neither the `Move_Input` look (`camera_drive`) nor a `turn` Orbit (`camera_follow`),
  and an Orbit does not recenter; the action is not blocked, so the game still reads it. `move`
  zeroes the seat's `Move_Input.move` (not of a body that steers itself). Release resumes from the
  held look. `look_held(cameras, seat)` tells. Modifiers, shakes, `camera_look` and `look_kick`
  still apply.
- **Reticle** (`reticle.odin`, pure): the game keeps `at` (plane 1 m ahead, x right, y up);
  `reticle_steer(at, look, fov, aspect)` turns it at `input.LOOK_SPEED` and clamps it to the view,
  `reticle_direction(at, rotation)` is the world ray from `inp.aim`, `reticle_screen` gives -1..1.

- **Own body**: `camera_blend` writes `render.View_Bodies`; lens `own_hidden` hides layers
  (`HEAD_LAYER`, `Skin_Part` in
  [animation](../../mirai-animation/references/animation.md#components-and-shared-data))
  upon blend arrival only. Other views, shadows, reflections, and mirrors draw the full body.
- **Vertical & queues**: offsets/orbit/look use
  [`core.Vertical`](../../mirai-core/references/core.md). `Camera_Input` is per-frame (`late`);
  `Camera_Requests` is per-tick (`fixed`).
- **Modes**: `Camera_Setup{follow, lens}` and `CAMERA_PRESETS` via
  `camera_mode(&Camera_Changes, camera, preset_or_setup, blend)` (idempotent; preserves target and
  free orbit look; failures report `camera.mode_*`). Preview:
  [camera preview](../../mirai-editor/references/editor.md#camera-preview).

## Networking

- Server decides driving and spawning (`owner` from the `multiplayer.Net_Seat` of the seat);
  `Seat.body` replicates. A client makes no seats: it plays at the replica it owns, slot 0, and
  the others are `remote`
  ([authority](../../mirai-networking/references/multiplayer.md#authority-and-players)).
- `input` has no net dependency: clients only drive `core.owned` bodies (`input.server_decides`),
  drop unowned ones; `spawn` rejects client spawns (`spawn.client_spawn`).
- Clients send only slot 0 `inp.Remote_Actions` with its `Seat_View` (`seat_remote` -> server
  `seat_receive`); bindings stay client-local; other peers receive only `Move_Input`.
- Disconnected seats wait disabled; on timeout they are removed and `spawn` destroys `Seat_Body`.
  Rollback restores `Seats`, `Seat`, `Seat_States` with the world.
