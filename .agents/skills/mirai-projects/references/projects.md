# Projects, plugins and build

Build targets, jobs, fingerprint, shaders, cooking, and shipping (`cook/build`): [build](build.md).

## Layout

```text
<project>/
  project.mirai       project manifest (required)
  settings.mirai      project/machine settings overrides (optional)
  cook.mirai          extra cooking roots (optional)
  assets/             authored and imported assets, art sources
  game/               runtime game library
  editor/             engine-time editor package
  plugins/<name>/     plugin.mirai, runtime/, editor/, shaders/, assets/
  shaders/            custom Slang programs and those imports generate
  panels/             chat-built editor panels (engine-time)
  tests/scenarios/    mirai play test scenarios (optional)
  .mirai/             generated (git-ignored): gen/, plugins/, editor<ext>, play<ext>,
                      *-live-<pid>-*, game/, shaders/, build/, cache/, share/, thumbs/,
                      tmp/ (scratch)
```

First-party plugins live in `<engine>/plugins/<name>/`; engine binaries in
`<engine>/.mirai/engine/<dev|release>/`; the shaders GPU tests load in
`<engine>/.mirai/test-shaders/<package>`. Constants: `project/project.odin`.

### Scratch

`<folder>/.mirai/tmp` of a project or the engine is scratch (`tools/mirai/scratch.odin`). What a
command makes there for its own run it removes when it ends: a session copy at `session stop`, the
scenes `render check` edits (`render-<pid>`) when its editor closes and a join's temporary files.
`scratch_sweep` removes what outlives its command or a killed one: `mirai test` runs it for the
engine, `session start --copy`, `session stop --orphans`, `play audit --copy` and `bench flight` for
their project. A session copy goes once no start holds it and no editor of it runs; any other entry
once no lock keeps it (a held `.lock` at its top or in its `.mirai/`, or `<name>.lock` beside a
file) and nothing in it changed for `SCRATCH_AGE` (three days). Results meant to stay go to `bin/`
or a folder of the project; what must outlive three days unchanged while in use holds a lock in its
entry.

## Manifests

`project.Manifest` and `project.Plugin_Manifest` (`project/manifest.odin`) serialize via
`std/serial` JSON schema (enums by name, `bit_set` as string list, missing fields use defaults,
unknown fields error).

- **Project fields:** `version`/`identifier` (`SDL_SetAppMetadata`), `icon` (shipped PNG),
  `thumbnail` (project and game PNG, defaults to the captured view of `start_scene`, then `icon`),
  `start_scene`, `plugins`, `sources` (git-pinned plugins at full
  commit; `catalog` tracks catalog commit; managed by `mirai plugin`), `window`, `build`
  (`optimization`/`debug` for `editor`/`play`; shipped game always `-o:speed`; `compression` empty
  = MDC3 or `"none"`). `section=` tags drive settings dialog (`plugins`/`sources` are `hidden`).
