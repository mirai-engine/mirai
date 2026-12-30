# Project build: `cook/build`

Generates worlds, compiles libraries and executables, compiles project shaders, cooks assets and
assembles shipped games. See [engine binaries](projects.md#engine-binaries) and
[packages](projects.md#which-packages-go-in).

## Targets

- **`Editor`** is a library with the generated world (`.mirai/editor<ext>`), linked against the
  engine's `decl/` and the [plugin libraries](projects.md#plugin-libraries). `mirai-editor` and
  `mirai-player` load it. In dev it compiles at `-o:none`: it is tables and glue, and the hot loops
  are in the libraries, at `-o:minimal`.
- **`Game`** is a standalone executable without `development` plugins, compiled whole from source
  (`-o:speed` with `--release`, else `-o:minimal`). It also gives the [dedicated
  server](#dedicated-server).
- **`Program`** is a `package main` of the project (`tools/content`) that `mirai content` runs in
  its root.

The three worlds share [storage hook
discovery](../../mirai-core/references/generator.md#storage-hooks).

## Flags and environment

- Everything takes the manifest's `defines`, `MIRAI_ODIN_FLAGS` and the flags of the platform. The
  engine's libraries take only the defines a `#config` of the engine reads.
- On Linux the engine's programs and libraries use `DT_RPATH`: a default `DT_RUNPATH` on the project
  library would hide the engine's folder from what it loads. Shipped games keep the default.
- **Memory.** The compiler is capped at half of RAM; `MIRAI_COMPILER_MEMORY` sets GiB (`0` for none;
  macOS does not support it). A compiler killed for memory says so.
- The compiler comes from `MIRAI_ODIN`, `.deps` or `PATH`; Slang and the SPIR-V tools, from `.deps`
  (`mirai setup slang`).
- `mirai build editor --no-import` skips asset checks, project shaders and the check of the editor's
  API.

## Dependencies and worktrees

A worktree shares the main checkout's `.deps` and `.mirai/cache`; creating one copies nothing.

### Machine caches

Engine, plugin and project libraries and compiled shader stages live in the machine store,
deduplicated by chunk. A hit is decoded beside its destination and renamed: a library always loads
from a file of its own, never from the store. The sweep of the machine collects them ([store
caches](../../mirai-store/references/store.md#caches)) when a build closes, at most daily;
`MIRAI_CACHE_SWEEP=0` leaves it to `mirai kai clean`.

### Turns between processes

The operating system releases these locks when a process ends. `mirai locks` names who holds them.

- **Build locks** are per folder, so projects do not wait for each other. A holder that is alive but
  stopped beating fails the build that waits. Commands that find everything current print
  "unchanged" without waiting.
- **Import turn:** one import program at a time across checkouts.
- **Measurement turn** (`measure.lock`): exclusive across checkouts. `mirai measure`, benchmarks,
  `render check` without `--quality` and `profile.capture` with `advance` take it. Meanwhile builds
  and CPU tests run at low priority and other agents' GPU work waits.
- **GPU turns.** One process nobody watches runs at a time, beside those of people that fit the
  card's memory. Waiters go in order of arrival. Sessions close when idle. A window a person opens
  never waits. Take the GPU turn before `measure.lock`, which is what prevents deadlocks.

### Implicit Vulkan layers

Tests and headless runs hide the overlays of Epic, Steam and OBS, which break them.
`MIRAI_KEEP_LAYERS=1` keeps them.

## Jobs

```odin
import "mirai:cook/build"

job := build.job_start({project=&p, target=.Editor})
for !build.job_poll(job) { /* next frame */ }
res := &job.result
defer build.job_destroy(job)
```

- Cancelling or destroying a job kills its compilers and leaves the previous output intact.
- A failed compile never publishes. If a game fails while copying or cooking, its executable stays
  and the next job goes on from there.

## Outputs

Everything compiles into `.mirai/build/` and is renamed into place. Windows moves a file in use to
`.old` and cleans it later.

## Fingerprint

What is current is decided by content: the compiler, the flags and the sources and `#load`ed files,
by path relative to the engine or the project. `*_test.odin` counts only in tests.

- The compiler counts by its bytes and those of its libraries, so an identical rebuild keeps
  everything.
- Binaries name sources by relative path, never the checkout's, so a project has one fingerprint in
  every folder. Tests keep absolute paths, for `#directory`.
- A source that changes while compiling leaves the output unstamped, so it builds again.
- **Reuse.** Libraries come from the machine caches when the folder's own files give the same
  fingerprint. Not cached: `Game`, builds with debug info on some platforms, and builds that read a
  source outside project, engine, `.deps` and compiler.
- An editor library relinks instead of compiling when only declarations it does not name changed. A
  new file or altered imports compile it.
- Files with the same size, date and inode are not read again, so an edit that keeps all three is
  not seen.
- A game with a new `--out` and the same fingerprint copies the executable.

## Project shaders

Compiles `<project>/shaders/` and those of active plugins into the project's generation
([rendering](../../mirai-rendering/references/shaders.md#project-generation)). A failure or a
cancellation keeps the previous one. `mirai build editor` exits 1 on a shader error; `edit` and
`play` report it and go on.

## Desktop packaging

`mirai package engine` and `mirai package play` share the desktop game kits below. Odin emits
target objects for programs and shared libraries. Zig links them with target C archives and SDL3.
The local package cache in `.mirai/cache/package` holds downloads verified with SHA-256 and build
outputs by revision and target. Installed engine plugins for minimal and speed are under
`.mirai/engine/release/plugins`. See [installed engine](projects.md#installed-engine) for releases.

## Shipped game

`mirai build game P --target all` cooks once and writes a folder per platform under `P/.mirai/ship`
or `--out`. `--target` also takes one or two of `linux_x86_64`, `windows_x86_64` and `darwin_arm64`,
separated by commas; without it the build is native.

- **Portable linking** covers the engine's runtime. A game with other native libraries is built on
  its own system and passed to `release publish --shipped`. The linker and runtimes are pinned,
  checked against SHA-256 and fetched on first use. The macOS binary is signed ad hoc: notarizing is
  separate. Test on each system before distributing.
- **What goes in:** executable, `project.mirai`, icon, merged `settings.mirai`, cooked `assets/`,
  compiled `shaders/`, SDL3 if needed and a seed of scene capacities and pipeline keys. Never
  sources, `cook.mirai` or `plugin.mirai`. `assets/` is replaced whole.
- `render_features` lists which glass and decals the project's materials draw, so the player starts
  without the rest. A material made at run time, or a `Decal` entity, makes its pipelines in the
  first frame that needs them.
- **Receipts.** `.mirai/cache/game.*` in the output name the target, mode, inputs and package
  digest. Publishing rejects a folder without them or with changed files, so keep it whole. The game
  never reads them.
- Publishing reads every input again without trusting dates, and a Kai workspace must match its
  commit.

## Dedicated server

`mirai build server` ships the same executable for `--dedicated`
([player](../../mirai-core/references/host.md#arguments)), without icon, shaders or presentation
assets (textures, sounds, UI, fonts, prompts).

```sh
./mirai build game demo --release --out bin/demo-ship
./mirai build server demo --out bin/demo-server
```

## Imported sources

Imports leave native files in the project ([into a
project](../../mirai-imports/references/imports.md#into-a-project)): a build never imports, and a
machine without the art sources can ship. Asset paths written in project code are checked at the end
of a build, and a literal `scene.spawn` must name a `.prefab`; `--no-import`, tests and
`mirai content` skip it, so a tool that makes an asset can build before it exists.

## Asset cooking

Writes the assets the game reaches, resolved and compressed.

```json
{
  "roots": ["surfaces/metal/Chrome.mat", "characters/player/",
            "3b4cb4195321a2f7fe61aa57ece0c255"],
  "textures": "blocks",
  "retargets": [["characters/npc/npc.character", "characters/guard/guard.mesh"]]
}
```

- **Roots:** every `.scene`, `.prefab`, `.records` and `.strings`; asset paths and `base.Asset_Id`
  literals of shipped code; ids in settings; the files of a plugin with a `Runtime` part; and
  `cook.mirai` (paths, folders ending in `/`, ids). The rest goes by dependency. `--verbose` lists
  what was left out.
- **Format paths** cook the folder before the first `%`: `skins/hero_%s/body.tex` roots `skins/`.
- **Textures:** `"blocks"` encodes to BCn, `"keep"` copies.
- **Animations** a scene plays on another skeleton get their retarget cooked; `retargets` adds the
  pairs that only code makes.
- Prefab instances are resolved, `streaming` gets its far meshes and dynamic meshes their convex
  pieces.
- `build.compression` `"none"` skips compression. Everything written is read back and checked.

## Exclusion guarantee

Before publishing a game, what the compiler says it read is checked: any `editor/`, `cook/` or
`development` plugin fails with `Engine_Time_Code`. Odin parses imports of `_test.odin` too, so
tests of runtime packages must not import engine-time ones.

## Known limits

- Cooked assets ship as loose files with an index.
- A path only the running code composes is cooked only from its format prefix or `cook.mirai`.
- A change of code in a Surface program recompiles every material stage; one in a PostProcess, its
  own.
- Closing the editor waits for a shader generation under way.
- Removing every project shader leaves the old `shaders/` in a folder already shipped.
- Windows games build as console executables.
