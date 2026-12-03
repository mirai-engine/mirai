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
- Your own actions, reading them, who drives what: [actions-seats.md](character/actions-seats.md).
- First or third person, changing or holding the view, `pitch`: [camera.md](character/camera.md).
- Lifts, moving floors, trigger zones: [platforms-triggers.md](character/platforms-triggers.md).
- Water, swimming, the surface at a point: [swimming.md](character/swimming.md).
- Boats, submarines, turrets, getting in and out of them: [vehicles.md](character/vehicles.md).
- A gun, its magazine, headshots and recoil: [weapons.md](character/weapons.md).
- Enemies: [ai](ai.md); clips following the speed: [animation](animation.md); online:
  [networking](networking.md).

## Body

No spawn or camera code: `settings.mirai` names the player prefab,
`{"Spawn_Settings":{"prefab":"<Asset_Id>"}}`, the scene has `spawn.Spawn_Point{players=true}`
entities (one may name a prefab of its own, which wins over the project's there), and the prefab
holds the pieces of [a whole player](third-person.md#2-the-player), a file of `assets/` written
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
(`import locomotion "plugins:locomotion/runtime"`); it starts walking, and a game that starts it
flying or swimming asks `locomotion.set_mode`. Start from `locomotion.WALK_DEFAULT`, then set
`max_speed`, `jump_height` and the rest (`component.list` on `Walk`: sprint, air control, coyote
time, crouch). **`jump_height`** is the highest a jump goes, held to its apex, from walking, from
a slide or out of the water, and the height navigation lets agents jump. With **`jump_rise`** a
jump starts slower and keeps that speed while held for up to `jump_rise` seconds, so a tap goes
lower than a held jump. **`jump_cut`** is the share of its upward speed a jump keeps when the
button is let go while rising: `0.4` lets a tap make a short hop, `1` or `0` keeps all of it.
Locomotion does the rest from the seat's actions: the game sets how fast (`max_speed`), it does
not steer by writing a velocity. A launch, such as a jump pad, works on a `Character`:
`phys.set_velocity(requests,e,v)` replaces its velocity and `phys.apply_impulse(requests,e,impulse)`
adds to it, with `requests:^phys.Body_Requests`. Flying and swimming are components too
(`locomotion.Fly`, `locomotion.Swim`), and so are a slide and a climb onto ledges
(`locomotion.Slide`, `locomotion.Mantle`). What costs stamina or energy (a sprint with an energy
bar, a jump off a ledge with a boost) is data of the `abilities` plugin, not of locomotion: windows
that raise the `speed`, `jump` and `acceleration` attributes of its `Ability_User` (with optional
`ramp_in`), a `per_second` cost with `regen_delay`, the locomotion modes that pause the cost and
end the ability (`pause_modes`, `end_modes`, `end_grace`) and a condition on the speed of the body;
a ledge ahead is a few lines of the game that ask `locomotion.ledge_ahead` and use the ability.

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
