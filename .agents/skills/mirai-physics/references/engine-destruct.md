# Plugin `destruct`

`destruct` (`plugins:destruct/runtime`) depends only on `physics`'s public integration
([physics](engine.md)) and connects [solver breakables](destruction.md) with entities, materials,
requests, queries and networking (`destruct_multiplayer`, [network](#network)). Fields and
defaults: `components.odin` (`destructible()`).

An entity with `Mesh_Renderer` and `Destructible` uses a
[.fracture source](../../mirai-assets/references/kinds.md#fracture) or async Voronoi generation.
Once prepared, its piece shapes replace the entity's `Collider` and the entity becomes a proxy of
the breakable's retained body:

- Missing `Collider` defaults to `COLLIDER_DEFAULT` surface/filter; missing `Rigid_Body` defaults
  to dynamic (static/kinematic `Rigid_Body` makes the anchored body kinematic and uses only its
  `gravity_scale`). Detached groups have no `Collider` of their own.
- Terrain digging is separate (`terrain.Terrain_Digs` + `terrain.Terrain_Debris`,
  [what can be dug](../../mirai-world/references/terrain.md#what-digging-leaves)).

## Components

- `Destructible`: `.fracture` source or Voronoi (`pieces`, `seed`, `pattern`), `anchored`, damage
  tuning in m/s ([damage](destruction.md#damage-and-fields)), `debris_lifetime`, `interior`
  material.
- `Destructible_State`: runtime handle/revision state.
- `Destructible_Group`: meshless entity for each detached non-debris body (`owner`, `group`),
  placed at the group's center of mass via `physics.proxy_set` (group 0 is the root; debris has no
  entity).

## Configuration and setup

- Only changed inputs reconcile (`core.changes` on `Destructible`, `Rigid_Body`, `Collider`,
  `Mesh_Renderer`). Edits to `Destructible`, `Rigid_Body`, collider surface, mesh or scale rebuild
  intact; collider filter edits re-filter pieces in place. Passive clients disable `impact_damage`.
- `.fracture` supplies geometry/anchors/bonds (mismatching `source_mesh` is rejected); piece meshes
  take `render.slot_material` from `Mesh_Renderer`/`Material_Slots` plus `interior`. Voronoi builds
  in a background job keyed by mesh/shape/params/scale/slot (`waiting` while pending).
- Each piece must be a closed convex solid. The builder returns `Invalid` for unsupported
  concavity and `fracture_check` rejects it. Voronoi and authored sources use the same
  [volume check](destruction.md#construction) before creation. Voronoi splits concave cells
  along reflex faces and bonds the results. For `Invalid_Mesh`, author closed convex pieces.
- `destruct_step` (`fixed`, after `physics_step`) creates breakables/proxies/group entities,
  records body poses for interpolation, and emits `Destruct_Events.grouped`. Capacities come from
  `Physics_Settings` (`breakables`, `pieces`, `bonds`, `events`); failures report `destruct.*`
  [problems](../../mirai-core/references/core.md#problems) (`destruct.events`, `destruct.capacity`)
  and do not retry until inputs change.
- `Destruct_Cache` (`life="world_host"`, released in `destruct_release`) caches prepared cuts,
  per-piece visual meshes (`visual_of[piece.id]`) and `Entry.bodies` (no table scans); epoch
  changes remirror bodies from solver state while keeping prepared cuts and visuals, reusing
  restored group entities.

## Requests and movement

`Destruct_Requests` accepts `damage`, `weaken`, `slice`, and `remove` (for `Destructible_Group`
entities only; emits `Remove`). `Strain_Field` on a box/sphere
[`Volume`](../../mirai-gameplay/references/libraries.md#volume) runs `strain_fields_step` each tick
via `physics.strain_area` (clients skip; other volume shapes report `destruct.strain_field`).

- Requests targeting the root affect all non-debris bodies (one per-body event for networking);
  group targets affect only that body; requests arriving before setup completes queue until ready
  (discarded on failure/removal; passive clients ignore requests).
- **Recording and playback:** record `state_write(view, e, out, debris=true)` when `state_version`
  changes and `poses(view, e, out)` per tick; replay via `state_replay` + `poses_replay(...,
  hold=true)` (`poses_blend` between samples) and a final unheld `poses_replay`
  ([solver playback](destruction.md#reading-and-replay); non-finite poses ->
  `destruct.replay_poses`). Groups kept across states keep entity/`Id`/proxy; intact drops groups.
- **Proxies:** root and groups act as normal physics proxies (`body_of`, `owner`, `Body_Requests`,
  manipulation, joints, `move_kinematic` on kinematic roots). Never write their `Transform`.

## Reflection, queries and events

- A different physical revision, or an applied state, redoes the reflection from the pieces of the
  breakable (`mirror`). Intact, the original mesh is drawn; broken, `Drawn_Elsewhere` hides it and
  the render step `destruct_draw` (before `render_sync`) adds one `render.Instance_Desc` per piece
  to `host.Frame_Extras`, at the pose of its body between the last two ticks, with the material
  slots and shadows of the destructible. The `Material_Values` of the destructible tint and fade
  every piece, those of a group entity its own pieces; debris fades out over the last
  `DEBRIS_FADE_SECONDS` of its lifetime. Picking names the group entity, or the destructible.
- A cut slices the full visual mesh once and caches both halves (`Visual.halves`). Later cuts
  use these halves with their original surface detail and the interior material on caps.
- Queries (`pieces`, `groups`) receive `destruct.Destruct_View`, a
  [parameter group](../../mirai-core/references/generator.md#parameter-groups) with the physics
  state, the tables of states and groups and the cache; they return the total and write up to the
  capacity given (an empty `out` measures). `Group_Info.center` is the world center of mass of a
  body, debris included (`entity` NONE).
- `Group_Info.remaining_ticks` reads the physical removal date
  ([removal](destruction.md#removal)); a reached date stays so on a passive client until `Remove`
  arrives.
- Only debris expires (`debris_lifetime`, fading as above); a body that came off stays until the
  game calls `remove`. Group zero never takes part.
- `piece_geometry` copies, in a transaction, the visual geometry of a piece in the frame of the body
  (world vertex = `body.position + rotate(body.rotation,vertex)` with the pose of the body,
  `physics.body_pose`). It feeds the
  [portable cache](../../mirai-plugins/references/physics-cache.md); it does not export a solver
  snapshot.
- `Destruct_Events.fractured` publishes, after `destruct_step`, the strongest operation that
  detached pieces. A rollback publishes it again: a reaction that leaves the `World` (a sound) goes
  through a sink that respects `core.Time.resimulating`.
- `Destruct_Events.applied` lists each fracture applied in the tick with its entity: it is what a
  game that counts hits reads, without crossing `Destructible` with `Destructible_Group`.
- `resync_version(physics,state)` combines the solver's cumulative event loss with
  `Destructible_State.lost_applied` for failed log appends. Compare it per handle after
  `destruct_step` even when no event arrived. On change, queue the full BRK v2 state including
  bond strain before advancing the reader's counter. This is a signal for the bridge. It does
  not send a base by itself.
- A replay that runs out of pool capacity reports `destruct.capacity`. A client retries the
  state on the next tick. Existing bodies, group entities and proxies remain in place.

## Network

`destruct` does not know the network: it reads the role of `core.Network` (a client is passive),
publishes in `Destruct_Events.applied` each fracture it applied and accepts repeating fractures and
states received through its requests. The `destruct_multiplayer` bridge (`fracture.odin`), active
with `destruct`, `multiplayer` and `physics`, carries them from one end to the other; the
[multiplayer contract](../../mirai-networking/references/multiplayer.md) defines authority and body
rollback.

- The server decides damage and removal. The root needs a stable `core.Id` and both ends the same
  fracture source. For a replicated transient prefab, the server assigns the root an ID before
  the first publish, including a final pass before `net_tick_tail` for late spawns. The client
  applies the ID on creation and on later pose updates.
- Fractures are an
  [operation journal](../../mirai-networking/references/multiplayer.md#operation-journal) keyed by
  the root's `Id`: each event of `Destruct_Events.applied` is an operation in the local frame of its
  body with the tick it was applied at (`Fracture_Record.tick`), the last of a root in a tick with
  its `physics.breakable_check`. The impacts of one tick of a destructible replay together
  (`physics.break_impacts`), as the step that recorded them applied them, and its one part is the
  state without geometry (`physics.breakable_state_write`), including bond strain. Every late
  fracture asks to go back to its tick.
- Group entities derive their `Id` from the root ID and `group`. Both ends use the same value
  even if the replica arrived first. If the root has `Replicate`, the bridge gives each group of
  `Destruct_Events.grouped` its `Replicate` and the server publishes it as an authoritative body
  with inherited audience and priority; the client marks it with
  `multiplayer.predict_kept(&spawns, e)` and the network binds it to its replica at the end of the
  tick, while destruct keeps it. Debris is local.
- The journal lives in `Destruct_Net`, one per world like the session.
- A change to `destruct.resync_version` queues a full base for each connected peer. The server
  also offers the state of damaged or strained roots to each connection that enters its world
  (`Entered`: on arrival and after each scene change, a loaded save between them). A broken client
  takes it in place in the tick it arrives, keeping the groups both have.
- Only debris expires by itself, locally on each end; the server's `Remove` removes a group.
- `destruct_net_receive` hands what arrived to the journal; `destruct_net_follow` (on the client)
  replays what the journal hands; `destruct_net_send` (after `destruct_step`) publishes what was
  applied and serves the states.
- Topology and remaining life travel in the state; poses and velocities, as bodies. The
  `.physics_cache` format is independent of this replication.
- Focal tests: `mirai test plugins/destruct_multiplayer/runtime fracture_test.odin --no-gpu`.
