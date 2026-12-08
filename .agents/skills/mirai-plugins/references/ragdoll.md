# Ragdolls and physical animation

The optional `ragdoll` plugin depends on `animation` and `physics`. Its Runtime
(`rag "plugins:ragdoll/runtime"`) uses the public bodies, colliders, joints and requests of
[physics](../../mirai-physics/references/engine.md); it has no other solver. Its editor part
(`plugins/ragdoll/editor`) provides the [`ragdoll.setup`](#setup-by-api) method.

## Components

- `Ragdoll` goes on the rig (start from `RAGDOLL_DEFAULT`): `Animated` (kinematic bodies that
  follow the current clip sample), `Simulated` (free dynamic), `Driven` (dynamic with pose motors)
  or `Disabled` (releases control). Zero frequency or torque disables the drives without removing
  limits or anchors.
- Each dynamic body has `Ragdoll_Bone{rig,bone,offset}`, with a rigid scale-one `offset` in the
  bone's space; colliders and masses use the normal components. The `Joint` of a child body is on
  the body itself, its `b` the body of its parent bone; the constraints stay active in free
  simulation and the root moves freely. Pairs that overlap at rest get an all-free filter joint on
  an entity under the body of the pair.
- Per bone, from `RAGDOLL_BONE_DEFAULT`: `torque_scale` scales `Ragdoll.max_torque` in `Driven`,
  `friction_torque` (N m) resists the joint in `Simulated`, `weight` (0 to 1, default 1) scales
  `Ragdoll.weight` for the bone the body sets, and `kinematic` holds the body.
- **Partial ragdoll and hit reactions.** A body with `kinematic` follows the clip as those of an
  `Animated` rig do while its rig is `Simulated` or `Driven`: its motor is off, its bone keeps the
  clip, and the bodies joined to it hang from it or are driven against it (a held pelvis and
  spine with limp or driven arms). A game sets `kinematic` and `weight` in a fixed step, on the
  bones it chooses and over the time it chooses; the plugin has no regions, timed blend or
  get-up. A bone under a simulated one follows it even when its own body is held.
- Only `Ragdoll` replicates. `Ragdoll_Bone` stays local, as `Rigid_Body` does: every end reads it
  from the scene or prefab (its 512-byte `Bone_Ref` would hold 128 state words per body), so a
  game changes `kinematic` and `weight` at every end that simulates the rig.
- The definitions are stored as a scene or prefab. `ragdoll_bind` binds existing bodies as a
  transaction: it validates all entries before adding components.

## Setup by API

`ragdoll.setup` builds the ragdoll of a rig from the
[skeleton body](../../mirai-animation/references/animation-authoring.md#skeleton-body)
of its `.skeleton`, like the one the demo's ragdoll station builds by hand; one that stores none
is detected in memory for the call and the `.skeleton` does not change.

- The rig is the entity with `Animation` whose `Mesh_Renderer` shows a skeletal mesh; a skin with
  `Pose_Source` leads to its rig. A body that cannot be detected, or one without a pelvis, which
  is the root, fails and the `fix` asks for `skeleton.body.set`.
- On the document, also while a game plays. It validates rig, skeleton, scale, joints and masses
  before writing; bodies,
  components and the rig's `Ragdoll` (from `RAGDOLL_DEFAULT`, with `mode`) enter a single undo
  step, or nothing remains. The ragdoll the rig had leaves in that same step.
- One body per part: pelvis, spine and chest (the chain between pelvis and neck split at its
  first bone and the middle one; with a single bone, chest only), head, arms, forearms, hands,
  thighs, legs and feet. Neck, clavicles and fingers have no body: they follow the animated pose
  relative to their parent.
- The bodies go at the scene root, in the rest pose under the rig's transform, centered on their
  segment toward the next part with +Y along and +X to the left of the body. The body takes the
  scale of its bone so that `Ragdoll_Bone.offset` stays rigid: a bone with non-uniform scale
  fails.
- The skeleton comes from the file of the mesh that the rig shows. `Ragdoll_Bone.bone` names the
  bone by its name if the skeleton has it only once, and otherwise by its path: the clip that the
  rig plays can come from another skeleton with other paths and the same names.
- Colliders: box in pelvis, spine, chest, hands and feet; sphere in the head; capsule in the
  limbs, or sphere if the segment is shorter than its diameter. The measurements are proportions
  of the bones' height along the body's up. `group` is the rig: the bodies do not collide with
  each other or with the rig's colliders.
- `mass` is distributed by volume; without it each body weighs like water. Each joint locks its
  moves: hinge (elbows and knees) limits only the flexion turn and locks the other two; swing-twist
  (shoulders, hips, neck, spine, wrists, ankles) limits the twist and gives the swings a cone. The
  frame's X axis goes along the child body and Y is the flexion one (elbows forward, knees
  backward); `a_anchor`/`a_rotation` give the frame on the child and `b_frame` the one on the
  parent, so they do not depend on where the bodies are when the joint is made.
- A rig with `Ragdoll` or with bound bodies fails unless `replace`, which removes in the same step
  the bodies whose `Ragdoll_Bone.rig` is the rig, with what hangs from them. A body that contains
  the rig, or that the scene does not let be removed (member of a prefab, another section), fails
  without changes.

## State and errors

- `Ragdoll_State` exposes the per-body error and a bone binding tied to the skeleton's revision;
  changing rig, path or revision invalidates it.
- An invalid configuration (a `weight` that is no number from 0 to 1 among them), a missing bone,
  a removed body or removing `Ragdoll` release the manipulation and the motors. On leaving
  `Animated`, or when `kinematic` is cleared, the body keeps mass, properties and the kinematic
  velocity of the last step; held again, it takes the clip from the next tick.
- A `Driven` child also validates the binding and offset of its parent: if its path does not
  resolve, it suspends its drives with `Missing_Bone`, without reusing the previous handle.
- `set_joint_world_rotation` converts the world orientation with the frames that physics has just
  reconciled, from the first tick; the plugin does not duplicate those frames.
- What fails is a `ragdoll.*` [problem](../../mirai-core/references/core.md#problems) of the
  body, or of the world without memory or with an invalid `Ragdoll_Settings.max_bones`.

## Order and memory

- `ragdoll_prepare` (`simulate` stage, before `physics_prepare` and `animation_sample`) is the
  sole writer of the auxiliary rows: it creates them, takes the sample of the last tick and queues
  movements or drives. It keeps `anim.Pose_Read` on each rig that is not `Disabled` (and takes it
  from the rigs it gave it), so the animation poses it in full from that same tick at any
  distance ([level of
  detail](../../mirai-animation/references/animation-budget.md#level-of-detail-by-distance)).
- After physics, `ragdoll_pose` (`react` stage, `after="animation_constraints"
  before="animation_place"`) sets the bones of `Simulated` and `Driven` bodies in the finished
  pose of each rig with one `anim.rig_world_set` per rig (scratch `Ragdoll_Runtime.targets`), so
  attachments, sockets and skinning take them in the same tick, each by `Ragdoll.weight` times
  its `Ragdoll_Bone.weight`; a held body and one whose weight is 0 set nothing. It never writes
  the body transforms.
- It resolves paths only when the binding changes. `Ragdoll_Runtime.pose` is reused between rigs
  up to `Ragdoll_Settings.max_bones`; the initial reservations are transactions and stable steps do
  not allocate.

## Verification

- `plugins/ragdoll/runtime` with `-collection:plugins=plugins`; `--release` only if a failure may
  depend on optimization. Per bone:
  `a_held_body_follows_the_clip_while_the_rest_of_its_rig_simulates_or_is_driven`,
  `a_body_sets_its_bone_by_the_weight_of_its_rig_times_its_own`,
  `a_body_is_held_and_let_go_while_its_rig_runs`,
  `a_bone_weight_out_of_range_is_refused_and_its_body_let_go` and
  `a_bone_stored_before_its_weight_and_hold_reads_with_their_defaults` (a scene stored before
  these fields needs no upgrade step: they pair by name and start at their defaults).
- `plugins/ragdoll/editor` (no GPU), for `ragdoll.setup`:
  `ragdoll_setup_builds_a_body_and_limited_joint_per_part_of_a_humanoid_in_one_step_of_undo`,
  `ragdoll_setup_finds_a_body_the_skeleton_does_not_store_and_leaves_the_skeleton_as_it_is` and
  `ragdoll_setup_replaces_the_ragdoll_of_a_rig_in_one_step_of_undo`. In a session,
  `ragdoll.setup` on a character with a body and Simulate: it falls whole, with no bodies
  exploding.
- `plugins/animation/runtime`:
  `final_world_poses_update_skin_and_sockets_in_the_same_tick_without_stable_allocations` and
  `partial_final_world_poses_blend_once_and_do_not_stretch_a_translated_chain`.
- The ragdoll station of `physics_gallery/physics.scene` alternates Animated, Driven and Simulated
  until the first E, which then changes the mode; interaction and graphics validation in
  [the demo](../../mirai-gameplay/references/demo.md).
