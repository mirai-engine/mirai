---
name: ai
description: Enemies and NPCs in a Mirai game - minds, think and actions, scores, perception
  (sight, hearing, memory), navigation and nav agents, smart objects, patrol, chase, attack,
  tokens, bosses, cover. Use for zombies, guards, bots, hordes, drones; there are no FSMs or trees.
---

# Game AI

Enable `behavior` in `project.mirai`. It brings in navigation and physics. A mind proposes
actions with scores. The highest score wins, subject to the running action's commitment.

## Map

- [Write a mind and patrol](ai/mind.md) and [remember targets and plans](ai/decisions.md).
- [Smart objects](ai/smart-objects.md), [animation](animation.md), [networking](networking.md).

## What an enemy is

Components on one entity: `core.Transform`, a physics `Character` with a capsule collider and a
`Walk` (or `Fly`, `Swim`), `nav.Nav_Agent`, `behavior.Perceiver`, `behavior.Perceivable` (its
team), `behavior.Mind_Agent{mind=behavior.mind_name("zombie")}` and an `anim.Animation` to be seen.
The capsule selects the navigation class. In Play a size none holds gets one; list it to bake it.

- With `Walk` and no `Character`, a crowd agent walks the mesh and links without collision.
  Navigation steers around others and writes `core.Motion` for motion matching.
- Set `Nav_Agent.school` with `avoidance` for ambient swimmers or fliers. They steer by class
  within 2 m cells and can overlap. Leave it off for individual avoidance.
- The navmesh builds itself from the world's static collision (a `Nav_Bounds` limits it). A mover
  that blocks ways is a `Nav_Obstacle`, a costlier or forbidden zone a `Nav_Area`: each a `Box` or
  `Sphere` `Volume` on its entity ([regions](world/regions.md)). Jumps, ladders, doors: `Nav_Link`s.
- In Play, `Navigation_Settings.resident` loads within 128 m of sources (zero or none allows
  all). Keep `resident_remove` (160 m) larger. A baked `.navmesh` follows the scene ID.
- Perception: `Perceiver.notices` is a `Teams` mask; the subject has a `Perceivable` with a team
  and a collider for the sight ray. The cone looks along -Z from the capsule's head, or `eyes`.

## Recipes

- **Decide.** In `think`, propose a low patrol score with `ai.propose(t, .Patrol, 0.1)`.
  Score chase higher when `ai.memory_best(&perception.memory, here)` finds a target. Attack
  scores highest up close. Only positive scores count.
- **Act.** Check `a.phase` for `Enter`, `Update` or `Exit`. Return `.Running`, `.Success` or
  `.Failure`. Move with `behavior.move_act(a, goal)`, `patrol_act(a)`, `chase_act(a, target, m)` or
  `wander_act(a, radius)`, to a random point it reaches: a raw one may be off the mesh and fail.
  Wait with `ai.after(a, s)`. Run a list with `ai.steps(a, .A, .B)` or `ai.sequence_set` on entry.
- Keep numbers and flags in `ai.act_memory(a, My_Data)`, zeroed on entry. Store targets with
  `behavior.act_entity_set(a, "target", target)` so saved games can resolve them on load.
  Scenes hold the mind name. The engine creates the saved `Mind_State` automatically.
- **Events** (damage, stun): a field of your component, written by whoever causes it; `think`
  proposes the reaction above the rest and the action clears the field on `Enter`.
- **Boss phases:** health is data that changes what `think` proposes; an attack calls
  `ai.commit(a, score)` on `Enter` so it finishes; stun and death propose above everything.
- **Cooldowns:** in `think`, `ai.mind_ready(t.mind, Boss_Act.Slam, t.tick, t.dt, 5)`.
- **Hordes:** the attack takes `ai.token_take(a, u64(target), N)` and `think` proposes it only if
  `ai.reserve_free(t, target, N)`; the rest circle. Tokens release on `Exit`.
- **Hearing:** `noise(noises, {position, loudness, maker})` reaches a `Perceiver` within `loudness`
  times its `hearing` m that notices the maker's team (else `team`; none: all). `listener`: only
  it, anywhere (a hit). `age` (ticks) dates a report: never over a fresher one.
- **Smart objects** offer supplies or cover. Propose a trip to an open offer with `think`.
- **Move requests:** `nav.nav_move_to`, `nav_wander`, `nav_follow`, `nav_stop`, `nav_look_at`,
  `nav_look_along` on `Nav_Requests`; then `Arrived`, `Arrived_Partial` (cut short) or `Failed`.
- **Animation** uses `requests:^anim.Animation_Requests` from the step. Call `anim.look` or
  `anim.play(requests,behavior.agent(a),"Bite")`. Clients follow the server's playback.

## Pitfalls that fail silently

- `behavior.minds_run` registers a name of 1 to 15 bytes. An agent without a matching
  registration stays idle. See `behavior.mind` in `engine.diagnostics` for invalid names.
- `Exit` must release what `Enter` requested. The `behavior` acts stop the agent on abort;
  an action that calls `nav.nav_move_to` itself must `nav_stop` when `a.cause == .Aborted`.
- `think` only reads and proposes; state changes go in the actions.
- `behavior.PERCEIVER_DEFAULT` notices every team, its own included; set `notices`.
- Agents that appear while playing: [at spawn points](core/prefabs.md#at-spawn-points).
- The navmesh builds while agents, a `Nav_*` component, a bake or a place query ask for it: an
  early path or query is `Waiting`. `Failed`: `engine.diagnostics` (`navigation.off_mesh`).
- Watch with `behavior.inspect` and `explain=true`. Repeat for the last eight decisions in
  [`explain.recent`](ai/decisions.md#inspect-a-decision). See also `behavior.history`.
- In paused Play or Simulate, select a mind to narrow the Mind targets overlay's arrows.
- History and seek run navigation and influence updates as the world advances. Only a live
  `core.Sync_Check` records a one-tick navigation journal to verify replay.
