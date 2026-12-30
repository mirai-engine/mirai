# Projects, plugins and build

Targets, jobs, fingerprint, shaders, cooking and shipping: [build](build.md).

## Layout

```text
<project>/
  project.mirai       project manifest (required)
  settings.mirai      project settings that differ from the defaults (optional)
  cook.mirai          extra cooking roots (optional)
  assets/             authored and imported assets, art sources
  game/               runtime game library
  editor/             engine-time editor package
  plugins/<name>/     plugin.mirai, runtime/, editor/, shaders/, assets/
  shaders/            custom Slang programs and those imports generate
  panels/             editor panels made from the chat (engine-time)
  tests/scenarios/    mirai play test scenarios (optional)
  .mirai/             generated and ignored: libraries, shaders, caches, ship/, tmp/
```

First-party plugins live in `<engine>/plugins/<name>/` and engine binaries in
`<engine>/.mirai/engine/<dev|release>/`. Deleting `.mirai/cache` or `.mirai/thumbs` costs only
rebuilding: a cache never makes a valid asset fail.

### Scratch

`.mirai/tmp` is scratch. A command removes what it made there, and later ones sweep what a killed
command left: a session copy nobody holds, and anything unchanged for three days without a lock.
Results to keep go to `bin/` or a folder of the project.

## Manifests

JSON with enums by name; a missing field takes its default and an unknown one is an error. Fields:
`project/manifest.odin`.

