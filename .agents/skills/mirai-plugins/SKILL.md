---
name: mirai-plugins
description: The Mirai plugin system - manifests (`plugin.mirai`), the runtime and editor parts,
  dependencies and order, plugins from git and the catalog (`cook/install`, `mirai plugin`) - and
  the tool, physics add-on and renderer plugins `paint`, `physics_cache`, `ragdoll`, `playtest`,
  `previews`, `tracy`, `ui_inspector`, `instruments`, `prompts_kenney`, `decals`, `deform`, `cloth`,
  `hair_strands`, `monitors`, `portals` (also mirrors), `fog`, `fsr`, `metalfx` and `lens`.
  Use when creating, changing, splitting, installing or publishing a plugin, when a plugin must
  extend the engine or integrate with the project world, or when working on one of those plugins.
  The plugins of terrain, vegetation, water, particles, navigation and AI are in `mirai-world`.
---

# Mirai plugins

A plugin is a folder with libraries: the game's (`runtime/`) and, if it wants its own tools, an
editor package (`editor/`). There is no plugin registry: the generator
([core](../mirai-core/SKILL.md)) reads the attributes of its packages and joins them to the
project world. Layout, manifests and build:
[projects](../mirai-projects/references/projects.md). Editor and its extensions:
[the editor skill](../mirai-editor/SKILL.md).

## Map

