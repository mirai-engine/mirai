# Instructions for Mirai agents

Open only the `references/` sections a `SKILL.md` Map points to. Read
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) when changing layers, packages or contracts. Tell apart
requested design, implemented behavior and validation coverage. A worktree uses its own `AGENTS.md`.

## Principles

- **Mirai engine.** Native 3D engine with editor, plugins and code/API/MCP workflow (no manual
  programming). Platforms: Windows, Linux, macOS ARM64 (no consoles/mobile).
- **All in Odin.** C libs allowed; C++ prebuilt only (**never write/compile C++**). Tools are
  `mirai` subcommands; external tools are
  [uv Python scripts](.agents/skills/mirai-projects/references/projects.md#external-scripts).
- **One-way layers** ([map](docs/ARCHITECTURE.md#package-map)) via `mirai:`. *Engine-time* code
  (`editor/`, `cook/`, plugin/project `editor/`) is never imported from *runtime*.
- **No global state.** State lives in explicit contexts with their received allocator; fixed values
  are constants. Sole exception: `rhi/shared_device` (tests only).
- **Data and functions.** Generated world (component tables, storages) and loop functions taking
  only what they read/write; one writer per data, requests via queues. Generational handles, plain
  copyable data; no classes, inheritance, virtual objects or per-entity Update.
- **Preallocated capacities.** Stable frames/ticks do not allocate. Loads, imports, cooking,
  snapshots and reloads may allocate.
- **One implementation per algorithm.** No per-OS, API, runtime/editor or client/server copies
  (distinct algorithms for one job, chosen by data, are not copies).
  `rhi` targets Metal/Vulkan; window/input/audio use SDL3; OS splits use build tags with identical
  signatures. One Slang source generates SPIR-V, MSL and bindings (never hand-edit).
- **No legacy or backward compatibility.** Version formats/APIs and update all consumers in the same
  task. Deleted items leave no alias, flag or fallback. Decide defaults on merit. This governs what
  is replaced, not choices: a setting between implementations that each win on something measured
  (realism, cost, precision, memory, determinism) is a feature, documented with its numbers and
  what each side buys; only a side that wins on nothing is deleted. Sole exception,
  asset formats: code, APIs and protocols still keep none, but a change of one (a kind's version,
  a serialized component's layout) ships its step vN->vN+1 in `cook/upgrade`, and opening a
  project runs the steps of its older assets in order (`.mesh` v11->v12->v13) and rewrites them
  ([upgrades](.agents/skills/mirai-assets/references/formats.md#upgrades)).
- **Generic components & simple surface.** Identity, transform and hierarchy are base; presets are
  recipes ([core](.agents/skills/mirai-core/SKILL.md)), type rules live in generator attributes.
  Keep complexity inside the engine (`core`, `host`, `engine/*`, `std`, `ui`, `asset`), with no game
  rules in engine. Plugins extend rendering via `engine/render`, never `render` or `rhi`.
- **Automate by default.** Minimize manual work and complexity for users and agents. Let them
  express intent and have the engine derive what it can reliably infer. Add a setting or manual
  step only when it gives meaningful control or resolves genuine ambiguity. Respect explicit
  choices and make automatic decisions easy to inspect and understand.
- **Physics & networking** are first-party plugins (`physics`, `multiplayer`: fixed step,
  authoritative server, prediction/rollback, no lockstep). `net` stays in engine for collaboration.
- **UI.** Own Odin layout (`ui`); [typography](.agents/skills/mirai-ui/SKILL.md); US-ASCII editable
  text (no IME/HTML/CSS/browser). Editor UI animates only caret, busy dot, AI composer drop on first
  message and settings card scroll, with help text only on headers and field hover; game UI allows
  animations.
- **Safety & style.** Validate public inputs and return errors (including OOM); `#no_bounds_check`
  only after validation; test hostile inputs under bounds checks, tracker and sanitizer. Avoid
  [current workarounds](docs/ODIN_WORKAROUNDS.md). Comment only units, field meaning or non-obvious
  reasons; never narrate changes.

## Scope, simplicity and performance

- **Root fixes for defects.** Fix causes (including in-repo third-party code), never hide with
  wrappers or suppressed warnings. Fix blocking or touched defects in flight; ask if large, giving
  the workaround and what it loses.
- **Simplest form first.** Before a new feature or redesign >~200 non-test lines: check git history
  for why the current state exists, state what the owner needs, and propose the simplest form vs the
  fuller form with size/cost/trade-offs.
- **Dependencies & derived OSS.** For Odin/Slang/SDL bugs, prepare a minimal repro/issue plus named
  workaround (and [Odin workarounds](docs/ODIN_WORKAROUNDS.md) entry); confirm before publishing.
  Record derived OSS code/data in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) and under
  **Derived code** in the final report.
- **Ports & game projects.** Extract ground-truth values from source before tuning by eye. Separate
  large engine refactors from game ports. Read and update the project root `AGENTS.md`. Never hand a
  playable build to the user on CPU tests alone: run a live check (`mirai play audit`/`play.audit` +
  captures at `Medium`, or `playtester`/`play.explore`).
- **Less code, faster.** One piece of data, one place, one writer; compute on change, not per
  frame/pixel; optional features live in plugins. Simplifications remove non-test code (`git diff
  --shortstat main...HEAD -- '*.odin' ':!*_test.odin'`, same `*.slang`), else explain why. For perf
  work, measure once at integration/close with `mirai bench compare --base main` in dev
  ([profiling](.agents/skills/mirai-agent-api/references/methods.md#profiling)); non-perf uses
  `profile.capture`; raw output goes in `bin/` (never committed).
- **Done & scope.** Implement and verify every requested point per [Verification](#verification);
  list anything unverified. Stop and ask if a missing piece is structural. Never create new
  pending-items files (`PLAN_*.md` is active work only).

## Documentation and skills

- English only; lines <= 100 chars (except lone URLs and table rows); `SKILL.md` opens with `---` on
  line 1 (`name` = folder, trigger-rich `description`, Map, workflow, invariants, focal
  verification; no changelogs or duplicated parameter lists; one owning skill per concept).
- `docs/game` (`mirai docs`) never links outside `docs/game`. `docs/` holds
  [architecture](docs/ARCHITECTURE.md), [workarounds](docs/ODIN_WORKAROUNDS.md), `game/` and active
  `PLAN_*.md`.

## Common commands

- Full table:
  [common commands](.agents/skills/mirai-projects/references/projects.md#common-commands). Commands
  build in dev; `--release` only when the owner asks. Drive open editors via `mirai session start`,
  `mirai rpc`/`capture`, `mirai session stop` (never hand-launch `mirai-editor`, write HTTP clients,
  or wrap `rpc` in `json.load`/`sleep` — use `--select`/`--wait-until`).
- Remote Windows PC: Git Bash only via the
  [eco recipe](.agents/skills/mirai-agent-api/SKILL.md#5-remote-windows-sessions-eco). Search with
  Grep or `rg pattern <dir>` (never `grep -r` from root; close `$(...)` with `/dev/null` or
  `xargs -r rg`).

## Verification

| Role | Required checks | Forbidden |
| --- | --- | --- |
| **Subagent / Worktree** | `mirai check` + focal `mirai test <pkg> <file>_test.odin` (`--no-gpu` unless GPU changed) + domain smoke check (`check_docs.py --fix` rewraps long lines then checks, `check_ui_style.py`, or project build); live verify with Kai (`mirai session start --sandbox`, never publishing by default) and stop it when done. | **NEVER** `mirai render check`, `mirai bench`, or full-package GPU sweeps. |
| **Integrator (per batch)** | `mirai build editor`, touched packages (`--no-gpu`), `mirai play test`, `mirai scene check`; if GPU changed, GPU suite with validation + `mirai render check --fast` (or `--views`) once at batch close. Clean conflict-free merges need only `mirai check`. | Duplicating prior clean runs or running suites unaffected by the diff. |
| **Release / Multi-branch close** | Full test suite with validation + full [render check](.agents/skills/mirai-rendering/references/verification.md#render-check) + game build on an idle machine. | Running while other GPU jobs are active. |

- **Solo changes** include integrator checks, a live call per touched flow, and validation-clean
  captures (`mirai capture --reference` for render/import, `capture` with `ui` for editor UI; max 2
  self-iterations before showing the user; crop/zoom with `mirai image`). Verify minimal real paths
  early for protocol, auth or persistence changes.
- **Iterate fast.** Run targeted tests or `--failed`; run the touched package once at the end.
  Confirm what renders via `scene.inspect`/`render.inspect_entity`, then hot-edit in one dev session
  (`material.program.edit`, `mirai shaders --project P`, or `mirai build editor`). Live edits write
  to disk immediately: use Kai by default (`mirai session start --sandbox` or `mirai kai sandbox`
  in place; `mirai kai workspace add` for a sibling folder), and never `publish` unless the owner
  asks.
- **Tests.** Extend existing tests first; one table-driven test per invariant in the owning layer,
  failing without the fix. Keep non-GPU tests in non-GPU files. Never delete a failing test to land;
  report platform-only paths with command and expected output.

## Parallel work and token discipline

- **Branches & integration.** Branch from the integration branch (else `main`), update from it once
  at hand-off, and land shared contracts first. Integrate in batches of 3–5; fix <=20-line fallout
  in place, send larger defects back. Research subagents never edit versioned files.
- **Machines & processes.** One agent uses a machine's GPU at a time
  ([turns](.agents/skills/mirai-projects/references/build.md#turns-between-processes)): Windows PC
  for Vulkan/captures/timings (`eco`), Mac for Metal. Never kill processes you did not start or by
  name (`pkill`, `killall`, `taskkill //IM`); use `mirai session stop --orphans`.
- **Waits & reports.** Wait in foreground up to 15 min; run longer jobs in background and read on
  completion (never poll with `sleep`/`until`/`tail -f`). Never end a turn while work runs. Briefs
  state taste, simplest form first, deliverable, done criteria and proving test. Delegate reports
  are final replies <=150 words without raw diffs/logs, naming every failing test.
- **Efficiency.** Child sessions avoid spawning subagents except for large independent slices. Use
  medium effort for research/docs/clean merges, high for implementation, xhigh for architecture.
  Read just enough (`rg -m`, `--select`, `--quiet`, `tail`, parallel searches); never read other
  sessions' transcripts.
