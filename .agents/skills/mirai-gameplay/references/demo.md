# The demo project and the templates

## Templates

`mirai new --list` shows them, `mirai new my_game --template game` makes a project and
`mirai content my_game` runs its generator of content.

- **`empty`**: one component, one step, one action, a plugin and a Surface shader.
- **`game`**: playable, with a physics character, a wall that breaks, UI, audio, saves and
  networking ([README](../../../../templates/game/README.md)).
- **`third_person`**: a small level from start to star, with a robot, guards, platforms, checkpoints
  and saves ([README](../../../../templates/third_person/README.md)).
- All carry `AGENTS.md`, `.mcp.json` and the hook for
  [external agents](../../mirai-editor/references/ai-tasks.md#agents-outside-the-editor).

## Demo

[`demo/`](../../../../demo) starts in `control/control.scene`. Look here for an example of:

| Scene (`demo/assets`) | Shows |
| --- | --- |
| `control` | Person and AI dog, changing body (Tab), view (V) and camera mode (C), aim, a [cinematic](cinematics.md) intro |
| `ai` | [AI arenas](#ai-arenas) |
| `gallery/main` | GI, materials, imports, a door |
| `showcase`, `interface` | HUD, world panels, menus, inventory, dialogue |
| `destruction`, `dig` | Walls that break; digging, dust, pieces and ore |
| `physics_gallery`, `vfx_gallery` | Stations of physics and of effects |
| `fluid_gallery` | [Fluid media](../../mirai-world/references/fluid-media.md) in vessels at their temperatures, probes that float or sink by real densities, live labels; SF6 poured under a foil boat (`Fluid_Vessel.pour`); a pour of water in pulses (`Gallery_Pour`); OpenFOAM's damBreak and sloshingTank2D (`Gallery_Roller`); pits of CO₂ and SF6 with pink noise and a singer of Fant's vowels (`Vocal_Tract`); rooms whose reverb rays measure; a shaking table (`Fluid_Motion.Mechanical`, `Shallow`, `Vof`); G opens the panel (`fluid_gallery.odin`, `gallery_panel.odin`) |
| `ocean`, `raft_oceanography` | [Water](../../mirai-world/references/water.md), buoyancy, swimming, the [lab of waves](../../mirai-world/references/waves.md#demo) (L) |
| `animation_gallery` | [Animation gallery](animation-gallery.md) with [rigs](../../mirai-animation/references/animation-rigs.md) and [morphs](../../mirai-animation/references/animation.md#morph-targets) |
| `forest`, `foliage_extreme` | Procedural foliage |
| `lights`, `church`, `horror` | Many lights, volumetric fog and stained glass, switches and a flashlight |
| `portals`, `monitors`, `decals`, `deform` | [Render plugins](../../mirai-plugins/references/render-plugins.md#verification); `portal_chamber` is a whole puzzle |

Two local players: `mirai play --players 2`. There is no network code in the demo:
`@(component,replicated)`, seats and `spawn` do it
([multiplayer](../../mirai-networking/references/multiplayer.md)).

## AI arenas

`AI_Arena` (`demo/game/ai_arena.odin`) builds in Play agents driven by
[minds](../../mirai-world/references/behavior.md#enemies-with-minds): a horde with waves and attack
tokens, squads that take cover, a boss with phases, flying drones, patrols that use links and smart
objects, and blind listeners.

## Game data

Examples of [`.records`](../../mirai-core/references/core.md#game-data): `Item`, `Dialogue_Line` and
`Dialogue_Choice` in `interface_demo.odin`, and `Horde_Wave` in `ai_arena.odin`.

## Portal game

`portals/portal_chamber.scene` with `demo/game/portal_game.odin`: a gun that shoots two portals, a
cube to carry through them, buttons, a pit and a grill that clears them. `portal_links` is the only
writer of `Portal`.

## Generated content

Scenes, prefabs, materials, particles, records and `.ui` are edited with the editor or the CLI. The
rest comes from `demo/tools/content/main.odin`:

```sh
mirai content demo
# One part: --physics-only, --features-only, --interface-only, --dig-only or --animation-only
mirai content demo -- --physics-only
```

- It is deterministic: a second run writes nothing and `git status demo/assets` stays clean.
- Imported files sit beside their source
  ([identity](../../mirai-imports/references/imports.md#identity-and-reimport),
  [cache](../../mirai-imports/references/imports.md#import-cache)).
- Blockout is made of `shapes` Solids with a `Collider`
  ([shapes](../../mirai-world/references/shapes.md)).
- Exposure is that of a `View_Volume` per scene; no camera of the demo carries one.

## Verification

```sh
mirai check demo/game -collection:plugins=plugins
mirai check demo
mirai play demo --headless --validation --frames 64 --capture bin/play-demo.png
mirai play demo --server --no-gpu --until-empty
mirai play demo --connect 127.0.0.1:27500 --headless --players 1 --frames 600 \
  --capture bin/play-client.png
```

Tests of the game are `demo/game/*_test.odin`; scenarios, `demo/tests/scenarios`.
