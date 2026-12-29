---
name: character
description: Player and character control in a Mirai game - Character, Walk (speed, jump, jump_cut,
  sprint), input actions, seats, Camera_Follow pitch, spawn points, platforms, triggers, swimming.
---

# Game character

A player is a seat (`inp.Seat`) that drives a body (`Seat.body`); a body that walks is a physics
`Character`. Plugins `physics` and `spawn` in `project.mirai`. Imports: `phys
"plugins:physics/runtime"`, `inp "mirai:engine/input"`, `cam "mirai:engine/camera"`.

## Map

- A whole third-person game, prefab, camera and rules: [third-person](third-person.md).
- The prefab of a walking body: [Body](#body). Speed, jump, sprint, crouch: [Walk](#walk).
- Dashes, conveyors and root motion use [layered moves](character/layered-moves.md).
- Your own actions, reading them, who drives what: [actions-seats.md](character/actions-seats.md).
- First or third person, changing or holding the view, `pitch`: [camera.md](character/camera.md).
- Lifts, moving floors, trigger zones: [platforms-triggers.md](character/platforms-triggers.md).
- Water, swimming, the surface at a point: [swimming.md](character/swimming.md).
- Boats, submarines, turrets, getting in and out of them: [vehicles.md](character/vehicles.md).
- Health, damage, death and respawn, timed attacks: [abilities.md](character/abilities.md).
- A gun, its magazine, headshots and recoil: [weapons.md](character/weapons.md).
- [Enemies](ai.md), [clips that follow speed](animation.md) and [online play](networking.md).

## Body

No spawn or camera code: `settings.mirai` names the player prefab,
`{"Spawn_Settings":{"prefab":"<Asset_Id>"}}`, the scene has `spawn.Spawn_Point{players=true}`
entities (one may name a prefab of its own, which wins over the project's there), and the prefab
holds the pieces of [a whole player](third-person.md), a file of `assets/` written
through the API. Its camera is the `Camera` under the body; a body and a camera both face -Z, so
the eyes child needs no turn. For a first-person view:

```json
{"method":"scene.write","params":{"root":"Player","entities":[{
 "children":[{"name":"Player view",
   "components":{"Camera_Follow":{"mode":"Eyes","offset":[0,1.6,0]}}}]}]}}
```

Forward for the seat is what its camera says: `Eyes` or an `Orbit` that aims turns with the look
and the body looks where the player looks; another orbit or follow camera moves the body along
the view, and the body faces where it goes; without a camera, -Z of the world. The body turns at
the `turn_speed` of its `Walk` (or of its `Fly` or `Swim` while it flies or swims). A game that
drives a body itself writes its `inp.Move_Input`: `move` in the world and the `look_yaw` to face.

## Walk

A walker is a `Character` and a `Walk` of the `locomotion` plugin, which the project enables
(`import locomotion "plugins:locomotion/runtime"`); it starts walking, or as `locomotion.set_mode`
asks. Start from `locomotion.WALK_DEFAULT`, then set `max_speed`, `jump_height` and the rest
(`component.list` on `Walk`). **`jump_height`** is the highest a jump goes, held to its apex, and
what navigation lets agents jump. **`jump_cut`** is the share of its upward speed a jump keeps when
the button is let go while rising: `0.4` lets a tap make a short hop, `1` or `0` keeps all of it.
**`air_control`** is the share of `acceleration` left in the air. **`air_braking`** slows a jump
when the move is let go, but not what a launch or a moving floor gave; `0` keeps its speed. To
sprint without the button, a player setting, a fixed step before `locomotion_prepare` sets the
`Sprint` bit (`inp.action_bit`) in `Move_Input.buttons`. Locomotion steers from the seat's actions.
For a jump pad use `locomotion.launch(requests,e,v)` with
`requests:^locomotion.Locomotion_Requests`. A fourth argument `.Override` replaces the velocity.
Other modes use `locomotion.Fly`, `locomotion.Swim`, `locomotion.Slide` and `locomotion.Mantle`.
With `SLIDE_DEFAULT`, a new Sprint press exits a slide. Holding Sprint into it keeps it going.
Set `cancel_on_sprint=false` to ignore the press. The `abilities` plugin lets windows raise the
`speed`, `jump` and `acceleration` attributes of its `Ability_User` (with optional `ramp_in`), a
`per_second` cost with `regen_delay`, the locomotion modes that pause the cost and end the ability
(`pause_modes`, `end_modes`, `end_grace`) and a condition on the speed of the body. For a ledge
ahead the game asks `locomotion.ledge_ahead`.

## Pitfalls that fail silently

- A `Character` with no `Collider` is the problem `physics.character_capsule` in
  `engine.diagnostics`.
- A `Camera_Follow` owns the `Transform` of its entity; do not write it. The player sees through
  the `Camera` under the body its seat drives; `Camera.active` is only the fallback.
- Without a player prefab (`Spawn_Settings.prefab`, or one on a point with `players` on) nobody
  gets a body: in the Play of the editor player 1 flies a free camera from the editor's view.
- A `Spawn_Point` with no `prefab` only places bodies the request or the project names, and one
  with `players` off never gives a seat its body: it is for enemies
  ([prefabs](core/prefabs.md#at-spawn-points)).
