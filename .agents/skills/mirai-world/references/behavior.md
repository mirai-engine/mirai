# Plugin `behavior`

Minds, perception, smart objects, places and influence over the world, on the server. The algorithms
are in [std/ai](../../mirai-std/references/ai.md#decisions-minds-mindodin). Guides:
[ai](../../../../docs/game/ai.md), [mind](../../../../docs/game/ai/mind.md),
[decisions](../../../../docs/game/ai/decisions.md) and
[smart objects](../../../../docs/game/ai/smart-objects.md).

## Minds

- A mind is an enum, a table of actions and a function that proposes. One `@(step="fixed",server)`
  with a [parameter group](../../mirai-core/references/generator.md#parameter-groups) whose first
  field is `world:behavior.Mind_World` calls `behavior.minds_run`. The function reads and proposes;
  the actions write.
- A scene only authors `Mind_Agent.mind`. Changing it lets the previous mind leave its action and
  free what it reserved. An unknown name is `behavior.mind`.
- The memory of an action is `ai.act_memory`; an entity it remembers goes through `act_entity_set`,
  or it would not survive a save.
- **Cadence:** agents think less the farther they are from
  [simulation sources](../../mirai-gameplay/references/libraries.md#sources-and-residency), never
  from the view; actions run every tick. `Mind_Wakes`, perception and navigation events make it
  think now.
- Clients see the animation replicated, not the decision
  ([actions](../../mirai-animation/references/animation-actions.md#requests-and-lifecycle)).

## Enemies with minds

`demo/game/ai_arena.odin` has them running
([arenas](../../mirai-gameplay/references/demo.md#ai-arenas)):

- Wander, patrol, chase and attack: `wander_act`, `patrol_act`, `chase_act` over `perception_best`,
  and `ai.after`.
- Hordes: `ai.token_take` to attack; the rest surround until there is room.
- Bosses: health changes the scores, `ai.commit` protects an attack and `ai.steps` chains a combo.
- Cover, ammunition and doors: a query of `Offers`, `offer_act` and `cross_act`.

## Smart objects

- A `Smart_Object` offers uses at places, with room, cooldown, teams and required abilities.
  `offer_act` reserves the nearest that is free, goes there and lets go at the end; `smart_used`
  consumes it. A user of higher priority takes the place of another, whose action fails.
- On a `Nav_Link` the capacity is that of the link, not of the offer.

## Influence maps

Made from the first place query that measures `Influence` or `Cover` (`Place_Pending.maps`, which
rolls back), over the bounds of the navigation, in steps of `INFLUENCE_LEAST` cells up to
`INFLUENCE_MOST` a side. `Behavior_Settings.influence_maps` `On` makes them for a game that only
calls `influence_at` or `cover_at`, and `Off` never. They spread teams and measure cover a part each
tick, and roll back with the world. Without physics cover is unknown.

A pass over a map of zeros with nothing stamped is skipped, so with no `Perceivable` the spread
costs nothing once the map fades. With sources, a pass of 128x128 cells and 4 teams (65,536 cells)
costs 5.5 ms in a dev build and 1.4 ms in release; idle, it took 1.07 ms a tick in the fluid gallery
before the skip.

## Perception

`Perceiver` sees and hears `Perceivable`s and remembers them for a while. A budget of rays per tick
is shared in turns, so many observers see later, never at the cost of the tick. Sight has hysteresis
at its edges. Memory starts empty after a load.

`Perceiver.eyes` and `Perceivable.point` at 0 follow the body (`sight_height`): the height of its
`Character_State`, so a crouched one hides, else its collider, else a person of 1.8 m. They never
read the pose of a rig, which its level of detail may leave out.

A `Noise` with a `listener` reaches only that entity, at any distance. Other noises reach observers
within `loudness * hearing` in three dimensions. Both kinds respect team masks and enter each
observer’s memory in emission order.

## Places

- `place_query` scores positions, entities or offers by distance, angle, visibility, path, influence
  and cover. One test that fails discards the candidate.
- Queries share a budget per tick. Only the last one of each agent counts.
- `Waiting` means that the navmesh there is being made: ask again, it is not an empty result.

## Game steps

Read `perceived` and `perception_best`; keep the number a request gives to find its `Place_Result`.
`Behavior_Settings.sight_layers` at zero is every solid layer.

## API

`mirai rpc describe behavior`. `behavior.inspect` with `explain` watches one agent from its next
decision: call it again to read why each option won or lost. `behavior.perception` with `subject`
says why it is not seen, and `behavior.history` goes back in time. An entity spawned in Play needs a
`core.Id` to be named.
