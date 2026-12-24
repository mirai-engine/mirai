---
name: mirai-world
description: World content of Mirai - terrain and digging, foliage and `.pcg` scatter, water and
  waves, particles (`vfx`), footprints (`imprint`), navmesh and agents (`navigation`), enemy and
  NPC AI (`behavior`), solids, splines and bent meshes (`shapes`). Use to build or change any of
  them.
---

# Mirai world

Content plugins that populate scenes (ground, vegetation, water, footprints, particles, navigation,
AI minds, and parametric shapes). Plugin architecture and rules:
[the plugin system](../mirai-plugins/SKILL.md). Game usage: [gameplay](../mirai-gameplay/SKILL.md).

## Map

- **`vfx`**: `.particle` [format](references/vfx.md#format), runtime
  [game/clocks](references/vfx.md#game), [particle lights](references/vfx.md#particle-lights),
  [animation spans](references/vfx.md#animation-spans), [culling](references/vfx.md#culling),
  [surfaces/resources](references/vfx.md#surfaces-and-resources),
  [grids/stages](references/vfx.md#grids-and-stages), [world
  textures](references/vfx.md#world-textures), [volumes](references/vfx.md#volumes),
  [channels](references/vfx.md#channels), and GPU
  [modes/passes/distortion/ribbons/meshes](references/vfx.md#automatic-layer-mode).
- **`vfx` editor**: [inspector](references/vfx-editor.md#particle_emitter-section),
  [effect preview](references/vfx-editor.md#effect-preview),
  [document](references/vfx-editor.md#particle-document),
  [debugging](references/vfx-editor.md#debugging), and
  [thumbnails](references/vfx-editor.md#thumbnails).
- **`water` & waves**: rendering, absorption, caustics, splashes, wetness, and audio in
  [water](references/water.md#appearance) ([limits](references/water.md#limits)); wave models and
  iWave ripples in [waves](references/waves.md#overview) ([demo](references/waves.md#demo)); full
  oceanography equations, spectra, and optics in
  [docs/oceanography](../../../docs/oceanography/oceanography.md). External `fluids` plugin lives
  at <https://github.com/tomaszbk/mirai-fluids>.
- **`fluid_media`**: what a `Fluid` is made of, media as records of property models of temperature
  and pressure fitted to cited sources, and the `Fluid_Substance` that names one:
  [models](references/fluid-media.md#models) and
  [media and sources](references/fluid-media.md#the-media-of-the-table-and-their-sources).
- **Fluid tiers**: which model a mass of fluid takes (a glass, a tray, a beaker that splashes, a
  river, a sea, a heavy gas) and what each costs on CPU and GPU:
  [measured](references/fluid-tiers.md#measured), [which to
  choose](references/fluid-tiers.md#which-to-choose) and [what the VOF's cost is made
  of](references/fluid-tiers.md#what-the-vofs-cost-is-made-of).
- **`imprint`**: snow/mud/sand clipmap [field](references/imprint.md#the-field),
  [stamps](references/imprint.md#stamps), and [GPU
  displacement](references/imprint.md#what-is-drawn).
- **`terrain`**: [chunks/sources](references/terrain.md#entity-source-and-chunks),
  [Volume-Heightfield join](references/terrain.md#joining-a-volume-with-a-heightfield),
  [format](references/terrain.md#canonical-format),
  [geometry/collision](references/terrain.md#geometry-and-collision),
  [layers/interior](references/terrain.md#materials-and-layers),
  [tool/API](references/terrain.md#tool), [Play digging](references/terrain.md#editing-during-play),
  [digs/dust/debris](references/terrain.md#what-digging-leaves),
  [ground contract](references/terrain.md#ground), [network](references/terrain.md#network), and
  [residency/trees](references/terrain.md#jobs-publishing-and-residency).
- **`pcg` and `foliage`**: [procedural placement](references/foliage.md#procedural-placement),
  [looks/drawing](references/foliage.md#entity-and-looks),
  [impostors/crowns](references/foliage.md#far-impostor-and-crown),
  [GPU micro scatter](references/foliage.md#micro-scatter-on-the-gpu),
  [wind](references/foliage.md#wind), [collision](references/foliage.md#collision), and
  [harvest/promote/mark](references/foliage.md#play-take-out-promote-mark).
- **`navigation`**: [meshes/demand](references/navigation.md#meshes),
  [air/water volumes](references/navigation.md#air-and-water-volumes),
  [links](references/navigation.md#links), [agents/crossings](references/navigation.md#agents),
  [sections/far field](references/navigation.md#sections), and
  [baking/API](references/navigation.md#baking). Core A*/navmesh/ORCA:
  [std/ai](../mirai-std/references/ai.md#navigation).
- **`behavior`**: [minds](references/behavior.md#minds),
  [enemy recipes](references/behavior.md#enemies-with-minds),
  [smart objects](references/behavior.md#smart-objects),
  [influence maps](references/behavior.md#influence-maps),
  [perception](references/behavior.md#perception), [places](references/behavior.md#places),
  [game steps](references/behavior.md#game-steps), and [API](references/behavior.md#api). Core
  mind loop/reservations: [std/ai](../mirai-std/references/ai.md#decisions-minds-mindodin).
- **`shapes`**: [source/derived](references/shapes.md#source-and-derived),
  [static/dynamic](references/shapes.md#static-and-dynamic),
  [splines/bends](references/shapes.md#splines), [editing](references/shapes.md#editing), and
  [Shapes tool](references/shapes.md#shapes-tool).

## Workflow

1. Open only the reference section(s) the Map points to.
2. Enable the plugin in `project.mirai` (`plugins`); dependencies enable and order automatically.
3. Follow [the plugin system](../mirai-plugins/SKILL.md#workflow) for `runtime/` and `editor/`
   changes, updating `demo/` when affected.
4. Generate the world, check types, and run focal tests ([verification](#verification)).

## Invariants

- General plugin rules (single writer, prefixed names, intent APIs) live in
  [mirai-plugins](../mirai-plugins/SKILL.md#invariants).
- **Core contracts, no cross-plugin bridges**: content plugins meet via `core.Ground_Queries`
  (terrain -> foliage/navigation) and `core.Births` (terrain/water/game -> vfx).
- **Authoring geometry preview**: immutable generated meshes/instances using the same builder as
  runtime, freeing previous revisions after swap; confirming commits one transaction.
- **Terrain**: strictly two representations (`Heightfield` and `Volume`); unified `Brush_Kind`
  intents with actionable errors; collision covers are deterministic from World state, independent
  of visual pieces.
- **AI & navigation**: minds decide server-only; navmeshes build from static collision on demand;
  one `Nav_Agent` drives both `Character` bodies and bodyless crowd walkers via `core.Motion` (no
  `Nav_Walker`); far agents simulate automatically via coarse portal graphs.
- **VFX GPU & pruned surfaces**: particles never enter BVH/TLAS or light trees (lights write via
  GPU dynamic lights with zero CPU readback and zero idle cost). Do not reintroduce `Data_Channels`,
  `Particle_Reports`, GPU-to-GPU emitter events, baked `.grid` caches, or `Particle_Shape.Bones`
  (use `core.Births`, `Particle_Channel`, `Particle_Grid`/`Particle_Volume`, and bone sockets);
  mesh particles blend by material `Alpha_Mode`.

## Verification

- Type check: `mirai check plugins/<n>/runtime` and `mirai check plugins/<n>/editor`
  (editor checks require `-collection:plugins=<root>/plugins`).
- Focal CPU tests (`--no-gpu` unless GPU shaders/passes changed):
  - `mirai test plugins/terrain/runtime --no-gpu`, `mirai test plugins/terrain/editor --no-gpu`,
    `mirai test plugins/terrain_multiplayer/runtime --no-gpu`
  - `mirai test plugins/foliage/runtime --no-gpu`, `mirai test plugins/foliage/editor --no-gpu`
  - `mirai test plugins/navigation/runtime --no-gpu`,
    `mirai test plugins/navigation/editor --no-gpu`
  - `mirai test plugins/behavior/runtime --no-gpu`, `mirai test plugins/behavior/editor --no-gpu`
  - `mirai test plugins/vfx/runtime/effect --no-gpu`, `mirai test plugins/vfx/runtime --no-gpu`,
    `mirai test plugins/vfx_animation/runtime --no-gpu`, `mirai test plugins/vfx/editor --no-gpu`
  - `mirai test plugins/water/runtime --no-gpu`, `mirai test plugins/imprint/runtime --no-gpu`
  - `mirai test plugins/shapes/runtime --no-gpu`, `mirai test plugins/shapes/editor --no-gpu`
- GPU / validation: terrain uses `-define:TERRAIN_GPU=true`; shader plugins run with
  `MIRAI_VALIDATION=1` (e.g., `plugins/vfx/runtime gpu_test.odin -define:ODIN_TEST_THREADS=1`,
  `plugins/foliage/runtime gpu_test.odin` / `micro_gpu_test.odin`).
- RPCs: rebuild demo editor and inspect with `mirai rpc describe <prefix>` / `engine.describe`.
