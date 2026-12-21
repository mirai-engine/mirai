---
name: plugins
description: Write a plugin in a game project (runtime and editor parts, plugin.mirai manifest).
  Use for plugins/, dependencies, Create cards, bridges, development tools, plugins from git.
---

# Writing a plugin in a project

A plugin is a folder `plugins/<name>/` with libraries joined to the project world like `game/`;
use one for a reusable feature with its own data and editor tools, otherwise `game/`.

## Map

- New plugin, manifest, turning it on, components and requests: [recipe 1](#1-runtime-part).
- Own editor entries (Create cards, tools, panels, inspector):
  [editor-part.md](plugins/editor-part.md).
- Bridge between two plugins, tool for making the game, engine range: [recipe 2](#2-manifest-flags).
- From git or the catalog: `mirai plugin add <url|name>`, `list`, `catalog`, `update`, `remove`.
  Relative paths such as `./vendor/demo.bundle` start at the folder of `project.mirai`.
- What a plugin gives, of the engine or of the project, on or off: [recipe
  3](#3-what-a-plugin-gives).
- Replicated data: [networking](networking.md). Assets:
  [assets](assets.md).

Layout: `plugin.mirai`, `runtime/`, `editor/`, `shaders/`, `assets/`, `recipes/`; a part exists
only if `parts` names it (`Runtime`, `Editor`, `Shaders`, `Assets`, `Recipes`) and its folder
exists. Each subfolder with `.odin` sources (not `_test.odin`) is another package. `assets/` mounts
under `plugins/<name>/` and all of it ships; `recipes/` holds the scenes of one entity that Create
and a `preset` place, and never ships.

## 1. Runtime part
`plugins/heal/plugin.mirai`, then add `"heal"` to `plugins` in `project.mirai`:
```json
{"name": "heal", "version": "0.1.0", "dependencies": [], "parts": ["Runtime"]}
```

`plugins/heal/runtime/heal.odin` is `package heal`: the plugin owns its data and takes
[requests](core/wiring.md#request-ask-the-library-that-owns-the-data), here a `Heal_Requests` queue
storage and a proc `heal`.

The game does `import heal "project:plugins/heal/runtime"` and, in a `@(step="fixed")` taking
`^heal.Heal_Requests`, calls `heal.heal(requests, target, 25)`. Components show in the inspector
and scenes by reflection. Check: `mirai generate`, `mirai check plugins/heal/runtime`.

## 2. Manifest flags

- `"automatic": true`: needs `dependencies`; active when all are, no project names it.
- `"development": true`: only in the editor and Play; a shipped game using it fails to build.
- `"engine": {"min": "0.1", "max": "0.1"}`: engine versions it works with; an empty end is open.

## 3. What a plugin gives

No editor needs to be open, and none of it is a list kept by hand: it is read from the manifests,
the sources of the plugins and the running game.

```
mirai rpc --project . describe --search water   # what says it, with the plugins that are off
mirai rpc --project . describe water            # one plugin
mirai rpc --project . project.set plugins.water=true
```

- `--search` lists the methods, components and presets the project has that say the words, then
  the plugins that are off with the components of theirs that do.
- `describe <plugin>` says whether it is active and why (`project.mirai` names it, another needs
  it) or the `project.set` that turns it on and what comes with it; the components it gives, with
  their rows in the open scene; its presets, which `scene.write` takes as `preset`; with an editor
  open, what its loop functions cost per frame and its problems (`<plugin>.<cause>`).
- An active plugin whose components have no rows has nothing to do: add one with `scene.write`.
- After turning it on: `mirai scene check`, then `engine.diagnostics` for its problems.

## Pitfalls

- Select the features the game needs directly. Their dependencies and integrations follow
  automatically. The picker and `project.get` show your choices. If a feature is missing, use
  `mirai rpc --project . project.get detail=true` to see all plugins and their activation state.
- A scene skips the components of inactive plugins.
- A plugin imports only itself, its `dependencies` and theirs; others are rejected.
- A component declared in `editor/` lives in the editor world and is gone in Play.
- A library step runs in the `game` loop; `loops="game editor"` adds the editor.
