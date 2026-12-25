# Physical character

A character of the solver (`sim/character.odin`) is a dynamic body with a capsule along its
[vertical](#the-vertical) that stands on walkable ground, climbs steps, pushes and is pushed. It
does not know how to walk, jump or fly: it executes the `Character_Move` of whoever drives it
([locomotion](engine.md#locomotion) or a step of the game). Server, predicting client and replay run
the same step.

## Data and lifecycle

- `Character_Desc` says what it is: capsule, mass, `max_slope`, `step_height`, and three caps of
  force: `traction_force` to drive, `adhesion_force` to keep the feet on ground that goes down,
  `push_force` for what it passes to a body. The default is a human of 80 kg that pushes a box of
  100 kg and not one of 200.
- `Character_Move` says what drives it, until it is changed. `ground` is relative to the ground,
  `air` to the world and across its vertical unless `Drive_Vertical`. `launch` is added once. `yaw`
  is a look (`-Z` at 0). A drive without force leaves the velocity as it is.
- `Character_State` is what the last step left: ground, wall, water and vertical.
- `character_landing` predicts when it lands and how fast. Ask it only while it falls.
- `character_set_height` keeps the feet and refuses, changing nothing, if something is above.
- Positions are those of the feet.

## The body

- The capsule floats `step_height` above the feet: what it can climb passes under it, what touches
  it is an obstacle. It has no friction; traction comes from the ground constraint.
- **Ghost:** a move may pass through things (crossing a link, `suspend_tick`, a layered move with
  `no_collide`). Rays and overlaps still find it, moves do not (`Query_Filter.solid`).
  `suspend_tick` is renewed every tick while something carries the character; end a ghost move in
  free space.
- It stays upright, and faces the `yaw` of the move and nothing else.
- Standing still on something at rest it sleeps, and lets sleep what it stands on.
- `character_set_locks` pins axes of the world for 2.5D games: only a teleport changes a locked
  coordinate.

## The vertical

`Character_State.up_frame` turns toward the opposite of the gravity it feels, at most at `up_speed`.
Everything is measured against it: slope, steps, landing, drives. It never twists around itself, so
on a planet a held yaw follows a great circle. Choosing a frame from the direction of the up would
not work: at some point of the sphere it would have to turn at once.

## Step

Per tick: update (vertical, launch, whether it stands), constraint, two solves per substep before
contacts, and a probe of the ground with the final poses.

### The ground between two steps

The ground at the end of a step is that of the start of the next, so whoever writes the move between
the two decides on the same ground the step will use. It is probed again only if it went stale (a
launch, a teleport, a change of the world). It stands when the move is not `Airborne`, it was not
launched up, and the ground is walkable and within `step_height`.

### Ground probe

- A sphere a little thinner than the capsule goes down its axis. On an edge a ray reads the face
  beside it, which tells a step from a slope.
- Between two faces too steep to stand on (a V of rocks) it stands, since it cannot slide off.
- The velocity of the ground includes that of a conveyor (`surface_speed`).

### Instant effects

`character_launch` adds or replaces the velocity on the next step, and leaves the ground if it goes
up. Area impulses arrive the same way.

### Constraint

- **Standing**, it holds the height of the feet, drives across the ground, and pushes what it stands
  on with the opposite, so it travels with platforms that move and turn.
- The turn of the ground stays in `ground_turn`: whoever writes the move adds it to the yaw, so
  body, walk and camera turn together.
- **In the air** it only has the `air` drive.

### Push

`push_force` bounds the sustained effort against a body, not the collision, which has the real
masses. Between two characters the stronger wins, and a [push rule](physics.md#contact-rules) can
make them pass through each other. Contacts that would lift the capsule are flattened: a step 1 cm
too high, or a steep ramp, is a wall.

### In a fluid

Its volume is that of its body (985 kg/m³ by default), not of its capsule. Buoyancy and drag act on
the submerged part, so it walks slower with water at the waist. `Float` holds the head at
`float_height` above the surface. The state gives the depth of the head; oxygen is a rule of the
game.

`Buoyant` in the state says the fluid would bear at least `BUOYANT_SHARE` (half) of the weight under
it, by its density against the body's (or the default's): water bears 1.01, ethanol 0.8, mercury 14,
SF6 0.006, so no gas does. The share is a choice, not a measure.

## Snapshot and determinism

Characters are in the snapshot and in `world_hash`: going back to the middle of a jump and repeating
the same moves gives the same bits, with any number of workers.

## Known limits

- Fluids measure along the `+Y` of the world.
- A character does not follow a planet that orbits or rotates.
- A dash that replaces the velocity on the three axes goes straight, off the terrain.
