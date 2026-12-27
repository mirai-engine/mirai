# Plugin `destruct`

Joins the [breakables of the solver](destruction.md) with entities, through the public part of
`physics`. Digging terrain is
[another thing](../../mirai-world/references/terrain.md#what-digging-leaves).

An entity with `Mesh_Renderer` and `Destructible` breaks by a
[.fracture](../../mirai-assets/references/kinds.md#fracture) or by a Voronoi made in a job. Once
ready, its pieces replace its `Collider` and the entity stands for the body that stays. Without
`Rigid_Body` it is dynamic; with a static or kinematic one, its anchored part is alike.

## Components

- `Destructible`: source, `anchored`, damage in m/s, `collapse` ([weight](destruction.md#weight)),
  life of the debris and `interior` material.
- `Destructible_Group`: an entity without mesh for each body that came off, at its center of mass.
  It stays and replicates: count them in `Physics_Settings` (`bodies`, `contacts`) and in
  `Net_Settings.max_objects`, 1,024 by default. [Debris](destruction.md#removal) has none: what the
  game moves or stacks is a prop of its own, not a small piece.

## Configuration and setup

- The load makes the mesh of every piece in its job and publishes them when it is adopted, once for
  all the destructibles of a source and scale. A break makes no mesh. A `Slice` makes its halves.
  The structure for rays of a piece waits until it is shown. The renderer drops the meshes of a cut
  nobody used for `CUT_KEEP_SECONDS`; using it again makes them at the break.
- Changing the source, the body, the surface or the scale builds it again intact; the filter changes
  in place.
- A `.fracture` made for another mesh is refused.
- Capacities are of `Physics_Settings`. Those at zero count the pieces and bonds of each
  `.fracture`, or those `Destructible.pieces` may be cut into (`destruct_demand`). What failed
  (`destruct.*`) is not tried again until an input changes.

## Requests and movement

`^Destruct_Requests` takes `damage`, `weaken`, `slice` and `remove` (only for a group).
`Strain_Field` on a box or sphere weakens what is inside.

- What is asked to damage or weaken one destructible in a tick applies at once, in its order.
- Asked of the root, it reaches every body; of a group, only that one. What arrives before it is
  ready waits. A client ignores requests.
- Root and groups move like any body (`Body_Requests`, joints, manipulation). Never write their
  `Transform`.
- To record and play back, `state_write` when `state_version` changes and `poses` each tick; then
  `state_replay` and `poses_replay(...,hold=true)`, ending without `hold`
  ([playback](destruction.md#reading-and-replay)).

## Reflection, queries and events

- Intact, it draws its mesh; broken, one instance per piece. The `Material_Values` of the entity
  tint every piece, and those of a group its own. Debris fades at the end of its life.
- `Destruct_Events.applied` has every fracture with its entity: read it to count hits. `fractured`
  is the strongest of the tick. A rollback publishes them again, so sound and effects go through a
  queue that knows it.
- `pieces` and `groups` take a `Destruct_View`
  ([parameter group](../../mirai-core/references/generator.md#parameter-groups)) and return the
  total, also with an empty buffer. `piece_geometry` copies the drawn mesh of a piece.
- Only debris expires; what came off stays until the game calls `remove`.
- `resync_version` changes when events were lost: whoever mirrors it must send a full state.
- Running out of room is a [problem](../../mirai-core/references/core.md#problems)
  (`destruct.capacity`) and leaves the bodies as they were.

## Network

`destruct` only asks whether this end is a client. The bridge `destruct_multiplayer` does the rest
([multiplayer](../../mirai-networking/references/multiplayer.md)):

- The server decides damage and removal. The root needs a stable `core.Id` and the same source on
  both ends.
- Fractures travel in an
  [operation journal](../../mirai-networking/references/multiplayer.md#operation-journal), in the
  frame of the body, with their tick and batch. Those applied at once replay at once.
- Whoever arrives, or lost events, gets the state without geometry with its strain, and applies it
  in place, keeping the groups both have.
- Groups derive their `Id` from that of the root, so both ends make the same one, and replicate as
  bodies. Debris is of each end.
- Test: `mirai test plugins/destruct_multiplayer/runtime fracture_test.odin --no-gpu`.
