# Breakable bodies: current behavior

The solver (`breakable*.odin` in `plugins/physics/runtime/sim`) implements breakable bodies: convex
pieces and the bonds that hold them. A breakable, its pieces and its bonds are
pools of the `World`, and each piece is a shape of a body, with a hull of its own and the label of
its slot. Other plugins reach them through the facade of the integration (`physics.breakable_*`,
`plugins/physics/runtime/breakables.odin`), which has the names and the rules of the solver; the
[`destruct` plugin](engine-destruct.md) connects them with entities, materials, requests, queries
and networking. There is no load, bending or structural stress solver.

## With the world

- The pools are made with the first breakable, with `World_Desc.breakable_capacity`,
  `piece_capacity` and `bond_capacity`: a world that breaks nothing holds none. They are state:
  `world_state_copy` and `world_hash` take them with the bodies, and a kept world holds what its
  source uses of them. An operation on a breakable stamps the slots of all its pieces and bonds.
- `world_step` ends with the breakables: it reads the hits of the step (`world_events(w).hit`,
  from shapes with `hits`), sorts them by breakable (a counting sort into `Break_Scratch`), applies
  the hits of each breakable together (one crack and one regroup per breakable per step), removes
  expired debris and lists what it did in `world_events(w).breaks`. A break happens in the step of
  its hit.
- A break may end a shape or a body that an event of the same step names: the contact and overlap
  events carry the user data their bodies and shapes had when they were raised (`Event_Users`).
- Piece shapes are created and destroyed without recomputing mass; at the end of each change
  `body_mass_update` recomputes it once per body, keeping the velocity of the material.
- A piece slot rebuilds its hull under the same handle (`hull_rebuild`) so that repeating a cut
  after a restore gives the same state. The hull and the origin of each slot are geometry, outside
  the snapshot: a restore keeps them, and `world_state_copy` takes them from its source, whose
  hulls the destination already holds.

## Construction

