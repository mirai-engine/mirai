# Breakable bodies

A breakable of the solver (`sim/breakable*.odin`) is a set of convex pieces and the bonds that hold
them. Other plugins use it through `physics.breakable_*`; [`destruct`](engine-destruct.md) joins it
with entities, materials and the network. Nothing bends.

## With the world

- Its pools are made with the first breakable and are state, like the bodies.
- The step ends with them: it takes the hits of the step, cracks each breakable once, and regroups.
  A break happens in the step of its hit.
- Hulls are geometry, not state. A slot builds its hull again under the same handle, so repeating a
  cut after going back gives the same.

## Construction

`breakable_create` takes a closed mesh with Voronoi sites, or a prepared `geom.Fracture`
([.fracture](../../mirai-assets/references/kinds.md#fracture)). It makes everything or nothing.

- Each piece must be closed and convex: its volume may differ 1% from that of its hull, else
  `Invalid_Mesh`. Voronoi splits concave cells; authored pieces must come convex.
- The initial body has the `type` asked. A dynamic one with `anchors` is static.
- A removed piece keeps its slot until the breakable is destroyed: events and states name pieces by
  their place in the list.

## Damage and fields

- **Strain is a speed (m/s)**, so it does not depend on the mass: a cup and a block break alike when
  they fall from the same height. A bond breaks when the strain it took reaches its strength.
- `Damage` strains and launches what comes off, `Weaken` only strains. Their region weighs like a
  [`Volume`](../../mirai-gameplay/references/libraries.md#volume).
- **A crack** passes on what exceeds the strength, times `brittleness`, to the neighbor bonds. It is
  a function of events and state, so a replay cracks alike and nothing more travels. What exceeds it
  counts up to `BOND_PASSES` strengths a bond, so a hit far too strong breaks around where it lands.
- **Editing a `Destructible` in play** makes it again only when its pieces change: `fracture`,
  `pieces`, `seed`, `pattern`, `anchored`, or the mesh and scale. The other fields apply to the
  broken one as it is (`breakable_tune`), `debris_lifetime` to the debris it already has too.
- A hit strains when it comes faster than `min_impact_speed`. Debris takes no damage.
- Groups that keep an anchor stay; without anchors, the largest. The rest become dynamic bodies.
- **Events applied together go through a breakable once** (`break_strains`), however many events and
  bodies: the bonds once, one crack and one split. The hits of a step, each strained area and what
  is asked of a `Destructible` in a tick are one batch each. An event carries its `tick` and
  `batch`; a replay groups those of one pair, so both ends split alike.

## Weight

`collapse` (off by default) makes an anchored breakable carry its weight (`breakable_load.odin`).
The first step it weighs, each bond keeps what it carries: its share of the weight on its way to the
anchors, by area, and more the farther aside that weight stands. After a break the same sum runs
again, and a bond that carries over `LOAD_MARGIN` times that breaks (`Load`).

- What stands whole holds by itself, whatever its shape: both sums are the same one.
- A collapse runs in waves `LOAD_WAVE_TICKS` apart. Each breaks a bond at least, so they end. No
  break, no cost.
- The margin is for a building: it holds a lost corner and falls toward a side cut deep. A bond is
  taken to carry whole `LOAD_FLOOR` times its lighter piece at least, so a small hole brings nothing
  down.
- A step runs the waves due up to `LOAD_BONDS` bonds, the longest due first, and at least one. The
  rest stay due for the next step. It counts bonds, never time, so every run gives the same.
- What falls is one body until it lands. How far it breaks there is of `min_impact_speed` and
  `brittleness`: at 2 and 1 a tower shatters.
- Its weight is by `gravity_scale` and the gravity of its place; without any it runs no waves. The
  loads it keeps are for the gravity of that first step: one that turns later, or whose gravity
  does, is still measured against them.
- A `passive` breakable (that of a client) runs no waves: it applies those it is told, with the same
  sum. ARM and x86 can give pieces a volume a bit apart, which moved no bond in 160 trials. If it
  did, the check of the event asks for the whole state.

## Removal

What comes off with less than `DEBRIS_SHARE` of the volume is debris: it touches only statics, is
not seen by queries, sleeps sooner, and expires after `debris_ticks` (0: never), on each end by
itself. The debris of one break leaves over `DEBRIS_STAGGER_TICKS`, group by group.

The rest never expires: the game removes it. A breakable has at most `BREAKABLE_GROUPS` of those
groups at once: of what a break adds past them, the smallest is debris too. That count is of the
breakable alone, so both ends choose alike. The initial group cannot be removed.

## Cut

A `Slice` cuts by a plane. Each piece it crosses takes two new slots; if they are not enough, it
does not cut. Physics cuts the simplified hull, and the drawing the full mesh by the same plane.

## Reading and replay

- The place of a piece in the list and its `group` are the same in two worlds that applied the same
  events. `breakable_check` compares them, without poses or strain.
- **Events that did not fit** in the log were applied: `breakable_lost_events` counts them, and a
  change means that the other end needs the whole state, also if the check is equal.
- **State without geometry** (`breakable_state_write`, `_apply`) has cuts, groups, strain and life.
  The other end needs the same source. It applies in place, and refuses without touching anything
  when a pool has no room; only a failure while it repeats a cut leaves a breakable to destroy.
  `breakable_state_version` says when to write it again. Debris goes only if asked.
- **Playback:** apply each state where it changed and the poses of each step with `hold`, which
  keeps the bodies kinematic, and finish without it. Start hand-made poses from `breakable_poses`: a
  `remaining` of zero expires the group.
- To store it as a file, use the
  [portable cache](../../mirai-plugins/references/physics-cache.md).

## Known limits

- A breakable that lives long runs out of slots (`breakable_shortfall`).
- Pieces can jam between fixed neighbors.
- Scaling a `.fracture` unevenly overestimates the area of its bonds.
- An impulse over several bodies gives the whole of it to each one.
