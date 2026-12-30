---
name: ship
description: Build, play, capture and ship a Mirai game - mirai play, build game, build server,
  package, headless runs, --capture, --input scripts, window, display and graphics settings.
---

# Game ship

In the editor, open **Kai > Game Release** and check the platforms to build. The panel
shows the pending download before you start. Selecting a platform downloads nothing.
Choose **Build All** or **Build**, then **Open Folder** for the local games. Choose
**Private** or **Public** and **Publish Game** to release the selected games together.
**Update Game** retains omitted platforms only if their signed revision matches.
Select all platforms to replace an older revision. A local build never publishes.

If the project uses Kai, build first so generated shader bindings are up to date. Commit or
discard pending changes before publishing. A local commit is enough. You can still build with
changes or without Kai. Mirai verifies game inputs and packages before uploading.

Run commands from your project folder. `mirai doctor .` checks the setup and suggests fixes.

## Map

- Which command, and which is fast: [Commands](#commands).
- Run the game headless, take a picture, press keys and click: [player.md](ship/player.md).
- Graphics quality, window mode and size, which display, where each setting is stored:
  [settings.md](ship/settings.md).
- A gameplay test that runs in CI: `mirai play test .` ([testing](testing.md)).
- Servers, `--server` and `--connect`: [networking](networking.md).
- An asset missing from the built game: [assets](assets.md).

## Commands

| Command | What it is for |
| --- | --- |
| `mirai check` | checks code and settings against generated layouts |
| `mirai generate .` | the generator's errors (attributes, parameters, order), no build |
| `mirai play .` | compile the project, run it from its folder: iterate with this |
| `mirai play test . [name]` | run `tests/scenarios` in a headless editor, exit 1 on a failure |
| `mirai edit .` | the editor, to author scenes and use Play |
| `mirai build editor .` | the editor's library without opening it |
| `mirai build game . [--out dir]` | the game at `-o:minimal`, whole: what the built game lacks |
| `mirai build game . --release --no-cook` | compile and link only, no assets |
| `mirai build game . --release [--out dir]` | the game you ship: slow |
| `mirai build game . --target all` | build for Linux x64, Windows x64 and macOS ARM64 |
| `mirai release publish` | build and publish the three platforms together in Kai |
| `mirai release remove GAME_ID` | take the game out of the server and free its room |
| `mirai build server . [--out dir]` | a dedicated server folder, run with `--dedicated` |
| `mirai package play [--target all] --out dir` | assembles Mirai Play with Explore, Friends, Account and Settings, without development tools |
| `mirai package engine [--target all] --out dir` | assembles the engine itself as an installed engine |

- `--target all` creates `linux_x86_64`, `windows_x86_64` and `darwin_arm64` under `.mirai/ship`
  or your `--out` folder. Use one of these names in place of `all` for a single platform.
  For two platforms use a comma-separated list, such as `--target windows_x86_64,darwin_arm64`.
  The first portable build downloads the common linker and selected runtimes. Matching
  downloads are reused offline across installed engine versions. A source checkout prepares
  libraries locally. Test on each destination OS. The macOS executable has an ad hoc signature.
- Every command builds in dev (`-o:minimal`) unless `--release` is given, which compiles the
  project at the `build.optimization` of `project.mirai`. Both packages use `--release`.
- `play` compiles the project and reads assets and shaders from the project: nothing is cooked,
  so it starts fast.
- `build game` generates the shaders, cooks the assets that every scene, the asset paths the
  game code writes and `cook.mirai` reach and writes `.mirai/game` (or `--out`): the
  executable, `project.mirai`, `settings.mirai`, `assets/` and `shaders/`. It alone shows what
  the built game lacks.
- `build server` is the same executable without what is only seen or heard; run it with
  `--dedicated` (no window, renderer or local players).
- `package` belongs to the engine's own checkout and release; a game never runs it. A game is
  shipped by `build game --release`, whose folder runs on its own (SDL3 included where the system
  lacks it).
- An open editor session loads code changes with `build.start` and plays with `play.start`: the
  fastest loop while you author.

## Pitfalls that fail silently

- An asset only code names works in `mirai play` and is missing from `build game` unless it is
  a [root](assets.md#reference). Build before delivering.
- Art sources never ship, and a game package that imports an editor package fails the build
  with `Engine_Time_Code`.
- The shipped game on Windows is a console program.
