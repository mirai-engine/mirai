---
name: mirai-world
description: Mirai world content plugins - `terrain` (heightfield and volume terrain, chunks,
  material layers, digging, dust, the ground contract, with the `terrain_debris` pieces), `foliage`
  (the drawing and collision sink of `pcg` graphs, with cells, impostors, wind, collision),
  `water` (waves, caustics, foam, wakes), `imprint`
  (footprints in snow, mud and sand), `vfx` (GPU particles, `.particle` effects, births by channel,
  grids and volumes, debugging particles), `navigation` (automatic navmesh, links, agents, crowds),
  `behavior` (AI minds, smart objects, perception, influence maps) and `shapes` (editable solids of
  a polygon and brush entities, splines of roads, paths and rivers, and meshes bent along a curve
  for rails, chains, pipes and ropes). Use when sculpting or painting terrain, scattering
  vegetation, making water, snow or particles, making enemies and NPCs walk and decide, bending a
  mesh along a spline, or changing any of those plugins.
---

# Mirai world

The plugins that fill a scene: the ground, what grows on it, water and effects, and the agents that
walk and think in it. They are ordinary plugins, with a `runtime/` and an `editor/` part and the
rules of [the plugin system](../mirai-plugins/SKILL.md). Layout, manifests and build:
[projects](../mirai-projects/references/projects.md). What a game writes against them:
[gameplay](../mirai-gameplay/SKILL.md).

## Map

