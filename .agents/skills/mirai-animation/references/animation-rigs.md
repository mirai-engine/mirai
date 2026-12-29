# Rigs and chain modifiers

The operations over the pose are rows of tables of the `.character`, shared by every rig that plays
it. Fields: `plugins/animation/runtime` and `std/anim`
([math](../../mirai-std/references/anim-rigs.md)). Start from their `*_DEFAULT`. Names are unique in
each table.

## Spatial targets

`Spatial_Target` (`spatial_point`, `spatial_entity`, `spatial_bone`, `spatial_socket`) is the one
kind of target for IK, look, follow and [warp windows](animation-actions.md#warping). Bones and
sockets read a placed leader's constrained world pose. Earlier reads use the sampled pose
(warping uses the previous tick). Unresolved targets skip the operation for that tick and
report it in `animation.inspect`.

## Poles

The `pole` of an IK is in meters, oriented with the entity of the rig and without its scale, so a
rig in centimeters keeps its poles. The default bends human knees and elbows.

## Operations

- **IK** for chains of two bones, **Multi IK** for longer ones and several effectors. A chain near
  its full length needs more iterations than the default (64 for 9 bones).
- **Spline IK:** four targets that shape a chain. If the curve is shorter than the chain, the rest
  goes straight.
- **Bone dynamics:** hair, tails, capes ([guide](../../../../docs/game/animation/bone-dynamics.md)).
  It restarts after a teleport, a skipped pose or being turned off.
- **Corrective:** a helper bone moved by the turn of another. **Twist:** the turn of a bone spread
  along a chain. **Follow:** copies a target, and `keep_world` keeps the offset when it changes.

## Curve poses

Faces are float curves that drive bone poses (`Curve_Pose`), [morphs](animation.md#morph-targets)
and [material values](animation.md#material-values-of-a-rig). `animation.modifier.poses` extracts
the poses from a clip. There is no evaluator of control rigs or of expressions: bake them. ARKit
captures match by the name of the curve.

## Order and state

Root removal, follow of the leader, curve poses, grounding, IK and look, Multi IK, twist, dynamics,
Spline IK, correctives, follow, limits, attachments. State is per world, and a reload keeps the
requests by name.

## Requests and diagnostics

`anim.modifier` names an operation: with `goal=true` it gives the target, without it the weight and
whether it is on. `animation.inspect` (`Modifiers`) lists them with their error and the last request
that failed.

## Bake

`animation.retarget.bake` writes an editable `.anim` for another skeleton with the same pairing as
at [run time](animation.md#retarget).

- It keeps the proportions of the destination, curves and markers, and locks the feet that stand
  when both skeletons have legs. `crotch_floor` keeps the hips up while the source crouches.
- A bone without a pair stays at rest, and a root without one stops being root: it never guesses by
  proximity.
