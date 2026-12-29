# Layers, actions and warping

What plays over the base (locomotion or the clip of `Animation`) is one stack of layers and the
actions asked by name. The guide is [actions](../../../../docs/game/animation/actions.md); fields
and their meaning are in `plugins/animation/runtime/actions.odin`.

## The layer stack

- Layers apply in order. Each plays a clip, a [space](animation.md#spaces), or nothing until an
  action uses it, over up to four branches of the body (`over`, with `depth` to fade in) or the
  whole pose. The `mask` of an action moves other branches, each with the `base` that stays there of
  the pose below.
- `mesh_space` keeps rotations in the axes of the rig: an additive aim points where it says over a
  base that leans.
- Actions without a layer go over the base and under every layer, which they
  [hide](#suppression) unless `keep_layers` names them.
- **Parameters:** the name of a layer is its weight and the axes of its space are its coordinates.
  They stay until set again and are not saved. The
  [chooser](animation.md#locomotion-by-motion-matching) reads the same ones, before clamping.

## Profile and authoring

- Sections and windows are spans of the clip, referenced by name, so retiming the clip moves them.
  Sections that follow each other need no blend.
- `clock=World` keeps an action at its speed while its entity is in slow motion.
- `animation.action.set` replaces layers, actions, sections and suppressions together.

### Suppression

A full-body action fades out `Layers` (clips), `Blend_Spaces`, `Aim`, `Look` and `Grounding`
by its weight. Mark an aim layer with `aim=true` to group it under `Aim`. Use `keep_layers` to
retain groups. A layered action stays visible unless it `yields`. A span can suppress any group,
locomotion or IK. Physics support and explicit grounding influence multiply with the action share.

## Requests and lifecycle

`play`, `play_at`, `stop`, `set` and `look` go to `Animation_Requests` and act in the same tick.

- **Serial:** `play` returns one that names that occurrence (0 is a refusal). A late `stop` with it
  never kills its replacement, and saves keep it.
- **One rule:** a `play` takes its slot if it is free, or if its priority is at least that of the
  action there and the cancel policy of that one allows it (`Allow`, `Finish_Section`, `Deny`).
  `stop` obeys the same policy. Playing again with a section jumps there with the same serial.
- **`play_at`** drives the time from outside (a cinematic). Going forward fires the markers it
  crosses; going back or jumping does not. It is not replicated.
- **Blending** is inertial: the new clip shows at once and the difference decays, so only one clip
  is evaluated ([inertialization](../../mirai-std/references/anim-motion.md#inertialization)).
- **Network:** the owner records what it accepted in `Animation_Played` and the replicas play it
  from its tick, as far in as the tick they are shown at. One heard within `CLIP_RECENT` tells the
  markers and spans it passed, and a later one does not.
- **Reloading the set** interrupts the actions under way.

## Root and movement

- An action with root motion takes the whole body or an `Override` layer without `over`, and its
  clip moves the same root bone as the base (else `animation.action_clip`).
- **`body_move`** makes the root motion of the action move the `Character`, as a layered move of a
  tick. The vertical needs `body_vertical`; `no_collide` passes through obstacles. A pause, a seek
  or a canceling fade does not move the body.
- **`Root_Motion_Body`** does it for the whole clip. Each tick has one source: an action with
  `body_move`, else the vertical of a mantle, else the clip.

## Warping

A warp window bends the root motion of a span toward a
[target](animation-rigs.md#spatial-targets); `Pose_Warp_Profile` turns the pelvis and stretches the
stride to the real direction and speed.

- `anim.motion_target` aims the window by name and lasts until replaced, or one sample with
  `one_tick=true`. The target of a mantle is automatic. A window follows its target unless
  `freeze_target`.
- `max_scale` limits how much it stretches. Targets on bones read the pose of the previous tick.
- It only goes forward: a pause or a seek leaves the motion unwarped, and collisions can still stop
  the body.
- Author with `animation.motion.set` and look at what is left with `animation.inspect` (`Motion`).