- `vfx` (particles: layered `.particle` effects, presets, GPU pools and passes, surfaces and
  Vfx programs with surfaces, channels and grids, stages, volumes, distance culling, dynamic
  particle lights, animation span bridge):
  [format](references/vfx.md#format), [game](references/vfx.md#game),
  [particle lights](references/vfx.md#particle-lights),
  [animation spans](references/vfx.md#animation-spans),
  [surfaces and resources](references/vfx.md#surfaces-and-resources),
  [grids and stages](references/vfx.md#grids-and-stages),
  [world textures](references/vfx.md#world-textures),
  [volumes](references/vfx.md#volumes), [channels](references/vfx.md#channels),
  [UI effects](references/vfx.md#ui-effects), [culling](references/vfx.md#culling),
  [GPU pools and emitters](references/vfx.md#pools-and-emitters),
  [births and steps](references/vfx.md#births-and-steps),
  [Vfx programs](references/vfx.md#vfx-programs), [passes](references/vfx.md#passes),
  [distortion](references/vfx.md#distortion),
  [ribbons and trails](references/vfx.md#ribbons) and
  [mesh particles](references/vfx.md#mesh-particles)
- `vfx` in the editor (GPU effect preview, effects document, `Particle_Emitter` section,
  thumbnails, Particles card, `particle.*` methods):
  [Particle_Emitter section](references/vfx-editor.md#particle_emitter-section),
  [effect preview](references/vfx-editor.md#effect-preview),
  [particle document](references/vfx-editor.md#particle-document),
  [debugging](references/vfx-editor.md#debugging) (pool and rows read back, `vfx.nan`) and
  [thumbnails](references/vfx-editor.md#thumbnails)
- `fluids` (plane fluids on a `vfx` grid) is not part of the engine: it is installed from the
  catalog (<https://github.com/tomaszbk/mirai-fluids>); how `water` takes its waves:
  [what physics shows](references/water.md#what-physics-shows).
- `imprint` (snow, mud and sand that keep footprints and furrows: height clipmap on a `vfx` grid,
  stamps, displacement of the ground meshes as seen by rays):
  [the field](references/imprint.md#the-field), [stamps](references/imprint.md#stamps),
  [what is drawn](references/imprint.md#what-is-drawn) and [scene](references/imprint.md#scene)
- `water` (the `Fluid`s drawn as water: glass surface, `fog` medium, caustics, foam,
  splashes and wakes from physics): [appearance](references/water.md#appearance),
  [what physics shows](references/water.md#what-physics-shows),
  [sound](references/water.md#sound), [scene](references/water.md#scene) and
  [limits](references/water.md#limits)
- Waves (every model of a moving water surface and its source: Gerstner sum, wind sea, spectral
  ocean, detail trains, demo ripples, deform kinds):
  [overview](references/waves.md#overview), [Gerstner sum](references/waves.md#gerstner-sum),
  [wind sea](references/waves.md#wind-sea-pierson-moskowitz),
  [spectral ocean](references/waves.md#spectral-ocean),
  [detail trains](references/waves.md#detail-trains-and-caustics),
  [demo ripples](references/waves.md#demo-ripples),
  [deform kinds](references/waves.md#deform-ripple-and-wave) and
  [not implemented](references/waves.md#not-implemented)
- Oceanography (the mathematics of the water as the code evaluates it, with its sources and
  measurements): [testbed](references/oceanography.md#testbed),
  [data flow](references/oceanography.md#engine-data-flow),
  [decisions and measurements](references/oceanography.md#decisions-and-measurements),
  [sources](references/oceanography.md#sources),
  [the two surfaces](references/ocean-waves.md#the-two-surfaces),
  [the random field](references/ocean-waves.md#the-random-field-t-36-4243),
  [foam](references/ocean-waves.md#foam-t-45-accumulation-from-a),
  [spectra](references/ocean-spectra.md#from-a-frequency-spectrum-to-the-modes-of-a-grid),
  [spreading](references/ocean-spectra.md#directional-spreading),
  [Fresnel](references/ocean-optics.md#exact-fresnel-t-6162),
  [caustics](references/ocean-optics.md#caustics-t-721),
  [shafts](references/ocean-optics.md#sun-shafts-t-722) and
  [ripples of bodies](references/ocean-ripples.md#the-grid-and-its-step)
- `terrain` (format, chunks, material layers, levels of detail, holes, tool, in-game editing,
  residency): [source and chunks](references/terrain.md#entity-source-and-chunks),
  [volume with heightfield](references/terrain.md#joining-a-volume-with-a-heightfield),
  [format](references/terrain.md#canonical-format),
  [geometry and collision](references/terrain.md#geometry-and-collision),
  [materials and layers](references/terrain.md#materials-and-layers),
  [tool](references/terrain.md#tool), [API](references/terrain.md#api),
  [editing during Play](references/terrain.md#editing-during-play),
  [publishing and residency](references/terrain.md#jobs-publishing-and-residency) and
  [open worlds](references/terrain.md#limits-in-open-worlds)
  - Network edits and the `terrain_multiplayer` bridge: [network](references/terrain.md#network)
  - Material under the surface of a Volume (strata, veins, `terrain.interior`):
    [interior](references/terrain.md#volume-interior)
  - What digging removes (`Terrain_Digs`), the dust and the `terrain_debris` pieces and drops:
    [what digging leaves](references/terrain.md#what-digging-leaves)
  - The ground it gives `core.Ground_Queries` (foliage, navigation):
    [ground](references/terrain.md#ground)
  - Quadtree of a Heightfield and octree of a Volume, far nodes, coarse grid and piece budget:
    [tree](references/terrain.md#tree-and-nodes)
- `foliage` (sink of the cells a `Pcg_Graph` places: looks of mesh and prefab layers, per-cell
  batches, filler budgets and density-modulated impostor distances, octahedral impostors and
  canopy in rays, wind in the vertex hook, bending by `Foliage_Bender`, collision of every
  generated cell, picks and queries of instances, marks, promotion, GPU micro-scatter of
  `Micro` layers): [entity and looks](references/foliage.md#entity-and-looks),
  [drawing](references/foliage.md#drawing),
  [impostor and crown](references/foliage.md#far-impostor-and-crown),
  [micro scatter](references/foliage.md#micro-scatter-on-the-gpu),
  [wind](references/foliage.md#wind), [collision](references/foliage.md#collision),
  [take out, promote, mark](references/foliage.md#play-take-out-promote-mark) and
  [editor](references/foliage.md#editor)
- `navigation` (automatic navmesh per agent class, areas, obstacles, manual and generated links,
  agents, bodyless crowd walkers, link crossing, crowd, air and water volumes, `.navmesh`, `nav.*`):
  [meshes](references/navigation.md#meshes),
  [air and water volumes](references/navigation.md#air-and-water-volumes),
  [links](references/navigation.md#links), [agents](references/navigation.md#agents),
  [baking](references/navigation.md#baking) and
  [editor and API](references/navigation.md#editor-and-api)
  - Tiles per section, stitching, baking of each section and coarse graph:
    [sections](references/navigation.md#sections); agents that keep going far from the players
    (`scene.Roaming`, `Nav_Far`): [the far field](references/navigation.md#the-far-field)
- `behavior` (minds by name, enemies with minds, perception, smart objects, place queries,
  influence maps, `behavior.*`): [minds](references/behavior.md#minds),
  [enemies with minds](references/behavior.md#enemies-with-minds),
  [smart objects](references/behavior.md#smart-objects),
  [influence maps](references/behavior.md#influence-maps),
  [perception](references/behavior.md#perception), [places](references/behavior.md#places),
  [game steps](references/behavior.md#game-steps) and
  [API](references/behavior.md#api)
- The library under navigation and minds (A*, tiled navmesh, avoidance, the `Mind` loop and its
  actions): [minds](../mirai-std/references/ai.md#decisions-minds-mindodin) and
  [navigation](../mirai-std/references/ai.md#navigation) of `std/ai`
- `shapes` (editable solids of a polygon and brush entities saved as source, stamps and vertex
  edits, bevels of the rims of a polygon, the derived child with mesh and collider, static or
  dynamic; the ribbons of roads along a `volume.Spline` with a material; a mesh bent along a
  curve segment with `Bend` (rails, chains, pipes, ropes); the Shapes tool and `shapes.*`):
  [source and derived](references/shapes.md#source-and-derived),
  [static and dynamic](references/shapes.md#static-and-dynamic),
  [splines](references/shapes.md#splines), [bends](references/shapes.md#bends),
  [editing](references/shapes.md#editing) and [Shapes tool](references/shapes.md#shapes-tool)
- Using them from a game (volumes, mining and dig-and-break games, the demo):
  [gameplay](../mirai-gameplay/SKILL.md)

## Workflow

1. Open only the sections the Map names for the plugin.
2. Enable the plugin in `plugins` of `project.mirai`; its dependencies are enabled automatically and
   come earlier in the order.
3. Change its `runtime/` and `editor/` parts as
   [the plugin system](../mirai-plugins/SKILL.md#workflow) says, and update the demo project if it
   uses the plugin.
4. Generate the world and build and run the project that enables it ([verification](#verification)).

## Invariants

- The invariants of every plugin (single writer of its data, names prefixed with the plugin, an
  API that expresses intent) are in [the plugin system](../mirai-plugins/SKILL.md#invariants).
- Authoring geometry preview: immutable generated meshes and visual instances, with the same
  constructor as execution; it keeps identity and revision and frees the previous version after
  generating the new one. Confirming the source is a transaction, and what can be undone stays in
  a component or revisioned source. Runtime can publish resident chunks without a file and save
  on explicit request. Lifetimes: [terrain](references/terrain.md),
  [host](../mirai-core/references/host.md) and [preview](../mirai-editor/references/extensions.md).
- Terrain: two representations, Heightfield and Volume, and no third; a brush is an intent
  (`Brush_Kind`) that both take, and what is wrong with it is an error that says the fix.
- Content plugins meet each other through the `core` contracts, never through a bridge plugin:
  the ground (`core.Ground_Queries`, which terrain gives) and births of effects (`core.Births`,
  which vfx takes).
- AI over the network: the minds decide on the server.
- Navigation builds tiles from collision. Authored surface links keep their owners when toggled,
  and each agent has one navigation-owned corridor separate from its path status. One `Nav_Agent`
  component drives both `Character` bodies and bodyless crowd walkers (via shared `core.Motion`);
  do not add a separate `Nav_Walker`.
- Far-away simulation: automatic coarse simulation through the portal graph.
- Water: Gerstner waves.
- Particles: GPU particles remain un-indexed in the BVH and the light tree; their lights
  (`Particle_Light`, `Particle_Render.Light`) are written by the GPU into the renderer's dynamic
  lights ([particle lights](references/vfx.md#particle-lights)), never read back to the CPU,
  with zero cost when no effect gives them.
- **VFX pruned/unified surfaces (do not look for or reintroduce):** cross-emitter births use
  `core.Births` and `Particle_Channel` (no `Data_Channels`, `Particle_Reports` or GPU-to-GPU
  `Emitter` events); baked `.grid` caches and `Particle_Shape.Bones` do not exist (use
  `Particle_Grid` stages, `Particle_Volume` or bone sockets); mesh particles route by their
  material's `Alpha_Mode` (including `Additive`).

## Verification

- Types: `mirai check plugins/<n>/runtime` and `plugins/<n>/editor` of those affected. Editor
  parts need `-collection:plugins=<root>/plugins`.
- World: `mirai generate <project that enables the plugin>`, and build and run that project.
- Tests: `mirai test plugins/<n>/runtime` or `.../editor` with the cases of the Verification
  section of the plugin's reference: [terrain](references/terrain.md#verification),
  [foliage](references/foliage.md#verification),
  [navigation](references/navigation.md#verification),
  [behavior](references/behavior.md#verification), [vfx](references/vfx.md#verification),
  [vfx in the editor](references/vfx-editor.md#verification),
  [water](references/water.md#verification), [imprint](references/imprint.md#verification) and
  [shapes](references/shapes.md#verification).
- GPU: terrain uses `-define:TERRAIN_GPU=true`; the plugins that draw with shaders of their own,
  graphics validation.
- Before declaring a method available, generate and build the demo editor and check it with
  `engine.describe`. Discovery, order or validation of manifests:
  [project verification](../mirai-projects/SKILL.md#verification). Editor tools:
  [mirai-editor](../mirai-editor/SKILL.md#verification).
