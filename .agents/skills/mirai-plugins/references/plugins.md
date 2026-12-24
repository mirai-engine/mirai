# Plugins

## Shape

```text
plugins/<name>/
  plugin.mirai     manifest
  runtime/         game library: components, storages and world functions; each
                   subfolder with sources is another package of the same library
  editor/          editor package: tools, panels and editor-only data
  shaders/         Slang Surface and PostProcess programs; stages and hooks of a render extension
  assets/          assets that the plugin code refers to
  recipes/         presets shown in Create
  plugins/         only in a project plugin: its companions, plugins with the same shape
```

Location, validation and order:
[the project package](../../mirai-projects/references/projects.md#the-project-package). `after` and
`before` name only functions of dependencies
([order](../../mirai-core/references/generator.md#order)), so between plugins that do not depend on
each other the stage orders them.

## What each part does

- **`runtime/`** (`plugins:<n>/runtime` in the engine, `project:plugins/<n>/runtime` in a project)
  goes to the world, in game and editor.
- **`editor/`** goes to `Editor` only; it can import its `runtime/` and `mirai:editor`.
- **`shaders/`** is not imported: it feeds the project's shader generation and the
  [render extensions](render-plugins.md). Program names are unique across engine, project and
  plugins.
- **`assets/`** mounts under `plugins/<n>/`. With a `Runtime` part all of it is cooked, because the
  code names what no scene does.

Rules:

- A scene that uses a plugin's component needs it enabled. If it is not, the scene opens, counts the
  table as `unknown` and keeps its data when saved.
- What lasts between editing and Play lives in `World`. The generator rejects editor code in the
  `game` loop.
- **Type tables.** Each library has its own: the engine cannot find with `type_info_of` the `typeid`
  of a plugin's type. A `typeid` crosses libraries only to be compared; what the engine walks by
  reflection it receives as `^runtime.Type_Info`. Tests compile everything into one binary and do
  not show this: it appears only in the project's editor.
- A `development` plugin never enters a shipped game; a game that reaches it does not compile.
- Building: [plugin libraries](../../mirai-projects/references/projects.md#plugin-libraries).

## Dependencies and compatibility

- A plugin imports only its `dependencies` and theirs
  ([manifests](../../mirai-projects/references/projects.md#manifests)); the generator names the one
  to declare. Its tests may also import its `test_dependencies`.
- A plugin that only joins two others is `automatic`: it is enabled when both are there, and neither
  knows the other. Make a bridge only when folding it into either side would add a dependency. What
  two plugins share through a `core` contract (`core.World_Queries`, `core.Ground_Queries`,
  `core.Births`, `replicated="object"`) needs none
  ([core](../../mirai-core/references/core.md#ground)).
- `mirai rpc describe <plugin>` says why one is active.
- An incompatible engine change raises the version and the range of the first-party plugins
  together.

## Git plugins and catalog

Each source in `project.mirai` pins a repository and commit, installed under `plugins/<name>/` and
ignored by the project's version control. It may include one level of companions under its own
`plugins/`, with the same pin.

- Import a companion as `project:plugins/<name>/plugins/<companion>/...`.
- `mirai plugin add <url|name>` takes a repository, a Git bundle or a catalog name. Relative paths
  start at `project.mirai`; keep a bundle outside the ignored checkout. Private remotes use the
  machine's credential helper.
- Installing validates the manifest, parts, engine range and absence of links before moving anything
  into place, and runs no plugin code. A failed addition or update goes back.
- `mirai plugin sync` restores the pins; Build, Edit and Play check them. It keeps local edits.
  `update` moves the pin (`--ref R`); it and `remove` need a clean checkout.

The **catalog** (`project.CATALOG_URL`) has one file per plugin, `plugins/<name>.json`, and an
optional `<name>.png`. Its CI validates each PR
([publishing](../SKILL.md#publish-a-plugin-in-the-catalog)). An invalid file leaves the whole
catalog unread, and the error names it.

## First-party plugins

`plugin.mirai` gives parts and dependencies; `demo/project.mirai`, those the demo enables. How an
`editor/` adds tools: [editor extensions](../../mirai-editor/references/extensions.md).

| Plugin | What it is |
| --- | --- |
| `physics`, `locomotion`, `destruct` | Solver, characters and destruction ([physics](../../mirai-physics/SKILL.md)). |
| `vehicles` | Bodies that steer themselves ([vehicles](../../../../docs/game/character/vehicles.md)). |
| `multiplayer` | Game network and networked Play, without physics ([multiplayer](../../mirai-networking/references/multiplayer.md)). |
| `terrain`, `foliage`, `water`, `vfx`, `imprint`, `navigation`, `behavior`, `shapes` | World content ([mirai-world](../../mirai-world/SKILL.md)). |
| `fluid_media` | What a `Fluid` is made of: a medium of a records table at a temperature and a pressure, and the properties that follow ([fluid media](../../mirai-world/references/fluid-media.md)). Create > Fluids places vessels holding a substance. |
| `abilities` | Attacks and reactions as game data ([abilities](../../mirai-abilities/SKILL.md)). |
| `animation` | Clips, motion matching, rigs ([animation](../../mirai-animation/SKILL.md)). |
| `inventory` | Stacks, equipment, atomic transfers and crafting ([inventory](../../../../docs/game/core/inventory.md)). |
| `spawn`, `spawn_physics` | Where players appear ([spawn points](../../mirai-gameplay/references/control.md#spawn-points)). |
| `cinematics` | Shots and staged actions ([cinematics](../../mirai-gameplay/references/cinematics.md)). |
| `ragdoll`, `physics_cache` | [Ragdolls](ragdoll.md) and [recorded geometry](physics-cache.md#recording). |
| `decals`, `deform`, `cloth`, `hair_fiber`, `monitors`, `portals`, `fog`, `fsr`, `metalfx`, `lens` | [Render plugins](render-plugins.md). |
| `previews`, `ui_inspector` | [Animation and sound](previews.md) and [`.ui`](ui-inspector.md) documents. |
| `echo` | The echo of a bus, given in `Bus_Echoes` ([bus effects](../../mirai-platform/references/audio.md#buses)). |
| `paint` | Vertex colors per entity ([paint](#paint)). |
| `prompts_kenney` | CC0 prompts for keyboard, mouse, Xbox and PlayStation. After changing its images run `mirai import plugins/prompts_kenney/assets/kenney.prompts.json` ([prompts](../../mirai-imports/references/imports.md#prompts)). |
| `playtest` | Development: `play.observe`, the monitors of `play.qa.*` and the bot of `play.explore`, over the ticks the API runs ([runs](../../mirai-editor/references/extensions.md#runs-the-api-drives)). MCP does not list it; use `call`. |
| `tracy` | Development: client of the Tracy GUI ([profiling](profiling.md)). |

- **Automatic bridges**: `abilities_multiplayer` (lag compensation,
  [abilities](../../mirai-abilities/references/abilities.md#network)), `destruct_multiplayer`,
  `physics_cache_destruct`, `terrain_multiplayer`
  ([terrain](../../mirai-world/references/terrain.md#network)) and `spawn_physics`, among others:
  the names say what they join.
- `fluids` and `unreal` are outside the engine and come from the catalog.

## Paint

- `Painted{colors}` names a `.paint` with one color per vertex of the mesh the entity shows. The
  mesh stays shared and untouched. Colors for another number of vertices are not shown and reported
  as `paint.mismatch`.
- The brush (**B**) writes the `.paint` as part of the undo step of the stroke. Passing twice in one
  stroke paints once.
- After reimporting the mesh, each vertex takes the color of the nearest painted position.
- `paint.stroke` and `paint.clear` do the same by API
  ([methods](../../mirai-agent-api/references/methods.md#painting-and-shapes)), without touching the
  user's tool.

## Changing a plugin

- Decide how it publishes its authoring changes: a file and a reload, or immutable generated
  resources. The component keeps the identity and revision of its source.
- Derived fields carry `transient`; those that must not travel over the network, `local`.
- Test with `mirai generate demo`, `mirai check` on each part and its focal tests. Pointer strokes
  need an interactive check.