- `game_id` is given by `mirai new`. Leave it empty in templates and never change it in a project
  ([game releases](../../mirai-kai/SKILL.md#publish-a-game-and-manage-devices)).
- `sources` pins git plugins and is written by `mirai plugin`. `thumbnail` falls back to a view of
  `start_scene`, then the icon.
- `build` sets optimization and debug of `editor` and `play`. `compression` empty means MDC4.
- A plugin's `test_dependencies` never enable anything. `development` keeps it out of shipped games.
  `automatic` enables it when its dependencies are there, and cannot be listed in a project.
- `asset_kinds` generates a tracked `kinds_gen.odin`, and `program_uses` declares what its materials
  draw.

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

`@(storage,life="setting")` is a setting of the project and `life="machine"` one of the machine
(graphics, display, audio output, input). Each layer covers the ones before:

1. Defaults in code, which can depend on the GPU.
2. The machine's: `settings.mirai` in the engine's `.mirai`, shared by worktrees. Machine settings
   only.
3. The project's `settings.mirai`, any of them.
4. The player's, in their user folder: machine settings and bindings.

- A file holds only what differs from the layers below. Unknown fields are ignored, and sections of
  inactive plugins are kept. Writes are atomic.
- **Only a person writes the machine's files:** an editor with a window, or a game in a window
  nobody scripts. Headless editors, sessions and tests read them and keep their changes in memory.
- `MIRAI_NO_MACHINE_SETTINGS` skips the machine's layer. A shipped game takes it merged with the
  project's.
- Edit them in File > Project settings or with `settings.get` and `settings.set`.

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

`open(root, engine_root)` reads the manifest, validates every plugin of project and engine, active
or not, and orders the active ones with dependencies first. Only cycles among active plugins matter.

## Which packages go in

Game and editor take `core`, `engine/**`, the `runtime/` of active plugins and `game/`. The editor
adds `editor/`, that of plugins and the project's. Collections: `project:` (`game`, `editor`,
`plugins/<n>/<part>`), `plugins:<n>/<part>` and `generated`.

A folder is a package if it has a file that is not a test. Plugin folders must be declared in
`parts`. Runtime never imports `editor/` ([exclusion](build.md#exclusion-guarantee)).

## Plugin libraries

Each active plugin part, `game/` and `editor/` compile into libraries of their own; the project
library holds only the generated world.

- **A body edit compiles one library.** A library is named by its declarations, not its sources, so
  nothing links again. One that holds a C library or a variable is named by its whole content.
- **In place.** Exports are called through tables, so a running editor or player swaps a rebuilt
  library and keeps scene, Play and history. A swap that fails restarts the editor.
- Unedited engine plugins are grouped and the last edited ones kept apart: the first edit of a
  plugin costs more than the next.
- Generic, `#force_inline` and `where` procedures are copied into the caller. A private one is
  exported only if a declaration names it.
- **Parallelism** goes by memory as well as cores: each compile is expected to take its last
  recorded peak. `MIRAI_COMPILERS` sets the cores, and `mirai build` prints a `Compilers of ...`
  line per phase. A compile that ran out of memory is tried once more, alone.
- They are shared across projects and worktrees by the [machine caches](build.md#machine-caches),
  unless built with debug info.

## Engine binaries

`mirai build engine` compiles the engine's shaders and libraries into
`<engine>/.mirai/engine/<mode>/`.

- Dev is `-o:minimal`, a library per unit; release, `-o:speed`, a library per layer with debug
  information.
- A project whose `defines` a `#config` of the engine reads gets binaries of its own in
  `<mode>-<hash>/`. An installed engine refuses them.
- **Boundary.** Each library has its own Odin runtime and type table: no `typeid` lookup nor shared
  globals across them.
- `mirai-editor`, `mirai-player`, `mirai-import` and `mirai-author` are programs apart, so the
  `mirai` CLI carries neither renderer nor importers.
- **In place (dev).** `mirai build editor` gives an open session its rebuilt libraries and shaders.
  If declarations, layouts, compiler, flags or a library with C code or globals changed, the editor
  restarts.

## Installed engine

Run `mirai package engine --out <folder>` from a clean checkout. The installed engine compiles
projects, never itself. Its `engine.mirai` names the source commit and target platform.
Use `mirai package play` for the launcher without development tools. Both default to the host.
Choose one target, a comma-separated list or `--target all` as for a shipped game. Multiple
targets get separate folders. The engine writes each folder's matching game kits beside it.

Run `mirai package release --out <empty-folder>` to build all three platforms locally. This writes
both archives per platform, the game kits and release notes. It unpacks the host archives, runs
Play headless, checks the engine, creates a project, builds its editor and all desktop players,
and runs the native game. A subset must include the host. Only `--draft` or `--publish` invokes
`gh release create` for the current commit and `v<ENGINE_VERSION>`. Review before publishing.

- **Finding the root:** `--engine`, `MIRAI_ROOT`, or the nearest folder above with `engine.mirai` or
  a checkout.
- It holds release binaries, `decl/`, plugin sources and built libraries, Odin, Slang and SDL3,
  templates, fonts and skills. A missing binary fails with `Engine_Incomplete`. Commands that build
  the engine need a checkout.
- **Offline game builds:** package the archives of `<folder>.tools/` apart and unpack them beside
  the engine with the pinned Zig ([shipped game](build.md#shipped-game)).
- It needs the system's C and C++ linker (`mirai doctor`). On Windows keep the path short (260
  characters). On macOS it is not notarized: remove the quarantine and open `Mirai.app` beside
  `bin/`.

## Commands

`mirai <command>` prints its usage. By area:
[shaders](../../mirai-rendering/references/shaders.md#shader-toolchain),
[assets](../../mirai-assets/references/cli.md),
[imports](../../mirai-imports/references/imports.md#what-is-written),
[images](../../mirai-agent-api/references/image.md),
[`render check`](../../mirai-rendering/references/verification.md#render-check),
[`bench`](../../mirai-agent-api/references/methods.md#profiling),
[`texts`](../../mirai-assets/references/kinds.md#texts) and
[sessions, `rpc`, `mcp` and `capture`](../../mirai-agent-api/references/api.md#sessions).
Diagnostics print `file(line:column) Error: message` and exit 1.

`mirai play <project> --frames N` reports the first frame apart, then mean, p95, p99, worst, frames
over 1000/60 ms and memory; the times include waits. `--input <script>` repeats an input. The
`presented` line gives real display times only on Metal with `--show-window`: a headless run
presents nothing, and other runs report only a count.

## Common commands

Use `./mirai` at the engine root, or its absolute path from elsewhere, and name the project when
working across several. Builds are [dev](../../../../AGENTS.md#common-commands) by default.

| Operation | Command |
| --- | --- |
| New worktree | `mirai worktree new <name> [--from <branch>]` |
| Edit / Play | `mirai edit\|play [project] [--release] [--store dir] [args]` |
| Build targets | `mirai build editor\|game\|server\|engine\|hub [project] [--target linux_arm64] [--release] [--verbose] [--out dir] [--store dir] [--force]` |
| Generate / Content | `mirai generate [project]` / `mirai content [project] [-- args]` |
| Migrate older assets | [`mirai migrate <project>`](../../mirai-assets/references/formats.md#versions) with the editor closed |
| Import | `mirai import <file>... [--project P] [--folder F] [--rebuild]` |
| Kai VCS & sync | `mirai kai init\|status\|diff\|log\|commit\|switch\|restore\|undo\|redo\|resolve\|branch\|only\|publish\|clone\|pull\|lock\|signup\|login\|approve\|join\|team\|serve ...` |
| Signed game builds | `mirai release status\|publish\|play\|rollback\|list ... [--project P] [--server host:port#key]` |
| Account and devices | `mirai kai signup --handle H\|login\|approve CODE\|whoami`, `mirai account me\|profile\|revoke ... [--server host:port#key]` |
| Friends and match invitations | `mirai friends list\|add\|accept\|decline\|remove\|block\|invite\|invites ... [--server host:port#key]` |
| Docs without editor | `mirai ui\|scene read\|write\|patch\|check ... [--project P]`, `mirai records create\|read\|write\|patch\|check ...`, `mirai texts ...` |
| Git plugins | `mirai plugin add\|update\|remove\|sync\|list\|catalog\|check ...` |
| Typecheck + lints | `mirai check [<pkg...\|--all> [-flag...]]` |
| Gameplay | `mirai play test [project] [scenario...]` or `mirai play audit [project] --ticks 60` |
| Run tests | `mirai test [--native] [<pkg\|dir/...\|...> [test\|file.odin...]]... [--list\|--failed\|--no-gpu\|--verbose\|--quiet] [-flag...]` |
| Editor session | `mirai session start\|restart\|stop\|status [project] [--release] [--sandbox] [--store dir]` |
| RPC / Capture | `mirai rpc --project P <method> [k=v\|json] [--select c] [--wait-until c=v]` / `mirai capture [P] --out x.png [--camera N] [--reference r.png]` |
| Perf / Images | `mirai render check` / `mirai bench compare --base main` / `mirai bench flight\|pipelines` / `mirai image ...` |
| Locks / Measure | `mirai measure -- <cmd>` / `mirai locks` / `mirai doctor [project]` / `mirai setup path\|rg` / `mirai package engine\|play\|release --out dir [--target all]` |

```sh
./mirai session start demo
./mirai rpc --project demo scene.inspect --select entity
./mirai capture demo --out bin/view.png --camera Main
./mirai session stop demo
./mirai check core && ./mirai test core --no-gpu
```

- Do not pass `-thread-count`: shared turns handle concurrency
  ([turns](build.md#turns-between-processes)).
- Build before handing a command to the user, so it prints "unchanged". Remove worktrees with
  `git worktree remove`.

## Project

- `mirai new [dir]` copies a template and starts [Kai](../../mirai-kai/SKILL.md); `--no-kai` leaves
  it without version control, which [it can take
  later](../../mirai-kai/SKILL.md#start-a-project-on-kai).
- `mirai docs [topic] [section]` serves `docs/game`; `--search <word>...` finds sections.
- `mirai doctor [project]` validates the machine and the project.

## Tool and machine

- `mirai setup path` puts `bin/` in `PATH` and `mirai setup rg` installs a pinned ripgrep.
- `./mirai` builds `bin/mirai` only if it is missing; the tool then rebuilds itself when its sources
  change. On Windows `mirai.cmd` runs it with the bash of Git, not WSL's.

## Checks and tests

Batch packages in each `mirai check` or `mirai test`: they share preparation, locks and generated
shaders.

```sh
./mirai check tools/mirai cook/build
./mirai test --no-gpu tools/mirai test_test.odin cook/build test_worlds_test.odin
./mirai test --no-gpu tools/mirai cook/build
```

- **Checks.** `mirai check --all` covers every Odin source not ignored, new ones included, outside
  `third_party/`, then, with the dev engine built, the demo and each template as a project.
- **Selection.** Put test names or files after their package. `std/...` takes subpackages and
  `--list` previews. An unknown filter exits 2 before compiling. `--no-gpu` skips the files that
  create a device, `--failed` repeats failures and `--timeout` changes when a test counts as hung.
- **Concurrency.** `MIRAI_COMPILERS` limits lints, builds and CPU suites; the default follows CPU
  and memory. Project tests, benchmarks and `--verbose` run one by one.
- Tests run from the engine root at `-o:minimal`. On macOS those of `host` with GPU run on the main
  thread.
- Each `mirai test` invocation, and each test job of an editor, gives its suites a temporary
  `KAI_HOME`, so no test opens the store of the machine.
- On Linux each `mirai test` invocation gives its suites a temporary `XDG_DATA_HOME`. Their
  settings, saves and trash live on the same volume as their temporary projects.
- With `-sanitize:address`, changing a filter rebuilds its test executable. Tests linked with
  project libraries default to the main thread. Both avoid leaks in the
  [Odin runner and libraries](../../../../docs/ODIN_WORKAROUNDS.md).
- **CI.** Linux runs the shared suites. Windows and macOS ARM64 run `mirai test --native --no-gpu`,
  the tests built there and absent on Linux, plus `mirai check --all`. Add a shared test whose
  behavior depends on the system in `.github/workflows/checks.yml`. To repeat the concurrency of the
  Windows runner: `MIRAI_COMPILERS=2 ./mirai test --no-gpu -define:ODIN_TEST_THREADS=2 net`.

## Paths in Git Bash

A leading `/` becomes a Windows path: prefix `MSYS_NO_PATHCONV=1` for POSIX arguments. JSON in
`mirai rpc` is not converted.

## External scripts

`scripts/*.py` are standalone PEP 723 scripts: `uv run scripts/<script>.py`, without a `.venv` or
engine dependency. Wrap timed ones in `mirai measure --`.

- `check_docs.py`: links, anchors, frontmatter, widths and names of these docs; `--fix` rewraps
  prose first.
- `bench_compare.py`: custom benchmarks; `mirai bench` covers the standard ones.
- `video_frames.py` is covered by [video references](../../mirai-reference-video/SKILL.md).
- `kai_backup_restore.py`: offline backup and restore of a Kai server.

## ACP agents

`mirai agent` installs the Codex and Claude adapters in the user's folder, only when a person asks.
`--claude-code` runs Anthropic's installer.

## Templates

See [demo and templates](../../mirai-gameplay/references/demo.md#templates).

## Known limits

- An open editor watches the project's assets, not those of engine plugins (`assets_scan` reads
  them).
- Build, cook and shader limits: [build](build.md#known-limits).
