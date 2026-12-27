---
name: mirai-plugins
description: Create, split, install or publish a Mirai plugin (`plugin.mirai`, git plugins,
  catalog), and work on decals, cloth, hair cards, portals, mirrors, monitors, fog, fsr, metalfx,
  lens, meshblend, deform, paint, ragdoll, physics_cache, playtest, previews, ui_inspector,
  instruments, tracy. World plugins are in mirai-world.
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
- Tools: [`paint`](references/plugins.md#paint); `previews` with its
  [animation document](references/previews.md#animation-document),
  [thumbnails](references/previews.md#animation-thumbnails),
  [capture](references/previews.md#animation-capture) and
  [sound documents](references/previews.md#sound-documents); `ui_inspector` with its
  [document](references/ui-inspector.md#document), [paths](references/ui-inspector.md#paths),
  [API](references/ui-inspector.md#api) and [bar](references/ui-inspector.md#document-bar);
  [`tracy`](references/profiling.md#tracy-runtime); `playtest`, in the
  [debugging cheatsheet](../mirai-agent-api/SKILL.md#debugging-and-verification-cheatsheet).
- `physics_cache`: [recording](references/physics-cache.md#recording),
  [playback](references/physics-cache.md#playback) and
  [relation with animation](references/physics-cache.md#relation-with-animation).
- `ragdoll`: [components](references/ragdoll.md#components),
  [setup by API](references/ragdoll.md#setup-by-api),
  [state and errors](references/ragdoll.md#state-and-errors) and
  [order and memory](references/ragdoll.md#order-and-memory).
- `instruments`, gauges and displays for game UI:
  [binding and painting](references/instruments.md#binding-and-painting).
- Renderer plugins: [decals](references/render-plugins.md#decals),
  [deform](references/render-plugins.md#deform), [cloth](references/render-plugins.md#cloth),
  [hair_fiber](references/render-plugins.md#hair-cards),
  [monitors](references/render-plugins.md#monitors),
  [portals and mirrors](references/render-plugins.md#portals),
  [meshblend](references/render-plugins.md#meshblend) for lit color at mesh contacts,
  [fog](references/render-plugins.md#fog), [fsr](references/render-plugins.md#fsr),
  [metalfx](references/render-plugins.md#metalfx), [lens](references/render-plugins.md#lens) and
  [renderer extensions](../mirai-rendering/references/views.md#extension-stages).
- With a skill of their own: [abilities](../mirai-abilities/SKILL.md),
  [animation](../mirai-animation/SKILL.md) and its bridge with characters, `animation_physics`
  ([locomotion](../mirai-animation/references/animation.md#locomotion-by-motion-matching)), and
  [streaming](../mirai-gameplay/references/libraries.md#plugin-streaming).
- `unreal` (imports Unreal packages and maps) is outside the engine: `mirai plugin add unreal`,
  needed only while importing ([into a
  project](../mirai-imports/references/imports.md#into-a-project)). Its code and documentation are
  in <https://github.com/tomaszbk/mirai-unreal>.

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
