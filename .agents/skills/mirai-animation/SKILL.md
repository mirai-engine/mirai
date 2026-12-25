---
name: mirai-animation
description: Animate characters and objects in Mirai - `.anim`, `.character`, skeletons,
  locomotion by motion matching, layers, actions, aim offsets, blend spaces, root motion, warping,
  IK, foot grounding, retarget, morphs, auto-rig, timelines. Use to author or play animation, port
  it from another engine, or fix a pose.
---

# Mirai animation

`animation` is an optional plugin (runtime and editor) over `std/anim`. The runtime evaluates poses
in the game loop; the editor edits assets through the API with names and undo history, and previews
run the same runtime on a world copy. With physics, `animation_physics` feeds `Character`
locomotion automatically. With multiplayer, `animation_multiplayer` records bone hit zones for
lag compensation.

## Map

- Core runtime, `.character` sets, motion matching, chooser, landing, FSM replacements, retarget,
  mirroring, timelines, morphs & problems:
  [components](references/animation.md#components-and-shared-data),
  [locomotion](references/animation.md#locomotion-by-motion-matching), [blend
  spaces](references/animation.md#spaces), [what replaces a state
  machine](references/animation.md#what-replaces-the-state-machine), [timelines &
  morphs](references/animation.md#timelines-and-field-tracks),
  [retarget](references/animation.md#retarget), [problems](references/animation.md#problems).
- Layer stack, actions (`play`/`stop`/`set`/`look`), span suppression, root motion &
  warping: [layers](references/animation-actions.md#the-layer-stack),
  [actions](references/animation-actions.md#requests-and-lifecycle),
  [warping](references/animation-actions.md#warping).
- Rigs, spatial targets, poles, Multi IK, Spline IK, bone dynamics, twist, correctives, curve
  poses & retarget bake: [operations](references/animation-rigs.md#operations),
  [curve poses](references/animation-rigs.md#curve-poses),
  [bake](references/animation-rigs.md#bake).
- Foot grounding (clip adaptation & procedural gait):
  [configuration](references/animation-grounding.md#configuration),
  [clip adaptation](references/animation-grounding.md#clip-adaptation),
  [gait](references/animation-grounding.md#gait-without-clips).
- Distance LOD, `Animation_Budget`, parallel skinning/sampling & profiling:
  [LOD](references/animation-budget.md#level-of-detail-by-distance),
  [budget & jobs](references/animation-budget.md#animation_budget).
- Authoring by intent & API, skeleton body, clip verbs, Tracks tool & inspection:
  [authoring](references/animation-authoring.md#intent-first),
  [Tracks tool](references/animation-authoring.md#tracks-tool),
  [API methods](references/animation-api.md#animation-api-methods).
- Auto-rigging unrigged characters/animals with template rigs + Mesh2Motion:
  [auto-rig](references/animation-autorig.md#workflow).
- Neighboring skills: [std/anim math & storage](../mirai-std/SKILL.md),
  [physics & `Character`](../mirai-physics/SKILL.md),
  [debugging cheatsheet](../mirai-agent-api/SKILL.md#debugging-and-verification-cheatsheet),
  [audio cues](../../../docs/game/audio/cues.md),
  [animation gallery](../mirai-gameplay/references/animation-gallery.md#animation-gallery),
  [imports](../mirai-imports/SKILL.md),
  [previews](../mirai-plugins/references/previews.md#animation-document),
  [own pace](../mirai-core/references/core.md#core-storages).

## Workflow

1. **Locate the layer:** pure math in `std/anim`; components, storages and loop steps in
   `plugins/animation/runtime`; physics bridge in `plugins/animation_physics`; authoring/API/preview
   in `plugins/animation/editor`.
2. **Author a `.character` by intent:** detect/override the body (`skeleton.body.detect`/`set`),
   build one `.character` set over its `.anim` (`animation.character.setup`), edit/fix clips with
   `animation.analyze` + `animation.clip.edit`, and refine with `animation.chooser.set` /
   `action.set` / `space.set` / `motion.set` / `modifier.set`. Idle + walk is enough (rate range +
   stride warp bridge speeds); jumps/lands are `entry` clips of a mode, never FSM states
   ([what replaces the FSM](references/animation.md#what-replaces-the-state-machine)).
3. **Drive at runtime:** `animation_physics` feeds `Character` locomotion (and `mantle` warp)
   automatically; bodyless `core.Motion` uses `motion_goal`; custom movers call `match_goal`. Game
   code triggers actions, aim offsets and look-at via `play`, `stop`, `set`, `look` in
   `Animation_Requests` and reads `Animation_Events` (keep the `play` serial to stop that
   occurrence). Name clip spans on `.anim` for sections, windows, warps and `span_suppressions`.
4. **Porting from another engine:** carry notifies via glTF `extras.markers`, import
   extra clip files against the existing `skeleton`, keep root + named warp spans (e.g. `mantle`)
   for traversal, and bake clip-only graph logic into `.anim` while mapping gameplay-driven logic to
   `.character` layers or actions. Note any runtime-derived constants beside chosen game values.
5. **Verify visually & numerically:** use `animation.capture` only for quick isolated clip checks;
   verify live locomotion/grounding/skinning in Play with `capture` filmstrips
   (`debug: ["skeleton","match","bounds","collision","trajectory"]`), `animation.inspect`,
   `animation.history` and `render.inspect_entity`. Version asset/schema changes and regenerate
   `demo/tools/content`.

## Invariants

- **No locomotion state machine and no animation graph.** Physics owns mode and velocity, and
  matching picks the clip each tick, or a chooser row plays a
  [space](references/animation.md#spaces) of them by speed and angle
  ([when each](references/animation.md#a-space-or-matching)). Never pick locomotion clips with `if`
  in game code.
- **Two authored kinds:** `.anim` clips and one `.character` per body. Limbs live in the body of the
  `.skeleton`; everything timed is a marker with a duration on the clip, referenced by name.
- **One stack, one queue:** layers, actions, `stop`, `set`, `look`, modifiers and warp targets go
  through `Animation_Requests`; events come in `Animation_Events`. Root motion is a channel of the
  stack.
- **The owner plays and replicas follow** through `Animation_Played` for character actions and
  `Clip_Played` for the base timeline of a standalone clip. Saves resume active actions with
  their serials.
- **Stable frames do not allocate.** Changes blend by inertialization, evaluating only the new clip.
- **Assets are read through the registry**, never by disk path, so edits not yet flushed are seen.
  `.anim` files keep exact keys and what plays is a compressed copy made in the background.
- **What a rig skips far away depends on `Simulation_Sources`, never on a view**; clocks, events,
  root motion and rigs that gameplay reads always run whole.
- **Retargets are made once per pair** of library and skeleton, on load or cook, never per tick.
- **Do not reintroduce:** `Chain_IK` (use `Multi_IK`), `Curve_Material` (`@field/Material_Live`),
  `Chain_Retarget` and `Pose_Source.stage`, `Distance_Key`, `Curve_Drive`.
- **Failures are problems** `animation.*` that say the fix, not counters.

## Verification

| Area | Focal command |
| --- | --- |
| Types | `mirai check plugins/animation/runtime plugins/animation/editor plugins/animation_physics/runtime -collection:plugins=plugins` |
| Runtime CPU | `mirai test plugins/animation/runtime [file_test.odin] --no-gpu` (`character_test`, `matching_test`, `actions_test`, `motion_warp_test`, `rig_shapes_test`, `dynamics_test`, `lod_test`, `budget_test`, `retarget_test`, `follow_test`, `runtime_test`, `skeleton_test`, `source_content_test`) |
| Clip replication & bone rewind | `mirai test --no-gpu plugins/animation/runtime timeline_test.odin plugins/animation_multiplayer/runtime` |
| Physics bridge & grounding | `mirai test plugins/animation_physics/runtime --no-gpu` and `mirai test demo/game grounding_physics_test.odin --no-gpu` |
| Editor & API | `mirai test plugins/animation/editor --no-gpu -collection:plugins=plugins` + `mirai rpc describe animation.` on built demo editor |
| Offline assets | `mirai asset verify <file>...` (pass individual `.character` paths) |
| Auto-rig | `mirai test cook/rig` and `mirai test cook/import/gltf --no-gpu` |
| GPU skinning & morphs | `mirai test plugins/animation/runtime skin_test.odin` and `mirai test render` with validation |
| Visual / live locomotion | Play `capture` filmstrip (`debug: ["skeleton","match","bounds","collision","trajectory"]`) + `render.inspect_entity` (`skinned`, `skin_updated`) + `animation.inspect` (`Match`/`Pose`) |
