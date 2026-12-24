---
name: gameplay
description: Named entity tags, interaction (focus, use and hold of targets) and debug drawing.
---

# Gameplay helpers

Waits (cooldowns, countdowns) are fields of your components: [waiting.md](waiting.md).

## Tags

`scene.Tags` says what kinds of things an entity is (a player, a structure, an enemy class), for
rules that match kinds: the `target_tags` of an ability effect, a game's own checks. Declare each
tag once as a constant and use the constant in code; data, the inspector and the API show its
name (`TAG_PLAYER` is `player`). Up to `scene.TAG_LIMIT` (64) tags.

```odin
TAG_PLAYER :: scene.Tag(0)
TAG_STRUCTURE :: scene.Tag(1)

if scene.tag_has(tags,TAG_STRUCTURE) {...}
```

`scene.tag_set` and `scene.tag_clear` change one tag (false past the limit); `scene.tag_has_all`
and `scene.tag_has_any` match a set (`scene.Tags{bits=1<<TAG_PLAYER}`). The tags of an ability row
(`Ability_Tag`) and its statuses are other data of the `abilities` plugin.

## Interaction

A target the player uses where it stands (a door, a lever, a shop) is a `scene.Interactable`; the
body that uses it is a `scene.Interactor` that names the action of the game that uses
(`action:"use"`). The engine reads that action from the seat that drives the body, on the server and
on the client that predicts it, with no call from the game.

- For `Look`, one ray follows the player's aim (`inp.aim`) or the body's forward direction.
  The engine walks up `Parent` from the first blocking `Collider` to the nearest `Interactable`.
  A panel can have its own target even when it shares a rigid body with a wall.
  A direct hit checks `reach` at the surface, so the edges work even with a narrow `look_angle`.
  If the ray misses or the target has no collider, its point can still qualify within that angle.
  With a third-person camera the point or surface must also be in front of the actor.
- `Direct` focuses only by that hit, never by its point. Use it for large or irregular props that
  must follow the silhouette of their collider. It needs a `Collider`, so spatial targets and
  worlds without physics cannot use it.
- Set `Interactor.sweep_radius` in meters to forgive an aim that passes near a `Look` or `Direct`
  collider. After the exact ray, a sphere of that radius follows the aim and the target it touches
  closest to the aim counts. The sphere goes through the walls, floors and clutter it grazes, so it
  reaches a coin on the floor or a button on a wall. With `sight` its point of contact needs a
  clear line from the eye, which hides what is behind a wall; without it, a wall hides nothing.
- Set `offset` in local meters for a point such as a door handle. It defaults to the pivot.
  Set `sight` to require a clear line from the eye to the point. With `sight` off a wall does
  not block the point. Without physics `Look` and `Proximity` use the point and sight is clear.
- `Look`, `Proximity` and spatial targets compete by highest `priority`. A hit of the ray wins ties,
  followed by a hit of the sweep, the nearest point, then the lowest entity and instance key.
- **Origin:** `Interactor.origin` defaults to `Aim` (reach and distance from the body, cone and
  sight from the camera). Choose `Body` or `Camera` to use that origin for all four checks. Without
  a camera the body supplies the aim and origin.
- **Use:** a press starts a hold of `hold_seconds` (0: the press uses it), its end completes it,
  letting go or losing the focus cancels it, and a new press starts it again.
- **Reservation:** set `Interactable.exclusive` to let one actor use the target at a time. The
  first press in actor order wins; competing actors see `Interaction_State.busy` and get a `Busy`
  event on press until cancellation, actor removal or the tick of completion. Each spatial instance
  on one entity is independent.
- **Results:** `core.Ref(scene.Interaction_Events)` gives `Focused`, `Unfocused`, `Started`,
  `Cancelled`, `Completed` and `Busy` with the actor and the target: a `server` step acts on
  `Completed`. The derived `scene.Interaction_State` of every `Interactor` holds the focused
  `target`, `busy` and its `hold`, written only when they change;
  `scene.interaction_progress(state,time)` gives the hold 0 to 1 for a bar.
- **Network:** both components replicate. A client predicts the holds of its own body, and a hold
  the server refuses goes with the correction. The state of the other bodies comes from the server,
  without events, so `busy` tells that another player holds an exclusive target. The target needs
  `multiplayer.Replicate` for that: without it no state can name it, the client learns that it is
  taken only when the server refuses, and `enabled` does not travel. A client can tell `Started`
  for a hold the server then refuses.
- **Prompt:** the HUD is the game's. Show what the focused target offers from its own components
  (a name, a price) and the binding of the action; the engine keeps no prompt text.

To supply spatial targets, declare a `@(storage,life="host",shared)` struct with a single
`scene.Interaction_Provider` field. Set its `query` in the storage default. The scene discovers
the provider automatically, including during replay. Read the supplied world without allocating.
Include any offset in the final world point in `Interaction_Candidate.position`. Use `instance=0`
for an entity or a stable nonzero key for an instance. Events and state carry both keys.

The `templates/game` wall is an example: hold `E` at it to shatter it (`game_shatter`), and the HUD
says so (`game_prompt`).

For a lever that drives a lift or lights, see [signals and movers](signals.md).

## Debug drawing

Receive `^render.Debug_Draw` from `mirai:engine/render` in a step of any package and submit a
world-space primitive, for example `render.debug_line(draw, from, to, {1,1,0,1})`: it is a request
queue the render step takes. Lines, rays, boxes, spheres, arrows and crosses share the renderer's
depth-tested debug line pass. A primitive draws once by default. Pass `duration` in frame seconds
to keep it visible longer. A fixed tick that runs again (a network correction, a replay of the
history) does not submit its primitives again. The request returns false if the bounded queue is
full or the duration is invalid.

A direction that belongs to an entity (where a sun shines, where a spawn point faces) is an
`render.Arrow` component instead: a solid arrow the editor always shows and the game draws only
with `in_game` on.
