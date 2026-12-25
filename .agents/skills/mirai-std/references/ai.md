# std/ai

Package `ai` (`import "mirai:std/ai"`), on `std/base` and `std/math`. Contexts of fixed capacity
that do not allocate afterwards; the state of an agent is plain data for snapshots. One tool per
job: one A*, one navmesh, one avoidance, one way to decide. Each file documents its procedures.

## A* search (`search.odin`)

`Search` runs whole or in slices of a budget, over dense or sparse keys. A consistent heuristic
gives the best path and 0 is Dijkstra. `Open_Full` and `Output_Full` mean that a capacity fell
short, not that there is no path.

## Navigation

`+Y` up. A mesh of tiles that are added and removed whole; references carry a generation, so those
of a replaced tile expire. Integration: [navigation](../../mirai-world/references/navigation.md).

### Queries (`nav_query.odin`)

- `Nav_Filter` with everything at zero crosses no links: say what the agent `can` do.
- A path that does not arrive is `partial`. One start to many ends is `nav_costs`; many agents to
  one goal, a single search from it (`nav_toward_*`).
- `Nav_Corridor` follows the path and is straightened once. `cut` says that it did not fit whole.

### Volume (`nav_volume*.odin`)

An octree of free space for a body of one size, to fly and swim. `nav_space_link.odin` joins it with
the mesh, and one search crosses both.

### Coarse graph (`nav_coarse.odin`)

Routes between regions through their borders, over sections that are not loaded.

## Tile building (`nav_build*.odin`)

A rewrite of Recast and Detour in Odin ([license][notices]).

- The result depends only on its input. Heights are measured from `y = 0`, and triangles beyond the
  tile count up to `nav_build_margin`.
- A step compares the heights of the surfaces (`nav_level`) with the climb, never the voxels they
  round up to. Raise `NAV_BUILD_REVISION` when the same input gives another tile, so baked ones
  build again.
- A scratch per thread, reused. Keep the `Nav_Tile_Field` to change areas without voxelizing again.

## Avoidance between agents (`avoidance.odin`)

ORCA in 2D and 3D. Neighbors share the turn; one that `ignores` leaves it all to the others. Walls
come first. Apply the speed it returns and not only the direction, or the predictions of the
neighbors fail.

## Decisions: minds (`mind.odin`)

Each decision takes the highest proposal and a tie keeps the first. In the world:
[behavior](../../mirai-world/references/behavior.md).

- **Continuing:** the action under way scores with its `keep` or `commit`. One that nobody proposes
  any more ends, and the exit thinks again at once.
- **Memory** (`act_memory`) is a few plain words, zeroed on entering. It refuses entities, which
  would not survive a save.
- **Steps:** `steps` for fixed ones and `sequence_run` for a stored plan.
- **Reservations** are attack tokens and claims of objects. They are renewed each tick and free
  themselves on exit; a higher priority takes the lowest, unless it is in use.
- `mind_clear` drops the state without calling `Exit`.

### Instead of FSM, trees, HTN and GOAP

There are only scored minds
([recipes](../../mirai-world/references/behavior.md#enemies-with-minds)):

- **States and phases:** proposals with `keep`; health and components move the scores.
- **Sequence, selector, parallel, repeat:** `steps` or `sequence_run`, ordered scores, one `Update`,
  and proposing again.
- **Cooldown, blackboard, planning:** `mind_ready`, components of the game, steps chosen on
  entering.

## Influence maps (`influence.odin`)

Sources spread by slices and a read gives the last whole pass. Cover is by eight directions.

## Considerations (`consideration.odin`)

Curves from 0 to 1 that multiply, compensating how many there are. A zero vetoes.

## Perception and places (`perception.odin`, `places.odin`)

Memory of fixed size that forgets the least certain. Sight only checks cone and range: the caller
casts the ray. Places generates candidates and keeps the best.

[notices]: ../../../../THIRD_PARTY_NOTICES.md#adapted-code
