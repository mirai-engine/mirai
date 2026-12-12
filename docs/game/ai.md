---
name: ai
description: Enemies and NPCs in a Mirai game - minds, think and actions, scores, perception
  (sight, hearing, memory), navigation and nav agents, smart objects, patrol, chase, attack,
  tokens, bosses, cover. Use for zombies, guards, bots, hordes, drones; there are no FSMs or trees.
---

# Game AI

An agent decides with a **mind**: an enum of actions, one procedure per action and a `think`
that proposes actions with scores; the highest wins. No state machines, trees or planners.
Plugin `behavior` (brings `navigation`, `physics`) in `project.mirai`; import
`plugins:behavior/runtime`, `plugins:navigation/runtime` and `mirai:std/ai`.

## Map

- A mind: its `think` and its actions, which the engine runs; patrols: [mind.md](ai/mind.md).
- Smart objects (ammo, cover, turrets), fences the game crosses, place queries:
  [smart-objects.md](ai/smart-objects.md).
- Animation an agent asks for: [animation](animation.md); over the network:
  [networking](networking.md).

## What an enemy is

Components on one entity: `core.Transform`, a physics `Character` with a capsule collider and a
`Walk` (or `Fly`, `Swim`), `nav.Nav_Agent`, `behavior.Perceiver`, `behavior.Perceivable` (its
team), `behavior.Mind_Agent{mind=behavior.mind_name("zombie")}` and an `anim.Animation` to be seen.
The agent's navigation class is chosen from its capsule; with none that fits, the problem
`navigation.agent_class` says what size is missing.

- A crowd walker is a `nav.Nav_Agent` with a `Walk` and no `Character`: navigation moves it on the
  navmesh around players and agents, across links, and writes its `core.Motion`, which motion
  matching animates. It walks only, without collision: a `Character` makes it push and be pushed.
- The navmesh builds itself from the world's static collision (a `Nav_Bounds` limits it). A mover
  that blocks ways is a `Nav_Obstacle`, a costlier or forbidden zone a `Nav_Area`: each a `Box` or
  `Sphere` `Volume` on its entity ([regions](world/regions.md)). Jumps, ladders, doors: `Nav_Link`s.
- Perception: `Perceiver.notices` is a `Teams` mask; the subject has a `Perceivable` with a team
  and a collider, so the sight ray reaches it. Sight is a cone along the body's -Z.

## Recipes

- **Decide.** `think` reads and proposes: `ai.propose(t, .Chase, 0.5)`. A score of 0 or less does
  not propose. The running action wins over a rival unless the rival scores more than it plus
  `keep` (or its `ai.commit`). Patrol: low score always on; chase: higher if it remembers someone
  (`ai.memory_best(&perception.memory, here)`); attack: highest if close.
- **Act.** Each action procedure gets `Enter`, `Update`, `Exit` in `a.phase`. Walk with
  `behavior.move_act(a, goal)`, patrol with `behavior.patrol_act(a)`, chase with
  `behavior.chase_act(a, target, distance)` (it follows a new target when it changes), wait with
  `ai.after(a, seconds)`, sequence with `ai.next_stage(a)`, `ai.stage(a)`, `ai.steps(a, .A, .B)`.
  `a.memory` is zeroed on `Enter`. Return `.Running`, `.Success` or `.Failure`.
- **Events** (damage, stun): a field of your component, written by whoever causes it; `think`
  proposes the reaction above the rest and the action clears the field on `Enter`.
- **Boss phases:** health is data that changes what `think` proposes; an attack calls
  `ai.commit(a, score)` on `Enter` so it finishes; stun and death propose above everything.
- **Cooldowns:** in `think`, `ai.mind_ready(t.mind, .Slam, t.tick, t.dt, 5)`.
- **Hordes:** the attack takes `ai.token_take(a, u64(target), N)` and `think` proposes it only if
  `ai.reserve_free(t, target, N)`; the rest circle. Tokens release on `Exit`.
- **Hearing:** `noise(noises, {position, loudness, maker})` reaches a `Perceiver` within `loudness`
  times its `hearing` m that notices the maker's team (else `team`; none: all). `listener`: only
  it, anywhere (a hit). `age` (ticks) dates a report: never over a fresher one.
- **Use the world:** `think` proposes going to an open use a smart object offers; the action does
  the trip ([smart-objects.md](ai/smart-objects.md)). A need an object meets (ammo, health) is it.
- **Move requests:** `nav.nav_move_to`, `nav_follow`, `nav_stop`, `nav_look_at`, `nav_look_along`
  on `Nav_Requests`; then `Arrived`, `Arrived_Partial` (end of an incomplete route) or `Failed`.
- **Show it:** an action with `requests:^anim.Animation_Requests` calls `anim.look` and
  `anim.play(requests,behavior.agent(a),"Bite")`; clients play what the server played, as far in.

## Pitfalls that fail silently

- A `Mind_Agent` name that no `@(mind)` declares does nothing; `engine.diagnostics` lists the
  problem `behavior.mind`. A missing action, a wrong signature or a name too long fail the build
  with what to write.
- `Exit` must release what `Enter` requested. The `behavior` acts stop the agent on abort;
  an action that calls `nav.nav_move_to` itself must `nav_stop` when `a.cause == .Aborted`.
- `think` only reads and proposes; state changes go in the actions.
- `behavior.PERCEIVER_DEFAULT` notices every team, its own included; set `notices`.
- Agents that appear while playing: [at spawn points](core/prefabs.md#at-spawn-points).
- The navmesh builds while agents, a `Nav_*` component or a bake ask for it: an early `Nav_Path`
  is `Waiting`. `Failed`: `engine.diagnostics` (`navigation.off_mesh`: start on walkable ground).
- Why an agent chose in Play: `behavior.inspect`/`history`, `behavior.perception`, `nav.agent`.