- Shape, parts, dependencies, build and list of first-party plugins:
  [shape](references/plugins.md#shape),
  [what each part does](references/plugins.md#what-each-part-does),
  [dependencies and compatibility](references/plugins.md#dependencies-and-compatibility),
  [first-party plugins](references/plugins.md#first-party-plugins) and
  [changing a plugin](references/plugins.md#changing-a-plugin)
- Plugins from other repositories (`mirai plugin`, `cook/install`, companions, the
  `mirai-engine/mirai-plugins` catalog):
  [git plugins](references/plugins.md#git-plugins-and-catalog); publishing one in the catalog:
  [workflow](#publish-a-plugin-in-the-catalog)
- World content (`terrain`, `foliage`, `water`, `imprint`, `vfx`, `navigation`, `behavior`,
  `shapes` and their bridges): [mirai-world](../mirai-world/SKILL.md)
- `paint` (vertex color brush, `paint.*`): [plugins.md#paint](references/plugins.md#paint)
- `previews` (animation documents, animation and skeleton thumbnails; isolated `animation.capture` —
  use Play `capture` filmstrips + `debug` for live locomotion per
  [debugging cheatsheet](../mirai-agent-api/SKILL.md#debugging-and-verification-cheatsheet)):
  [animation document](references/previews.md#animation-document),
  [thumbnails](references/previews.md#animation-thumbnails),
  [capture](references/previews.md#animation-capture) and
  [sound documents](references/previews.md#sound-documents)
- `animation_physics` (automatic bridge of `animation` and `locomotion`: the mode, velocity and
  request of each `Character` feed the motion matching of its `Animation`):
  [locomotion](../mirai-animation/references/animation.md#locomotion-by-motion-matching)
- `unreal` and its `unreal_*` bridges (import Unreal packages and maps in the editor) are not part
  of the engine: they are installed from the catalog (`mirai plugin add unreal`) and a project
  needs them only while importing
  ([into a project](../mirai-imports/references/imports.md#into-a-project)); code and
  documentation in <https://github.com/tomaszbk/mirai-unreal>
- `streaming` (loading of `Spatial` sections by proximity and what crosses sections):
  [libraries](../mirai-gameplay/references/libraries.md#plugin-streaming)
- `physics_cache` (portable recording, `Geometry_Playback`):
  [recording](references/physics-cache.md#recording),
  [relation with animation](references/physics-cache.md#relation-with-animation) and
  [playback](references/physics-cache.md#playback)
- `ragdoll` (components and `ragdoll.setup`): [components](references/ragdoll.md#components),
  [setup by API](references/ragdoll.md#setup-by-api),
  [state and errors](references/ragdoll.md#state-and-errors) and
  [order and memory](references/ragdoll.md#order-and-memory)
- `instruments` (style-driven game UI gauges, compass, scale, radar, waveform, progress ring
  and status light): [binding and painting](references/instruments.md#binding-and-painting)
- `ui_inspector` (`.ui` document, paths and the `ui.*` API):
  [document](references/ui-inspector.md#document), [paths](references/ui-inspector.md#paths),
  [API](references/ui-inspector.md#api) and
  [document bar](references/ui-inspector.md#document-bar)
- `playtest` (`play.observe`, `play.qa.*`, `play.explore`, `play.audit` and
  `.claude/agents/playtester.md`): [plugins.md](references/plugins.md#first-party-plugins) and
  [debugging cheatsheet](../mirai-agent-api/SKILL.md#debugging-and-verification-cheatsheet)
- `tracy` (development, client in Odin):
  [Tracy at runtime](references/profiling.md#tracy-runtime)
- `decals`, `deform`, `cloth`, `hair_strands`, `monitors`, `portals` (portals and mirrors), `fog`,
  `fsr`, `metalfx`, `lens` and plugins that extend the renderer:
  [decals](references/render-plugins.md#decals), [deform](references/render-plugins.md#deform),
  [cloth](references/render-plugins.md#cloth),
  [hair_strands](references/render-plugins.md#hair-strands),
  [monitors](references/render-plugins.md#monitors), [portals and
  mirrors](references/render-plugins.md#portals), [fog](references/render-plugins.md#fog),
  [fsr](references/render-plugins.md#fsr), [metalfx](references/render-plugins.md#metalfx) and
  [renderer extensions](../mirai-rendering/references/views.md#extension-stages)
- `prompts_kenney` (Kenney prompt pack and how it is regenerated):
  [plugins.md](references/plugins.md#first-party-plugins)
- `abilities` (attacks, combos, dashes and reactions as rows of game data: sheets with timeline
  windows, cancel rules, statuses, attributes and effects; `abilities.*`):
  [abilities skill](../mirai-abilities/SKILL.md)
- `animation` (clips, motion matching, rigs, morphs, actions, authoring and its API):
  [animation skill](../mirai-animation/SKILL.md)
- `lens` (depth of field, motion blur, bloom, vignette, distortion and aberration; settings per
  camera and per volume, consistent with exposure): [lens](references/render-plugins.md#lens)

## Workflow

1. Create the manifest and the folders according to
   [project manifests](../mirai-projects/references/projects.md#manifests).
2. `runtime/` is a library like `game/`: `@(component)` components, `@(storage)` storages and
   `@(step=...)` functions over `core`, `host` and the `engine/*` libraries. It is the only part
   of the plugin that reaches the game. Import paths:
   [what each part does](references/plugins.md#what-each-part-does).
3. `editor/` is a library with the same attributes, but its types and functions live in `Editor`
   and run in the editor loop. It can import its own `runtime/` for the layout of its components.
4. Enable it in `plugins` of `project.mirai`; its dependencies are enabled automatically and come
   earlier in the order.
5. For a [Git plugin](references/plugins.md#git-plugins-and-catalog), keep the source pin in
   `project.mirai`. Verify a clean install from a different working directory.

### Publish a plugin in the catalog

1. Put `plugin.mirai`, licenses, data and any companions in the plugin repository.
2. Run `mirai plugin check <folder>`, then add the URL to a clean project and build its editor.
3. For a public listing, follow the [catalog](https://github.com/mirai-engine/mirai-plugins)
   README. The PR contains the plugin's JSON entry and optional icon. Later versions come from
   the plugin repository through `mirai plugin update`.

## Invariants

- The exclusion of the editor part is checked in the
  [project verification](../mirai-projects/SKILL.md#verification).
- A plugin library is the only writer of its own data. To move something owned by another
  library, send a request (`core.place`, `phys.set_velocity`, `destruct.damage`); if it owns a
  shared row it declares `locks`.
- Two types with the same name in different packages are legal (the world field carries the
  package in front), but the names of functions and of types used in scenes must be unambiguous:
  prefix with the plugin.
- When changing a first-party plugin, update the demo project if it uses it.
- The authoring and control API expresses intent with names and defaults. Resolve handles and
  indices inside the plugin, separate influence goals from activation, and publish solver details
  only through optional inspection (example: [animation](../mirai-animation/SKILL.md)).

## Verification

- Types: `mirai check plugins/<n>/runtime` and `plugins/<n>/editor` of those affected. Editor
  parts need `-collection:plugins=<root>/plugins`.
- World: `mirai generate <project that enables the plugin>`, and build and run that project.
- Tests: `mirai test plugins/<n>/runtime` or `.../editor` with the cases of the Verification
  section of the area's reference (see Map).
- Installer changes: `mirai test cook/install --no-gpu` and a clean `mirai plugin sync --project P`.
- GPU: skinning and render plugins, graphics validation.
- Discovery, order or validation of manifests:
  [project verification](../mirai-projects/SKILL.md#verification). Editor tools:
  [mirai-editor](../mirai-editor/SKILL.md#verification).
- Verify new methods with `mirai rpc describe <method> --project P` in a project with the plugin.
