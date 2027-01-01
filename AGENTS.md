# Instructions for Mirai agents

Open only the `references/` sections a `SKILL.md` Map points to. Read
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) when changing layers, packages or contracts. Tell apart
requested design, implemented behavior and validation coverage. A worktree uses its own `AGENTS.md`.

## Principles

- **Mirai engine.** Native 3D engine with editor, plugins and Odin/API/CLI/MCP workflow (no visual
  scripting or Blueprints). Platforms: Windows, Linux, macOS ARM64 (no consoles/mobile).
- **Target games.** Grounded stylized or semi-realistic games such as Astro Bot, modern Fortnite
  (Ch. 5/6 grounded stylized PBR: real proportions, clean medium-frequency materials, crisp bevels
  and GI lighting — not Ch. 1 cartoony or Borderlands ink), Uncharted 4 and Ghost of Tsushima.
  Photogrammetry, hyperrealism and cinema are not goals: add no feature, default or cost that only
  serves them, and judge a look by how it reads in play.
- **All in Odin.** C libs allowed; C++ prebuilt only (**never write/compile C++**). Tools are
  `mirai` subcommands; external tools are
  [uv Python scripts](.agents/skills/mirai-projects/references/projects.md#external-scripts).
- **One-way layers** ([map](docs/ARCHITECTURE.md#package-map)) via `mirai:`. *Engine-time* code
  (`editor/`, `cook/`, plugin/project `editor/`) is never imported from *runtime*. When `engine/*`
  or `cook/*` needs plugin capabilities without importing a plugin, register typed host/editor
  provider or decorator hooks (never copied mirror structs, never `proc` pointers inside `World`).
- **No global state.** State lives in explicit contexts with their received allocator; fixed values
  are constants. Sole exception: `rhi/shared_device` (tests only).
- **Data and functions.** Generated world (component tables, storages) and loop functions taking
  only what they read/write; one writer per data, requests via queues and read-only peeks
  (`core.peek`). Generational handles, plain copyable POD data in `World` (no per-entity `[dynamic]`
  slices, no classes, inheritance, virtual objects or per-entity Update). Guard fixed writes to
  application storages (`life="host"`) and per-world attachments (`life="world_host"`) on
  `time.resimulating`. Bounded declarative tables and small POD FSMs/phase sequences are allowed
  when strictly the clearest model for a subsystem, with one system per job.
- **Preallocated capacities.** Stable frames/ticks do not allocate. Loads, imports, cooking,
  snapshots and reloads may allocate.
- **One implementation per algorithm.** No per-OS, API, runtime/editor or client/server copies.
  One authoring format and API per domain; distinct execution modes under that format (chosen
  automatically by data, e.g. VFX stateless vs stateful layers) are features when each wins on
  measured cost, memory, precision or determinism. `rhi` targets Metal/Vulkan; window/input/audio
  use SDL3; OS splits use build tags with identical signatures. One Slang source generates SPIR-V,
  MSL and bindings (never hand-edit).
- **Kai is a copy.** `kai/`, `store/`, `transport/` and `docs/KAI_FORMAT.md` are those of
  mirai-engine/kai at the commit in `kai.lock`: never edit them here,
  [change them there](.agents/skills/mirai-kai/SKILL.md#change-kai) and run `scripts/sync_kai.py`.
- **No legacy or backward compatibility.** Version formats, APIs and protocols, update in-repo
  consumers (`demo/`, `templates/`, tests) in the same task, and reject older asset versions with a
  clear version-mismatch error. Deleted items leave no alias, flag or fallback. Decide defaults on
  merit. Register binary asset version steps in `cook/migrate`. Only `mirai migrate <project>`
  runs them, replacing each outdated file once under the workspace writer lock.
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
  text (no IME/HTML/CSS/browser). Game UI allows animations; editor UI animation and help-text
  rules live in [mirai-editor](.agents/skills/mirai-editor/SKILL.md#invariants).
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
- **Game projects.** Build original games with
  [mirai-gameplay](.agents/skills/mirai-gameplay/SKILL.md) (never pull in `mirai-porting` unless
  porting or remastering an existing game). Verify against `mirai docs` or the owning engine
  skill/source before claiming a Mirai feature is missing, writing boilerplate/workarounds or
  logging an engine limit (cite exact `file:line`). Raise real engine defects and authoring
  friction instead of adding game-side workarounds. Read and update the project root `AGENTS.md`.
  Keep verification proportional: for small targeted tweaks on an already-verified game (hiding a
  mesh, tuning a value, changing UI text, fixing one isolated bug), run only `mirai check`, the
  1–2 touched scenarios (`--no-gpu`, no `--rollback`) and at most 1 quick capture.
  This sanity check cannot yield a visual, feel or QA `PASS`.
  Run full suites, `--rollback`, `asset verify` and live QA
  ([mirai-playtesting](.agents/skills/mirai-playtesting/SKILL.md)) only at major milestones (first
  playable build, major gameplay/camera/combat/render overhaul, or explicit QA request), and never
  run engine tests when engine code did not change. Never certify a new build on CPU tests alone.
- **Ports & remasters.** When porting, remastering or remaking an existing game, also follow
  [mirai-porting](.agents/skills/mirai-porting/SKILL.md) (and
  [mirai-asset-stylization](.agents/skills/mirai-asset-stylization/SKILL.md) for grounded stylized
  asset conversion): extract ground-truth values from source before tuning by eye, adapt gameplay
  to Mirai's native systems and keep large engine refactors separate. Enforce the porting skill's
  extraction, `zword` and content usage gates on every port.
- **Less code, faster.** One piece of data, one place, one writer; compute on change, not per
  frame/pixel; optional features live in plugins. Judge simplifications by net surface simplicity
  and total code removed across engine and games (`git diff --shortstat main...HEAD -- '*.odin'
  ':!*_test.odin'`, same `*.slang`), else explain why. For perf work, measure once at
  integration/close with `mirai bench compare --base main` in dev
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
  [architecture](docs/ARCHITECTURE.md), [workarounds](docs/ODIN_WORKAROUNDS.md),
  [Kai's formats](docs/KAI_FORMAT.md), `game/`, `oceanography/` and active `PLAN_*.md`.

## Common commands

- Batch touched packages in one command per step. For example, run `mirai check std/base std/jobs`
  then `mirai test --no-gpu std/base std/jobs`. Mirai shares preparation and runs CPU suites in
  parallel under its own limits. Keep file filters after their package for focused tests.
  Use `mirai check --all` for a checkout sweep, including new packages before `git add`.
  See [checks and tests](.agents/skills/mirai-projects/references/projects.md#checks-and-tests)
  for concurrency limits, rerunning failures and native coverage.
- Full table:
  [common commands](.agents/skills/mirai-projects/references/projects.md#common-commands). Commands
  build in dev; `--release` only when the owner asks. Single writer per workspace: offline CLI
  writes directly under a workspace lock only when no editor holds the project, and routes writes
  through RPC when an editor session is open. Drive open editors via `mirai session start`, `mirai
  rpc`/`capture`, `mirai session stop` (never hand-launch `mirai-editor`, write HTTP clients, or
  wrap `rpc` in `json.load`/`sleep` — use `--select`/`--wait-until`).
- Remote sessions (optional, when driving another machine) follow the
  [remote-session notes](.agents/skills/mirai-agent-api/references/api.md#remote-sessions). Search
  with Grep or `rg pattern <dir>` (never `grep -r` from root; close `$(...)` with `/dev/null` or
  `xargs -r rg`).

## Verification

| Role | Required checks | Forbidden |
| --- | --- | --- |
| **Subagent / Worktree** | `mirai check` + focal `mirai test <pkg> <file>_test.odin` (`--no-gpu` unless GPU changed) + domain smoke check (`check_docs.py --fix`, `check_ui_style.py`, project build, or offline CLI smoke); run `mirai session start --sandbox` only when touching editor/render/live flows and holding a GPU turn (stop it when done, never publish by default). | **NEVER** `mirai render check`, `mirai bench`, or full-package GPU sweeps. |
| **Integrator (per batch)** | `mirai build editor`, touched packages (`--no-gpu`), `mirai play test demo --rollback`, `mirai play test templates/game --rollback`, `mirai scene check`; if GPU changed, GPU suite with validation + `mirai render check --fast` (or `--views`) once at batch close. Clean conflict-free merges need only `mirai check`. | Duplicating prior clean runs or running suites unaffected by the diff. |
| **Release / Multi-branch close** | Full test suite with validation + full [render check](.agents/skills/mirai-rendering/references/verification.md#render-check) + game build on an idle machine. | Running while other GPU jobs are active. |

- **Visual and feel QA.** For Modes 2 and 3, only a fresh independent reviewer subagent may
  judge the work. Never review your own edits. Follow the
  [policy](.agents/skills/mirai-playtesting/SKILL.md#reviewer-policy-shared-by-mode-2-and-mode-3)
  for evidence and reuse that reviewer thread for both fix rounds before escalation.
- **Solo changes** include integrator checks, a live call per touched flow, and validation-clean
  captures (`mirai capture --reference` for render/import, `capture` with `ui` for editor UI; max 2
  author iterations for evidence collection only; crop/zoom with `mirai image`). Verify real paths
  early for protocol, auth or persistence changes.
- **Iterate fast.** Run targeted tests or `--failed`; run the touched package once at the end.
  Confirm what renders via `scene.inspect`/`render.inspect_entity`, then hot-edit in one dev session
  (`material.program.edit`, `mirai shaders --project P`, or `mirai build editor`). Live edits write
  to disk immediately: use Kai by default (`mirai session start --sandbox` in
  place; `mirai kai branch <name> --in <folder>` for a folder of its own), and never `publish`
  unless the owner asks.
- **Tests.** Extend existing tests first; one table-driven test per invariant in the owning layer,
  failing without the fix. Keep non-GPU tests in non-GPU files. Never delete a failing test to land;
  report platform-only paths with command and expected output.

## Parallel work and token discipline

- **Branches & integration.** Branch from the integration branch (else `main`), update from it once
  at hand-off, and land shared contracts first. Integrate in batches of 3–5; fix <=20-line fallout
  in place, send larger defects back. Research subagents never edit versioned files.
- **Machines & processes.** One agent uses a machine's GPU at a time
  ([turns](.agents/skills/mirai-projects/references/build.md#turns-between-processes)): run local
  GPU verification directly on the active machine (Linux/Windows for Vulkan, macOS ARM64 for
  Metal); remote sessions are optional when a separate machine is used. Never kill processes you
  did not start or by name (`pkill`, `killall`, `taskkill //IM`); use `mirai session stop
  --orphans`.
- **Waits & reports.** Wait in foreground up to 15 min; run longer jobs in background and read on
  completion (never poll with `sleep`/`until`/`tail -f`). Never end a turn while work runs. Briefs
  state taste, simplest form first, deliverable, done criteria and proving test. Delegate reports
  are final replies <=150 words without raw diffs/logs, naming every failing test.
- **Efficiency.** Child sessions avoid spawning subagents except for large independent slices. Use
  medium effort for research/docs/clean merges, high for implementation, xhigh for architecture;
  for Astra 6.3 use `low` or `medium` effort (never `persistent`). Read just enough (`rg -m`,
  `--select`, `--quiet`, `tail`, parallel searches); never read other sessions' transcripts.
