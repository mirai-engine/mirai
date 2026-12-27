# Ragdolls and physical animation

The `ragdoll` plugin (`rag "plugins:ragdoll/runtime"`) depends on `animation` and `physics` and uses
their public bodies, joints and requests ([physics](../../mirai-physics/references/engine.md)): it
has no solver of its own.

## Components

- `Ragdoll` goes on the rig (start from `RAGDOLL_DEFAULT`): `Animated` (kinematic bodies follow the
  clip), `Simulated` (free), `Driven` (dynamic with pose motors) or `Disabled`. Zero frequency or
  torque turns the motors off and keeps limits and anchors.
- Each body has a `Ragdoll_Bone`, with a rigid `offset` in the bone's space. The `Joint` of a child
  is on its own body and names the parent's. Pairs that overlap at rest get a joint that only
  filters their contact.
- Per bone: `torque_scale` (`Driven`), `friction_torque` in N m (`Simulated`), `weight` (how much
  the body sets the bone) and `kinematic`.
- **Partial ragdolls and hit reactions.** A `kinematic` body follows the clip while its rig
  simulates, and those joined to it hang from it or are driven against it. The game sets `kinematic`
  and `weight` in a fixed step; the plugin has no regions, timed blends or get-up. A bone under a
  simulated one follows it even if its own body is held.
- **Network.** Only `Ragdoll` replicates, because `Ragdoll_Bone` is large. A game changes
  `kinematic` and `weight` at every end that simulates the rig.

## Setup by API

`ragdoll.setup` builds the ragdoll of a rig from its
[skeleton body](../../mirai-animation/references/animation-authoring.md#skeleton-body), detected in
memory if nobody authored it; without a pelvis it asks for `skeleton.body.set`.

- It validates everything first and creates bodies, colliders, joints and `Ragdoll` in one undo
  step. An existing ragdoll needs `replace`.
- One body per main part; neck, clavicles and fingers stay animated. Elbows and knees are hinges;
  the rest, swing and twist cones.
- Without `mass` it weighs what the `Character` that carries the rig does or, without one, as water.
- Bones are kept by name, so retargeted clips match across skeletons.

## State and errors

- `Ragdoll_State` gives the error of each body. A wrong value, a missing bone or a removed body
  releases the motors; it is a `ragdoll.*` [problem](../../mirai-core/references/core.md#problems).
- A body that stops being kinematic keeps the velocity of its last step.
- A `Driven` child whose parent's bone does not resolve suspends its motors (`Missing_Bone`) instead
  of using the old one.

## Order and memory

- Before physics the plugin takes the pose of the last tick and queues movements or motors. It asks
  animation to pose its rigs in full at any distance ([level of
  detail](../../mirai-animation/references/animation-budget.md#level-of-detail-by-distance)).
- After physics it sets the bones in the finished pose, before attachments and skinning, so both
  take them in the same tick. It never writes the bodies' transforms.
- Stable steps do not allocate.

## Verification

- `mirai test plugins/ragdoll/runtime --no-gpu`, `mirai test plugins/ragdoll/editor --no-gpu` and
  `mirai test plugins/animation/runtime --no-gpu`.
- Live: `ragdoll.setup` and Simulate on a humanoid, and the ragdoll station of
  `physics_gallery/physics.scene` ([demo](../../mirai-gameplay/references/demo.md)).
