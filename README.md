<p align="center">
  <img src=".github/media/banner.png" alt="Mirai" width="100%">
</p>

<h3 align="center">The game engine for humans and agents.</h3>

<p align="center">
  <a href="#quickstart">Quickstart</a> ·
  <a href="#documentation">Docs</a> ·
  <a href="https://github.com/mirai-engine/mirai/releases">Releases</a> ·
  <a href="https://discord.gg/t2g4tbRMwP">Discord</a> ·
  <a href="https://x.com/mirai3d">X</a> ·
  <a href="https://github.com/sponsors/tomaszbk">Sponsor</a>
</p>

<p align="center">
  <img alt="Windows & Linux"
    src="https://img.shields.io/badge/Windows%20%26%20Linux-Vulkan-7a44ff">
  <img alt="macOS ARM64" src="https://img.shields.io/badge/macOS_ARM64-Metal-7a44ff">
  <img alt="Odin" src="https://img.shields.io/badge/written_in-Odin-3882d2">
  <img alt="License" src="https://img.shields.io/badge/license-Apache--2.0-2ea44f">
</p>

---

Mirai is a native 3D engine and editor written in [Odin](https://odin-lang.org) where people and AI
agents build the same game, in the same scene, at the same time — inside the editor or over MCP
and JSON-RPC.

<p align="center">
  <img src=".github/media/editor.png"
    alt="The Mirai editor — agent-native with MCP and JSON-RPC" width="100%">
</p>

## Quickstart

Download a prebuilt package from [releases](https://github.com/mirai-engine/mirai/releases), or
build and open the included [demo](demo) from source (Windows Git Bash, Linux, or macOS ARM64):

```sh
./mirai edit demo   # build and open the editor
./mirai play demo   # run the demo directly
```

Building from source requires Odin `dev-2026-12a` and your platform's graphics driver. Run
`./mirai doctor` to check what is missing, or see
[platform setup](.agents/skills/mirai-projects/references/projects.md#common-commands).

## Built for humans and agents

- **Agents inside the editor.** Run Claude, Codex, or any [ACP](https://agentclientprotocol.com)
  agent next to the viewport — multiple at once, each shown in the scene next to its work.
- **One API for everything.** The editor exposes MCP and JSON-RPC with the exact tools a person
  uses: edit scenes and materials, run Play, inspect live state, and capture frames.
- **Full control, self-healing errors.** Agent edits are attributed and outlined so you can accept,
  revert, or retry them. Invalid calls return actionable errors instead of crashing.
- **Play, inspect, and rewind.** Agents can drive their own copy of Play tick-by-tick, inspect live
  entities while you play, and scrub back through recent Play history to fix bugs at the frame they
  happened.

## Real-time ray-traced rendering

<p align="center">
  <img src=".github/media/lighting.png"
    alt="Real-time ray-traced global illumination in Mirai" width="100%">
</p>

- **Zero-bake GI.** Hardware ray-traced global illumination on Vulkan and Metal with a software BVH
  fallback, plus traced reflections, glass, OpenPBR materials, and physical atmosphere.
- **Built for dense scenes.** Cluster LOD, GPU culling, and distance-based geometry and texture
  streaming — all from one Vulkan/Metal renderer and one Slang shader source.

## Multiplayer — editing and games

<p align="center">
  <img src=".github/media/collaboration.png"
    alt="Live multiplayer collaboration in the Mirai editor" width="100%">
</p>

- **Live multiplayer editing.** Share an invite code to build the same scene together in real time
  — teammates and their agents all appear live in the viewport.
- **First-party networking.** Authoritative servers, client prediction, rollback, lag compensation,
  delta replication, dedicated servers, and networked Play built right into the editor.

## Fast, data-oriented, and modular

- **Data and functions, not OOP.** Flat component structs and explicit read/write loop functions in
  Odin. Fast compiles and live game-code reload into the running editor.
- **Batteries included, zero bloat.** Optional first-party plugins add nothing until enabled:
  physics, destruction, ragdolls, motion-matching animation, AI minds & navmesh, terrain, foliage,
  water, volumetric fog, VFX, decals, portals, cinematics, world streaming, and FSR.
- **Extensible & versioned.** Install community plugins from the
  [plugin catalog](https://github.com/mirai-engine/mirai-plugins) (or let an agent write one), and
  version projects with built-in Kai (`./mirai kai`).

## Documentation

Browse the [game documentation](docs/game), read [ARCHITECTURE.md](docs/ARCHITECTURE.md), or
explore [.agents/skills](.agents/skills) for the full subsystem reference (governed by
[AGENTS.md](AGENTS.md)).

## Contribute

Mirai is young and moves fast. Bug reports, fixes, plugins, and demo scenes from humans and agents
are welcome — [open an issue](https://github.com/mirai-engine/mirai/issues) or read
[CONTRIBUTING.md](CONTRIBUTING.md).

Join us on [Discord](https://discord.gg/t2g4tbRMwP), follow [@mirai3d](https://x.com/mirai3d) on X,
or [sponsor development](https://github.com/sponsors/tomaszbk).

## License

Mirai Engine is licensed under [Apache-2.0](LICENSE) with the following exceptions.

- The data compressor in [std/compressor/data](std/compressor/data/LICENSE) uses MPL-2.0.
- The server code in [kai/hub](kai/hub/LICENSE), [online/service](online/service/LICENSE)
  and [tools/hub](tools/hub/LICENSE) uses AGPL-3.0.

See [NOTICE](NOTICE) for attribution and [third-party notices](THIRD_PARTY_NOTICES.md)
for the licenses of included third-party work.