- `mirai new` and the editor assign a fresh `game_id` when copying a template. Leave the ID
  empty in templates. Preserve it in the project for
  [game releases](../../mirai-kai/SKILL.md#publish-a-game-and-manage-devices).
- **Plugin fields:** `dependencies`, `test_dependencies` (test-only imports, never auto-active),
  `parts`, `development` (omitted from `shipped_world`; reaching it fails `Engine_Time_Code`),
  `automatic` (auto-activates when all dependencies are active; forbidden in `project.mirai`),
  `icon` (<=128 px PNG), `import_sources` (LFS extensions), `asset_kinds` (writes tracked
  `kinds_gen.odin` with `<STEM>_KIND`/`_EXTENSION`/`_VERSION`; `program_uses` declares material
  shader uses).
- **Errors & merge:** `project.Error` carries `Error_Code`, `plugin`, `subject`, and `.Text`
  `line`/`column`/`detail`; `error_text` formats for CLI/editor. `manifest_merge` applies partial
  JSON (`project.set`).

```json
{
  "name": "MyGame",
  "version": "0.1.0",
  "start_scene": "main.scene",
  "plugins": ["physics", "multiplayer"],
  "window": {"title": "My Game", "mode": "Windowed", "width": 1280, "height": 720},
  "build": {"optimization": "Speed", "debug": false, "defines": [], "compression": ""}
}
```

```json
{
  "name": "my_plugin",
  "version": "0.1.0",
  "dependencies": ["physics"],
  "parts": ["Runtime", "Editor"]
}
```

## Project settings

`@(storage,life="setting")` stores project settings; `@(storage,life="machine")` stores machine
preferences. Layered bottom to top (`SETTINGS_FROM_TOP`: `.Player`, `.Project`, `.Engine`):

1. Code defaults (`NAME_DEFAULT` or GPU `name_for_device` -> `Setting.base`).
2. `machine_folder(engine_root)/settings.mirai` (`shared_root` `.mirai`, shared across worktrees;
   machine settings only — project sections there warn via `settings_misplaced`).
3. `<project>/settings.mirai` (any setting).
4. Player `<user data>/Mirai/<project>/settings.mirai` (`.Player`, machine settings + bindings via
   `host.app_options_save`).

- Files store only diffs against lower layers; `keyed` struct arrays layer by first text field.
  Unknown fields are ignored on read; inactive-plugin sections are preserved on write.
  `MIRAI_NO_MACHINE_SETTINGS` skips `.Engine` layer. Writes go through a synced temporary file
  renamed into place: a crash leaves the old file or the new one, whole.
- **Only a person writes the machine's files.** An editor with a window (`editor.machine_kept`)
  writes the `.Engine` layer, `projects.mirai`, `editor.mirai` and the AI agents; a game in its
  own window that no `--frames`/`--input`/`--capture` drives (`App.options_kept`) writes the
  `.Player` layer. Every other run (headless editors, so every `mirai session` with or without
  `--copy`, scripted players, tests) reads them and keeps its changes in memory until it ends:
  the engine layer as the text its file would have (`settings_text_of`, `settings_load`
  `machine`). `editor.show` hands a session to a person and drops that text.
- Shipped games merge `.Engine` machine sections + `.Project` (`settings_merge`); malformed JSON
  fails with `Settings_Invalid`.
- **API (`project`):** `Setting`, `Settings_Layer`, `shared_root`, `machine_folder`,
  `settings_file`, `settings_under`, `settings_held`, `settings_load`, `settings_save`,
  `settings_merge`, `settings_misplaced`, `settings_parse`/`read`/`default`/`clone`/`text`/
  `write`, `Rest` (debounced writer). Editor UI: File > Project settings; API: `settings.get` /
  `settings.set`.
- **Built-in settings:** `Graphics_Settings` (machine), `Display_Settings` (machine),
  `Audio_Output` (machine), `Input_Settings` (machine, keyed), `Particle_Settings`,
  `Physics_Settings`, `Net_Settings`, `Spawn_Settings`.

```odin
import "mirai:project"

p, err := project.open(".", project.engine_root_find("."))
if err.code != .None {return}
defer project.close(&p)

layers := project.settings_layers_of_process()
_ = project.settings_load(settings, p.root, p.engine_root, layers)
_ = project.settings_save(settings, .Project, p.root, p.engine_root)
```

## The `project` package

`open(root, engine_root)` reads `project.mirai`, validates all plugins in `<root>/plugins/` and
`<engine_root>/plugins/` (even inactive ones; missing/undeclared part folders error), and
topologically orders `active` plugins (dependencies first; inactive cycles ignored).

- Deleting `.mirai/cache` (`cache_path`) or `.mirai/thumbs` costs only rebuild time. Caches key on
  format/version and self-heal on mismatch: **a cache never makes a valid asset fail**.
- `shader_generation(root)` / `shader_generation_find(root)` locate published or shipped shaders;
  `user_folder(root)` resolves per-user saves/options/pipeline cache.

## Which packages go in

Generator scans `core`, `engine/**`, active plugin `runtime/`, and `game/` for game+editor;
`editor/`, active plugin `editor/`, and project `editor/` for editor only. Collections:
`project:game`, `project:editor`, `project:plugins/<n>/<part>`, `plugins:<n>/<part>`, `generated`
(`.mirai/gen`), plus `-custom-attribute:`.

- Folders need at least one non-`_test.odin` file (skipping `.*` and `testdata`); plugin folders
  must be declared in `parts`.
- Shipped `game` maps `mirai`/`plugins` to sources; library builds map them to `decl/` and plugin
  decls. Runtime packages never import `editor/` ([exclusion](build.md#exclusion-guarantee)).

## Plugin libraries

`cook/build/plugins.odin`. Every active plugin part (`runtime`, `editor`), plus project `game/` and
`editor/`, compiles into its own shared library per optimization (`minimal` in dev, manifest's
otherwise); the project library holds only the generated world.

- **Stable libraries:** `plugin_libraries` uses the same boundaries in every mode. Editing a
  plugin leaves every other part in its own library. Reordering or disabling plugins leaves the
  declarations of unchanged parts in place. A successful editor build publishes the active list
  before removing obsolete plugin and project libraries and their stubs for that optimization.
  A saved link command can follow a rename within a family.
- **Naming & staging:** Published to `project.PLUGIN_LIBRARIES` as
  `plugin|project-<name>-<part>-<opt>-<hash>` (old copies delete once unloaded). The hash is of
  what is compiled against the library (`plugin_name_hash`: its declarations, those of others it
  names, the names of the libraries it links and its flags), not of its sources: a body
  edit of `game/` compiles that library alone, under the same name, and nothing links again. A
  library that keeps a C library or a variable (`pinned`) is named by its whole fingerprint.
  Under `plugins/<opt>/`: `decl/`, `decl-project/`, `stage-<id>/` (`staged` collection),
  `<id>.stamp` (with the published name, which a standing library keeps).
- **Taken in place:** exports call through per-package tables (`Declare_Desc.slots`) and each
  library exports its build (`project.LIBRARY_BUILD`, its compile fingerprint). Every editor
  build writes `.mirai/editor.plugins` beside the project library (`job_plugins_list`: file,
  build, collection, packages). `host.project_library_load` and the editor's `plugins_take`
  run `host.plugin_libraries_take`: a running library whose build differs from the list is
  swapped from a copy (`host.library_swap`), so procedures run the new bodies with the scene,
  Play and history kept. A swap that fails restarts the editor.
- **Declarations:** `#force_inline`, generic, and `where` procs copy bodies; others are foreign
  exports. Private procs export only when referenced (`@(private="file")` exports as
  `mirai.<pkg>.<file>.<name>`).
- **Currency & parallel build:** Fingerprints hash sources, imported plugin decls, referenced
  [engine declarations](#engine-binaries), compiler, and flags. What links against a plugin
  library links against its stub, made in the plan from the export list declare writes
  (`cook/build/stubs.odin`, `<file>.lib` via `lld-link` on Windows, a text `.tbd` named
  `lib<file>.stub.dylib` on macOS, an ELF `lib<file>.stub.so` with soname and symbols on Linux), so
  every plugin library and the project library compile at once. Engine libraries do so only on
  Windows (`IMPORT_LIBRARIES_AHEAD`); elsewhere they compile in dependency order.
  Engine and plugin libraries start by memory (`Compile_Room`): a core each (`MIRAI_COMPILERS`
  overrides the physical count), the sum of expected peaks (last recorded peak, else
  `COMPILER_MEMORY_EACH`) within physical memory less `COMPILER_MEMORY_RESERVE`, and what the
  machine has available now (`base.memory_stats`; on macOS free, inactive, purgeable and
  speculative pages) holding what running compiles have not taken yet. Parallel plugin
  compiles with separate modules split the cores between them. A lone compile keeps Odin's
  default thread pool. An explicit `-thread-count` always wins. The longest recorded
  compile starts first; ones that fit may pass a waiting one at most `cores` times. A compile that
  ends out of memory or crashed runs again once, alone, and halves the budget. Lints and test
  builds use `compilers_at_once()`.
- **Compile usage:** each compiled library keeps `{wall, cpu, peak}` of its last compile in
  `<id>.usage` beside its stamp (engine: `.mirai/engine/<mode>/work/<task>.usage`;
  `Compile_Usage`, `cook/build/compile_usage.odin`). `mirai build` prints one `Compilers of ...`
  line per phase: compiles, processor time, largest peak, time at each count of compilers at once
  and the longest compile. The project editor depends on the game library when its packages import
  game code. A blank import counts. Unreadable sources keep the dependency.
- **Library caches:** the machine store's `cache-plugins` shares plugin libraries across
  projects/worktrees when `build.debug` is false, and `cache-targets` the project library across
  folders with the same sources ([fingerprint](build.md#fingerprint),
  [machine caches](build.md#machine-caches)). Each library isolates Odin's
  per-thread cleaner array (`-unexported_symbol` on macOS, `-Bsymbolic` on Linux; Windows uses
  `SetDllDirectoryW`).

## Engine binaries

`build.engine_build({engine_root, mode, defines, force, store_root})` generates engine shaders
(`.Shaders` on failure) and compiles into `<engine>/.mirai/engine/<mode>/`.

- **Defines:** Project defines read by engine `#config` (`engine_defines`) isolate binaries in
  `<mode>-<hash>/`. Installed engines refuse them; mismatching a running editor fails
  `Engine_Defines`.
- **Layers & units:** `ENGINE_PACKAGES` (`cook/build/engine.odin`) orders packages bottom-up across
  `Base`, `Engine`, `Cook`, `Editor`. Release compiles 1 library/layer; dev compiles 1 library/unit
  (fast body-only rebuilds). Release carries debug info; dev omits it (`MIRAI_ODIN_FLAGS=-debug`).
- **Boundary:** Each library has its own Odin runtime/type table (no cross-library `typeid` lookup;
  no shared globals). `build.declare` exports `mirai.<pkg>.<name>`, copying generic/`inline`/
  `where`/`defer`/`deferred_*`/any-taking procs into `decl/`, and indexes transitive hashes in
  `engine.declared` (`cook/build/declared.odin`).
- **Programs:** `mirai-editor`, `mirai-player`, `mirai-import` (`import`/`share`/`join`), and
  `mirai-author` (`ui`/`scene`) keep `mirai` CLI free of renderer/importers.
- **Mode & cache:** Dev (`-o:minimal`) by default; `--release` (`-o:speed`) when requested
  (`package engine` always `--release`). `build.engine_current` checks without locking. Libraries
  come from and go to the machine store's `cache-engine` ([machine
  caches](build.md#machine-caches)). SDL3 flags combine into a single `-extra-linker-flags`.
- **In-place hot-swap (dev only):** Exports dispatch through `Declare_Desc.slots`
  (`host.engine_library_swap`). `mirai build editor` pushes rebuilt libraries + shaders to the
  open session (`build.start` `built`); `build.engine_swap` restarts the editor if decls/layouts,
  compiler/flags, or `pinned` (C lib/globals/`@(thread_local)`) libraries changed.

## Installed engine

Assembled by `mirai package engine --out <folder>` (CI `.github/workflows/release.yml` on tag
`v<ENGINE_VERSION>`), marked by `engine.mirai` (`project.ENGINE_FILE`). Compiles projects, never
itself. Packaging requires clean engine sources so the manifest can name their Git commit.
The same release attaches `mirai-kai-<version>-linux-arm64`, the static
[Kai server](../../mirai-kai/references/server.md#deployment) that the Linux job cross-builds with
`mirai build kai --target linux_arm64`.

- **Root lookup (`project.engine_root_find`):** `--engine`, `MIRAI_ROOT`, or nearest ancestor with
  `engine.mirai` (or `AGENTS.md` + `tools/mirai`). CLI propagates `MIRAI_ROOT`.
- **Contents:** `engine.mirai`, `bin/mirai`, `.mirai/engine/release/` (with `decl/`, stamps),
  `.mirai/cache/plugins/` (`minimal` + `speed`), `.deps/` (Odin, Slang, SPIR-V tools, SDL3 and
  game archive checksums), `builds/` (Final plugin package store), non-test plugin sources and every
  engine package in `build.ENGINE_PACKAGES` (schema generation follows editor imports into Cook and
  Kai), `shaders/`, `templates/`, fonts, `.agents/skills/`, `THIRD_PARTY_NOTICES.md`.
- **Compilers:** the launcher builds an Odin project before its UI opens. Projects and plugins
  with shader sources also need Slang. Ship `slangc`, its compiler library, GLSL module, SPIR-V
  optimizer and licenses. The LLVM backend and standalone SDK tools are outside this path.
- **Release assets:** package the three archives in `<folder>.tools/` separately, alongside
  the editor archive. For offline setup put them and the pinned Zig archive in the sibling
  `<folder>.tools/` of the unpacked engine. See [shipped game](build.md#shipped-game).
- **macOS:** Open `Mirai.app` next to `bin/`. The native launcher runs `bin/mirai edit --launcher`.
  A separate copy in Applications looks for `MIRAI_ROOT/bin/mirai`, `~/.local/bin/mirai` or
  `mirai` on PATH. The bundle is ad hoc signed and the package is not notarized.
- **Behavior:** `engine_build` verifies presence only (`Engine_Incomplete` if missing); dev projects
  link `-o:minimal` against `--release` engine binaries. `build tools`, `worktree`, `package`,
  `bench`, `render`, and bare `shaders` require a checkout. Compiler fingerprints by size +
  `engine.mirai`. Needs system C/C++ linker (`mirai doctor`); remove quarantine on macOS;
  keep Windows install path short (<260 chars).

## Commands

Run `mirai <command>` for usage. Area CLIs:
[shaders](../../mirai-rendering/references/shaders.md#shader-toolchain),
[assets](../../mirai-assets/references/cli.md),
[imports](../../mirai-imports/references/imports.md#what-is-written),
[images](../../mirai-agent-api/references/image.md),
[`render check`](../../mirai-rendering/references/verification.md#render-check),
[`bench compare`](../../mirai-agent-api/references/methods.md#profiling),
[`texts`](../../mirai-assets/references/kinds.md#texts), and
[sessions/`rpc`/`mcp`/`capture`](../../mirai-agent-api/references/api.md#sessions). Diagnostics
print `file(line:column) Error: message`; exit 1 on failure.

With `mirai play <project> --frames N`, the player measures the first frame separately, then
reports the mean, p95, p99, worst frame (one-based), count over 1000/60 ms and final process
memory. The timed intervals include waits. Device startup before the loop is outside them.
Use `--input <script>` to replay the same input. Compare runs of the same kind and build mode.
A `presented` line follows. Only display times (Metal `presentedTime`, with `--show-window`)
give p95, p99, worst, intervals over 1.5 target refreshes, the longest burst of them, images
the display dropped, and the same for the final 1800 intervals. A headless run presents nothing.
Vulkan and paced runs, timed when the CPU gives images, report only their count.

## Common commands

Use `./mirai` at the engine root or its absolute path from another folder. Pass the project
explicitly when working across projects. Builds default to
[dev](../../../../AGENTS.md#common-commands).

| Operation | Command |
| --- | --- |
| New worktree | `mirai worktree new <name> [--from <branch>]` |
| Edit / Play | `mirai edit\|play [project] [--release] [--store dir] [args]` |
| Build targets | `mirai build editor\|game\|server\|engine\|kai [project] [--target linux_arm64] [--release] [--verbose] [--out dir] [--store dir] [--force]` |
| Generate / Content | `mirai generate [project]` / `mirai content [project] [-- args]` |
| Migrate older assets | [`mirai migrate <project>`](../../mirai-assets/references/formats.md#versions) with the editor closed |
| Import | `mirai import <file>... [--project P] [--folder F] [--rebuild]` |
| Kai VCS & sync | `mirai kai init\|status\|diff\|log\|commit\|switch\|restore\|undo\|redo\|resolve\|bookmark\|sandbox\|workspace\|publish\|clone\|pull\|lock\|join\|org\|serve ...` |
| Signed game builds | `mirai release status\|publish\|play\|rollback\|list ... [--project P] [--server host:port#key]` |
| Account and devices | `mirai account register\|me\|profile\|pair\|approve\|revoke\|recover ... [--server host:port#key]` |
| Friends and match invitations | `mirai friends list\|add\|accept\|decline\|remove\|block\|invite\|invites ... [--server host:port#key]` |
| Docs without editor | `mirai ui\|scene read\|write\|patch\|check ... [--project P]`, `mirai records create\|read\|write\|patch\|check ...`, `mirai texts ...` |
| Git plugins | `mirai plugin add\|update\|remove\|sync\|list\|catalog\|check ...` |
| Typecheck + lints | `mirai check [<pkg...\|--all> [-flag...]]` (alloc lint `tools/mirai/alloc_lint.odin`; solver/render lint `tools/mirai/solver_lint.odin`) |
| Gameplay | `mirai play test [project] [scenario...]` or `mirai play audit [project] --ticks 60` |
| Run tests | `mirai test [--native] [<pkg\|dir/...\|...> [test\|file.odin...]]... [--list\|--failed\|--no-gpu\|--verbose\|--quiet] [-flag...]` |
| Editor session | `mirai session start\|restart\|stop\|status [project] [--release] [--sandbox] [--store dir]` |
| RPC / Capture | `mirai rpc --project P <method> [k=v\|json] [--select c] [--wait-until c=v]` / `mirai capture [P] --out x.png [--camera N] [--reference r.png]` |
| Perf / Images | `mirai render check` / `mirai bench compare --base main` / `mirai bench flight\|pipelines` / `mirai image ...` |
| Locks / Measure | `mirai measure -- <cmd>` / `mirai locks` / `mirai doctor [project]` / `mirai setup path\|rg` / `mirai package engine --out dir` |

```sh
./mirai session start demo
./mirai rpc --project demo scene.inspect --select entity
./mirai capture demo --out bin/view.png --camera Main
./mirai session stop demo
./mirai check core && ./mirai test core --no-gpu
```

- Do not pass `-thread-count` (shared turns handle concurrency;
  [turns](build.md#turns-between-processes)).
- Pre-build before handing commands to the user so it prints "unchanged". Remove worktrees with
  `git worktree remove`, other folders with `rm -rf`.

## Project

- `mirai new [dir]` copies `templates/<T>` (`empty` default) + `templates/common` and initializes a
  [Kai](../../mirai-kai/SKILL.md) workspace in the store; `--no-kai` makes a project with no
  version control, which [can take it later](../../mirai-kai/SKILL.md#start-a-project-on-kai)
  (`--list` lists templates).
- `mirai docs [topic] [section]` (and MCP `docs`) serves `docs/game` from the engine root;
  `mirai docs --search <word>...` (MCP `docs` with `search`) gives the sections that say them.
- `mirai worktree new` creates `<main>/.worktrees/<name>` sharing `.deps` and caches.
- `mirai doctor [project]` validates machine/project (exit 1 on error; requires `core.symlinks` and
  `.claude/skills` -> `.agents/skills`).

## Tool and machine

- `mirai setup path` prepends `bin/` to `PATH`; `mirai setup rg` installs pinned ripgrep in `.deps`.
- **Launcher:** `mirai` (sh / Git Bash) builds `bin/mirai` only if missing `bin/mirai` or
  `bin/mirai[.exe].sources.json` (Odin from `MIRAI_ODIN`, `.deps`, or `PATH`), replacing
  atomically. First it runs `tools/mirai/deps.odin` alone to build SQLite for Kai.
  `mirai.cmd` invokes Git for Windows `bash.exe` (avoiding WSL).
- **Self-refresh & FreeType:** Tool checks non-test sources on start and rebuilds itself with
  `-ignore-unknown-attributes`. Builds/tests build or fetch FreeType from shared cache.

## Checks and tests

Batch packages in each `mirai check` or `mirai test` call to share preparation and locks. Both
set up Mirai collections and attributes. Tests prepare shaders and C libraries by import graph.

```sh
./mirai check tools/mirai cook/build
./mirai test --no-gpu tools/mirai test_test.odin cook/build test_worlds_test.odin
./mirai test --no-gpu tools/mirai cook/build
```

- **Checks.** `mirai check --all` includes tracked and new non-ignored Odin sources outside
  `third_party/`, `templates/` and `demo/tools/`. Check the demo content tool with its project.
  Checks prepare shaders once, set `-define:MIRAI_TEST_SHADERS=true` and group packages by Odin
  workspace for project collections and generated test worlds.
- **Selection and flags.** `mirai test std/... --list --no-gpu` previews CPU tests in `std`
  and its subpackages. Use `...` or `./...` for the current directory. Subtrees skip hidden
  folders, build outputs and assets. Overlapping selections run once in path order.
  Put test names or files after a specific package. Unknown filters exit with code 2 before
  compilation. Changing filters uses `-tests:` without rebuilding. `--no-gpu` skips files using
  `rhi/shared_device` or `rhi.device_create`. Use `--failed` to rerun failures and `--timeout`
  to override the hang timeout (`TEST_TIMEOUT`, via `ODIN_TEST_LOG_STATE_CHANGES`).
- **Concurrency.** `MIRAI_COMPILERS` limits lints, test builds and concurrent CPU suites.
  Mirai uses CPU and memory to choose the default. Set it to 1 for one package at a time.
  Project tests, benchmarks and `--verbose` runs (full output) execute serially.
- **Runner.** `cook/build/tests.odin` builds engine tests in `bin/tests/` and project tests in
  `<project>/.mirai/build/tests/` against editor libraries with only public engine `decl/`.
  Tests run from the engine root with an 8 MB stack (`TEST_STACK_FLAG`) at `-o:minimal` and
  low priority during measurements. The [fingerprint](build.md#fingerprint) includes `_test.odin`.
  Vulkan tests share `<main>/.mirai/cache/tests/gpu-test-pipelines.bin` across worktrees.
  On macOS, host GPU tests run on the main thread so Cocoa can initialize windows.
- **CPU suites and CI.** Linux runs the shared suites. Windows and macOS ARM64 use
  `mirai test --native --no-gpu` to find tests built there but absent from Linux, including
  unstaged files. Add shared tests with OS-specific behavior in `.github/workflows/checks.yml`.
  All three targets run `mirai check --all` and must pass for `checks`.
  To reproduce the Windows runner's test concurrency locally, run
  `MIRAI_COMPILERS=2 ./mirai test --no-gpu -define:ODIN_TEST_THREADS=2 store net`.
  This runs two suites with two test threads each. Changing the define rebuilds the binaries.
- Linux uses a GHCR image keyed by dependency sources. On a miss a PR builds the same Dockerfile
  locally. Only pushes to `main` that change these inputs publish the image.

## Paths in Git Bash

Leading `/` converts to Windows paths (prefix `MSYS_NO_PATHCONV=1` for POSIX args). JSON in
`mirai rpc` is unconverted; `project.path_native` translates `/c/x` and `/cygdrive/c/x` and rejects
drive-less roots (`/x`, `\x`).

## External scripts

`scripts/*.py` are standalone PEP 723 scripts run via `uv run scripts/<script>.py` (no `.venv`, no
engine dependency). Wrap timed scripts with `mirai measure -- uv run scripts/<script>.py`.

- `scripts/setup_game_deps.py` prepares the game libraries for a foreign target. The build
  command supplies Odin, the verified Zig compiler, the cache and the runtime library inputs.
- `scripts/check_docs.py` (tested by `scripts/tests/test_check_docs.py`): validates doc links,
  anchors, frontmatter, 100-char width, headings, tracked source names, Verification test names,
  and `CLAUDE.md` `@AGENTS.md`. `--fix` first rewraps prose past the width in place (never code,
  tables, headings, front matter or lone tokens).
- `scripts/bench_compare.py`: custom benchmarks (`mirai bench compare`/`flight` handle standard).
- `scripts/video_frames.py` (Windows): extracts reference strips/audio into
  `.mirai/tmp/video_frames` ([scratch](#scratch)).

## ACP agents

`mirai agent` installs Codex/Claude ACP adapters into `<user data>/Mirai/Editor agents/<agent>/`
(`project.agents_folder` or `--home`) only on explicit user action (public npm registry; Bun ->
Node -> pnpm `--silent`; `--claude-code` runs Anthropic installer). Atomic swap via temp dir;
`--cancel-file` aborts safely; `installation.json` records `codex_binary` (`CODEX_PATH`).

## Templates

See [demo and templates](../../mirai-gameplay/references/demo.md#templates).

## Known limits

- Plugin assets reload in an open editor only on `assets_scan` (watcher monitors project dir).
- First plugin-library build is slower than a single library; plugin libs are untested on Linux.
- Build/cook/shader limits: [build](build.md#known-limits).
