# IK, feet, warping, sockets, retarget, mirror

Operations are modifiers of the `.character` the rig plays (`Animation.asset`); a rig with no
clips of its own (a rope, a tail) plays a set without clips. Game code does not edit the set: it
aims and weighs the operations it names. `animation.character.setup` writes look-at, hands and
feet; `animation.modifier.set` and `animation.inspect` part `Modifiers` edit and list the rest.
Legs and pelvis come from the skeleton body; a row names a bone only to override it.

## Aim an operation

Use `anim.look` for the head ([four calls](../animation.md#four-calls)). Use `anim.modifier`
to target a named operation or change its influence.

```odin
anim.modifier(requests,{rig=e,kind=.IK,target=anim.spatial_bone(other,"hand_r"),
    weight=1,enabled=true,goal=true},"left_hand")
anim.modifier(requests,{rig=e,kind=.IK,fade=.2},"left_hand")
```

- Build the target with `spatial_point`, `spatial_entity`, `spatial_bone` or `spatial_socket`.
  Entity, bone and socket targets follow what they name.
- A goal supplies a spatial target, bone dynamics force or grounding contact. An influence request
  adjusts weight and activation independently of the goal. A fade uses the current influence.
- For Multi IK or Spline IK goals, pass the effector or control name after the operation name; a
  Multi IK of one effector (a reach, a tail) takes its goal without one.
- `animation.inspect` part `Modifiers` lists the names and reports the last request that failed.
- Procedural helper bones (pelvis/clavicle push joints, shoulder top points, kneepads) use
  `Pose_Corrective` rows (`table: "Corrective"` in `animation.modifier.set`): a `driver` bone's
  rotation relative to its rest pose (`Twist`, `Swing` or directional `Cone` across
  `min_angle..max_angle`) scales an additive local `position`/`rotation`/`scale` offset on `bone`.
  Influence can be faded or disabled at runtime via `anim.modifier` with `kind = .Corrective`.

For secondary motion on hair, tails, ribbons and capes, see [Bone dynamics](bone-dynamics.md).

## Feet on the ground

With a grounding row, `animation_physics` follows `Character_State.standing`. Takeoff, swimming
and flight release feet and pelvis over 0.05 s or a shorter positive `blend_time`. At zero weight
grounding clears anchors and pelvis corrections and stops probing. Landing restores both feet
and pelvis over `blend_time` (default 0.1 s), preserving `global_contact`.
Use [span suppression](actions.md#suppress-layers-during-a-span) to release feet or IK briefly.

## Warp a move to a target

A warp window bends root motion toward a target over a clip span of the same name. Orientation
warping treats turns over 90 degrees as backward steps to avoid twisting the pelvis.

```odin
anim.motion_target(requests,e,"Reach",anim.spatial_point(spot))  // a warp window of the set
anim.play_clip(requests,e,"stride",.2,loop=false)
```

- Use `body_move` or [root motion](props.md#root-motion). For ghosted actions set `no_collide=true`.
- Manual targets persist until replaced or disabled unless you pass `one_tick=true`.
- Windows follow targets unless `freeze_target=true` holds the first world transform per window.

For a physics mantle, keep the root motion and a span named `mantle` in the clip and add a
`mantle` warp window to the set. With `Mantle_State` and `Locomotion_State`, the bridge targets
the ledge at `Mantle_State.to` with the character's world rotation from the first mantling tick.
It works for actions and chooser clips even without match clips. Leaving `MODE_MANTLING`,
removing the mantle state or switching to a set without that window disables the target.

## Bones, sockets and held objects

- A held object has the `Bone_Attachment` component: `rig` (the character), `socket` (a name in
  the skeleton, `base.text_set(att.socket[:],"hand_r")`) or `bone`
  (`att.bone=anim.bone_ref("hand_r")`), and `offset`. Author sockets with `skeleton.socket.set`.
- Call `anim.attach(requests,item,"hand_r",0.1)` before `animation_sample` to switch sockets on
  the same tick as a clip. The blend follows the moving hand for up to `anim.ATTACH_BLEND_MAX`
  (0.2 s). Zero switches immediately. An empty name returns to the authored socket. Repeating a
  request leaves the blend running. `abilities.Ability_Held` can drive it from an `attach` window.
- `Pose_Source{rig}` on another mesh is the one way another rig drives a pose: armor of the same
  skeleton shares that rig's finished pose, and a head of its own skeleton follows it on the bones
  they share by name, keeping its own animation on the others.
- A character of other proportions plays the clips itself: clips made on another skeleton are
  retargeted onto its own the first time it plays them, by bone name, else by the parts of the
  body both `.skeleton`s mark, and shared by every character of that skeleton. Clips whose moved
  bones have the same names and rests on both skeletons play as they are. The build ships the
  retarget of what a scene plays together; a pair only code makes waits in the rest pose a moment
  the first time while it is made, unless `cook.mirai` lists it in `retargets`
  ([assets](../assets.md)).
- A hand or foot on a contact is an IK row with a spatial target; feet on the ground are
  grounding.
- `anim.bone_world`/`anim.socket_world` read `Rig_Poses` in the world; a step before
  `animation_constraints` edits `anim.rig_local_pose`, one before `animation_place` sets bones
  with `anim.rig_world_set` (give that rig `Pose_Read`).
- A bone name is a path, a unique short name, or `@hand_l`-style body part that works across
  skeletons with a saved body (`skeleton.body.detect`, `skeleton.body.set`).

## Retarget and mirror

- Clips for another skeleton: `animation.retarget.bake` writes an `.anim` for the destination by
  the same mapping a character uses when it plays them, with the feet that stand locked to the
  ground; the result is a plain `.anim` to edit. `crotch_floor` keeps the hips of a body of other
  proportions off the floor while the source crouches (both skeletons need a saved body).
- `Animation.mirror=true` swaps left and right (bone names must say the side) and reflects root
  motion; without sided names the entity plays unmirrored with the problem `animation.mirror`.

## Many characters

Far from the players a rig costs less by itself, alike on the server and on every client: the
project settings `Animation_Budget_Config` leave out its grounding, bone dynamics, twists and
correctives past `cosmetic_distance` (25 m) from every simulation source (the bodies the seats drive
and each `Streaming_Source`), and past twice `cadence_near` (20 m) pose it and search its matching
once every `distance / cadence_near` ticks, at most every `cadence_slowest` (0.25 s). Its clock,
markers, events and root motion run in every tick, and between two poses it holds the last one. A
rig that follows another (`Pose_Source`, an attached rig) is posed on the ticks of that one.
Gameplay that reads a pose gets it in full at any distance: a rig with a `Bone_Attachment`, a
field its curves write, or a rig with `Pose_Read` (a `Ragdoll` adds it). A dedicated server poses
only those. `cadence_near` and `cosmetic_distance` at 0 pose every rig in full.

`Animation_Budget` (`period`, `significance`) on a rig presents its palette at most every
`period` frames. Use a larger period for distant or minor characters.

## Pitfalls

- A goal whose target entity has no transform, or whose rig did not sample last tick, leaves the
  operation unapplied for that tick without an error at the call.
- `Look`, `IK` and `Grounding` do nothing if the set of the rig holds no such operation.
- A `@part` name on a skeleton with no saved body is a problem of the entity.