`breakable_create(w,desc)` is a transaction that allocates and returns a handle and a
`Breakable_Error`. It accepts a closed mesh and Voronoi sites, or a `^geom.Fracture` with
geometry and graph already prepared; the
[.fracture asset](../../mirai-assets/references/kinds.md#fracture) stores pieces, connections,
anchors and per-bond strengths before loading a scene. The fields of `Breakable_Desc` are commented
in `breakable.odin`:

- Density, friction, restitution, gravity and filter are kept by the detached bodies;
  `breakable_set_filter` changes the filter of all pieces without rebuilding them.
- A positive `bond_strength` replaces the general one in its bond.
  `impact_damage=false` keeps collisions and explicit damage.
- `anchors` (local boxes) and `piece_anchors` (a mark per piece) add up. Without anchors the initial
  body is dynamic; with anchors, static, or kinematic with `kinematic`, which keeps the anchored
  groups and detaches the others as dynamic.
- `breakable_piece_convex` checks each closed piece against its full convex hull. The absolute
  mesh volume must agree with the hull volume to within 1% of the latter. A piece with no volume
  or a larger discrepancy rejects the source with `Invalid_Mesh`. Split hollow or concave solids
  into convex pieces before use.
- `breakable_piece_hull` builds the bounded collision hull with at most `PIECE_HULL_VERTICES`
  (32) vertices in temporary storage. The visual cut uses the same builder.
- `user_data` is the authoring identity of the breakable; each body has its own, modifiable.

Topology:

- Each piece occupies a slot, a hull and a shape. Every
  body of a breakable shares the breakable's frame (piece shapes have identity local transforms).
- Bonds come from shared Voronoi faces or from an explicit graph, even with separated pieces.
- A failure leaves no live bodies, shapes, pieces or bonds.
- A removed piece (the original of a cut, an expired debris, a removed group) keeps its slot, its
  hull and its place in the list until the breakable is destroyed: the state without geometry
  and the network events name pieces by that place and redo a half by cutting its mother.
- `breakable_destroy` removes all bodies; `breakable_find(w,user_data)` is useful for cleaning
  up when the component has already disappeared.

## Damage and fields

- Strain is a speed (m/s), so it does not depend on mass: a bond breaks when the strain it took
  reaches its `strength` (m/s, default 8; `bond_strength` per bond). A cup and a block of as many
  pieces break alike when they fall from the same height.
- `break_apply(w,event)` is the one door for what is asked of a breakable: a `Damage` strains and
  launches what comes off with its impulse, a `Weaken` adds strain without breaking, on every body
  (`piece=-1`) or on the body of one piece. Strain and impulse are independent.
  `break_impacts(w,events)` applies the `Impact`s of one step of one breakable together, as the
  step did: what replays them uses it, so the crack and the regroup are the same.
- The `Break_Region` of a `Damage` or `Weaken` is a sphere or an oriented box that weighs as a
  [`Volume`](../../mirai-gameplay/references/libraries.md#volume) does: 1 inside, rising from the
  border over `blend` meters. It is in the event so that another end repeats it; damage evaluates
  it at the centers of the bonds. An `Impact` has no region: it strains the unbroken bonds of the
  piece it hit. A body that touches several pieces raises a hit on each.
- `breakables_strain` gives a region to every breakable a `Query_Filter` meets, body by body except
  debris and `ignore_body`, and lists the event of each body it reached with those of the step.
  The integration applies there what `physics.strain_area` asked, once the step of the tick ran.
- Each bond accumulates strain, saturating at the largest f32.
- A crack runs along the bond graph: the strain a bond that breaks holds beyond its strength, times
  `brittleness` (0 to 1, default 0.25), goes to the unbroken bonds of its two pieces by their area,
  in waves until none breaks. The waves walk an adjacency of the pieces (CSR in `Break_Scratch`,
  built per change, not state), not every bond. It is a function of the events and the state, so a
  replay cracks alike: `brittleness` is authored on both ends and nothing more travels.
- With `impact_damage`, a hit whose fastest point approached faster than `min_impact_speed` (m/s,
  default 4) strains the bonds of the piece it hit by the speed change its impulse gives that
  piece, times `(approach-min_impact_speed)/approach`. A resting load does not break by its
  weight; debris receives no damage.
- After breaking, the connected groups are traversed per body:
  - In anchored bodies the groups with anchors remain; without anchors, the one with the greatest
    volume. The others receive dynamic bodies with inherited pose, velocity and surface.
  - The explicit impulse is distributed by volume and spatial weight among what is detached. A
    contact impact gives it to the group of the piece it hit, and only when detaching from static:
    the solver already hit the dynamic.
  - If bodies are missing, it keeps the broken bonds and retries detaching in a later event.
  - A body that comes off takes light damping and a more permissive sleep threshold, so rubble
    settles and sleeps.

## Removal

- A body that comes off with less than `DEBRIS_SHARE` (5%) of the volume of its breakable is
  debris. Debris collides only with statics and with what both block: it does not push characters
  or dynamics, does not overlap with anything and emits no contacts, sleep or waking. Queries omit
  it except with `Query_Filter.debris`. It expires after `debris_ticks` (zero: never), local to
  each world. Other bodies that come off never expire.
- Expiry emits `Remove` with a representative piece and is replayed in another world.
- The state for late join keeps the remaining ticks of life and distinguishes unlimited life.
- A `Remove` event asked of `break_apply` removes only the detached body of its piece; the
  initial group, removed pieces and stale handles are refused.
- `breakable_body_remaining_ticks` gives the ticks until the first expiration of the pieces of a
  body and `expires`: zero with `expires=true` is a reached date; `expires=false`, no date.

## Cut

- A `Slice` event cuts by the plane through its point, whose normal is its vector. It builds the
  halves with the reserved scratch of the cuts; only the hulls of the halves allocate, and not even
  they when their slots hold hulls of the same size, as a rollback, a replay or a repeated cut
  finds them.
  - A crossed piece receives two hulls and leaves its original `Gone`; the sides regroup without
    impulse. Bonds between sides break and the others pass to the corresponding half.
  - It needs two slots and two hulls per cut piece; if they are not enough, it does not cut.
  - A half without volume keeps the whole piece on the side of its center. Anchor boxes are
    evaluated on the new hulls.
- Physics and the visual cache slice the bounded hull by the same plane and bound both resulting
  halves again. The visual cache maps surface attributes onto the retained corners and uses the
  interior material for cut faces.
- Halves inherit group and expiration date; the one retained in an already detached body keeps its
  remaining life, and those that detach to a new body take the policy of that group. A cut by itself
  does not remove live volume or expire the retained group.

## Reading and replay

`breakable_pieces` and the other reads return the total and write up
to the capacity of `out`. Pieces include the removed ones and the originals of a cut, in order:
original fracture and then halves, front first. `id` is a local slot; the ordinal in the list and
`group` (zero for the initial body, and the revision that created each detached group) coincide
between worlds that applied the same events. Positions and planes of `Piece_Info` are in the local
frame of the body.

- `breakable_check` summarizes group and flags of pieces and breakage of bonds, without poses,
  strain or cosmetic expiration.
- `breakable_shortfall` says, since the last step began, the events that did not fit and the
  capacities that denied a breakage, cut or state application.
- `breakable_lost_events` counts applied break events omitted from the solver log over the
  lifetime of this handle. The counter travels in snapshots. A change requires a full base,
  even if only strain changed and `breakable_check` stayed the same.
- `breakable_of(w,body)` gives the breakable a body is of and one of its pieces on it.

Events:

- A `Break_Event` with `piece=-1` reaches the whole breakable; `break_apply` returns it with its
  tick, and repeats it in an equivalent world. `world_events(w).breaks` gathers the impacts and
  removals of the last step and the regions of `breakables_strain` since.
- The hits and the break events of a step share `event_capacity`. A break event that does not fit
  was applied and is not listed: it counts in `breakable_shortfall` and in `Stats`. A hit that does
  not fit does no damage and counts with the events of the solver.

State without geometry (`breakable_state_size/write/apply`):

- The packed BRK v2 format uses a 20-byte header, 16 bytes per piece, 20 per cut and 20 per
  bond. The front and back share one parent and plane. A bond carries the broken bit in the
  first ordinal and inherits its center from the original endpoints. Strain remains full f32.
  A 64-piece, 180-bond source takes 4,644 bytes before cuts. Size the buffer with
  `breakable_state_size`, including for states above 8 KiB. A short write returns zero.
  Apply requires the exact byte count and rejects other versions.
- It includes cuts, group, flags and remaining life of each piece, and area, strain and strength
  of bonds. Debris is written as removed, since it is of each
  world, unless `debris` asks for it, as a recording of the same world does.
- The receiver creates the same source. Applying the state
  works in place, broken or not: the cuts both share stay, the others are undone and the missing
  ones repeated; the body of a group both have stays with its pose and velocity, bodies of groups
  the state lacks go, and a new group starts in the frame of the breakable at rest. The writer
  supplies the poses afterwards. Only repeating a cut allocates, and not when the hull slots it
  builds over hold hulls of the same size, as going back and forth through a cut finds them.
- `breakable_state_version` changes with every change of what it writes except passing time
  (strain, breakage, cut, removal, expiry, an applied state): a recording writes the state again
  only when it changes.
- Apply checks piece, bond, body, shape and hull room before changing the destination. A pool
  refusal returns false with the optional `capacity` output set and leaves the breakable intact.
  A geometry or allocation failure during cut reconstruction still requires destroying it.

Poses and playback (`breakable_poses/poses_apply/poses_blend`):

- `Breakable_Pose` is the pose, velocities and `remaining` steps of one body, named by its
  `group`. `breakable_poses` lists every body, the one it was created as first.
- `breakable_poses_apply` places each body by group (a static one stays) and sets the remaining
  life of debris (`max` leaves it as it is); a body without a pose stays as it is.
  Hand-made poses start from `breakable_poses`: a zero `remaining` expires the group at once.
- `hold` keeps it held until a call without it: each body that is not static, and those it makes
  meanwhile, takes one `body_hold` (kinematic at rest), takes no hits and does not expire, so the
  next poses move them. Let go, each has its own type again with the velocities of the poses,
  unless another hold (a section, a manipulation) still keeps it kinematic. The hold travels in
  copies of the state.
- `breakable_poses_blend` gives the poses between two lists at `t` by group (slerp, `remaining`
  interpolated): a recording kept at a lower rate plays back at every step.
- A playback of a recording applies each state where it changed and the poses of every step,
  held, and lets go with the last poses. Going back and forth through a cut allocates nothing once
  each cut was made.

Copy and memory:

- Hulls are geometry of the world, not state: a snapshot is valid while the slot is not reused with
  other geometry.
- Construction and the hulls of a new cut allocate. Damage, fields, regrouping, removal, poses,
  cuts over hull slots of the same size and applying a state use the reserved scratch
  (`Break_Scratch`: links, marks, batches, slicer and hull buffers).
- The [portable cache](../../mirai-plugins/references/physics-cache.md) stores geometry and poses,
  allows reverse playback without resimulating and does not depend on those slots.

## Known limits

- A long-lived breakable runs out of slots or hulls (removed pieces keep theirs): the cut or
  breakage that does not fit does not happen and `breakable_shortfall` reports it.
- The areas and centers moved by a cut are approximate.
- Scaling a `.fracture` unevenly multiplies the areas by the largest product of two axes
  (bonds do not store a normal); negative scales are taken in absolute value.
- Pieces can get jammed between immobile neighbors.
- A request to several bodies distributes the complete impulse within each one.
- No load transfer, plastic deformation, cloth, soft volume or stress-based fracture; fields do
  not provide them.
