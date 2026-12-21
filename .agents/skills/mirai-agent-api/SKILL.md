---
name: mirai-agent-api
description: Mirai editor agent API - JSON-RPC and MCP on 127.0.0.1 (`editor/api`,
  `editor/api_*.odin`), the `mirai rpc`, `mirai mcp`, `mirai capture` and `mirai image` commands
  (`cook/image`), the recordings of a game (`cook/movie`), scenarios and the method catalog. Use
  when driving an open editor from an agent or a script, testing a game as a player, capturing and
  comparing frames, adding or changing a method or investigating a protocol error.
---

# Mirai agent API

An open editor serves JSON-RPC 2.0 (`POST /rpc`) and MCP (`POST /mcp`) with the same methods, by
default on `127.0.0.1:7940`. Each scene change through the API is an ordinary undo step. **The
live source of schemas is `mirai rpc describe` (`engine.describe`)**; on any difference with docs,
it rules.

## Map

- Quick debug/audit/capture/playtest recipes:
  [debugging and verification cheatsheet](#debugging-and-verification-cheatsheet).
- Server, AI turn context, sessions, `mirai rpc`/`capture`/`record`/`play test`/`scene`/`ui`,
  MCP, conventions, undo and remote sessions: [server](references/api.md#the-server),
  [sessions](references/api.md#sessions), [`mirai rpc`](references/api.md#mirai-rpc),
  [MCP](references/api.md#mcp-over-http), [conventions](references/api.md#method-conventions) and
  [remote sessions](references/api.md#remote-sessions).
- Cross-cutting method gotchas, error codes, waits, undo, profiling and Play notes:
  [execution](references/methods.md#server-and-execution),
  [viewport](references/methods.md#editor-and-viewport),
  [profiling](references/methods.md#profiling), [scene](references/methods.md#scene),
  [Play](references/methods.md#play), [simulation](references/methods.md#simulation) and
  [assets](references/methods.md#components-and-assets).
- Offline PNG diff, SSIM, FLIP (and HDR-FLIP of `--hdr` OpenEXRs), mottle, stats, crop and zoom:
  [`mirai image`](references/image.md#comparing-images-mirai-image).
- Player testing, scenarios and assertions: [testing like a player](#testing-like-a-player) and
  [scenarios](../../../docs/game/testing/scenario.md).
- AI change review and plugin API providers:
  [ai-review.md](../mirai-editor/references/ai-review.md#change-sets),
  [ai-tasks.md](../mirai-editor/references/ai-tasks.md#api-methods),
  [extensions.md](../mirai-editor/references/extensions.md#api-methods) and
  [editor CLI args](../mirai-editor/references/editor.md#arguments).

## Debugging and verification cheatsheet

Use `mirai rpc describe <method|prefix>` for exact parameter schemas and [api.md](references/api.md)
for session/CLI flags:

- **Preflight & live audit (1 call):** `mirai play audit . --ticks 60 [--budget-ms MS] [--explore]`
  or RPC `scene.audit` / `play.audit`. Returns `{passed, flags, summary}` including `gpu_ms`, VRAM
  spill, UI/input traps, scales, missing programs and rig checks
  ([audit gate](../../../docs/game/testing/explore-qa.md#audit-gate)).
- **Animation in Play vs preview:** `animation.capture` is an isolated preview without physics or
  collision. Verify real Play locomotion with `capture` filmstrips (`every`, `count`, `follow`,
  `debug: ["skeleton","bounds","collision","trajectory","match"]`, `segments`) plus
  `animation.inspect` (`Match`/`Pose`) and `animation.history`.
- **Visibility & perf:** `render.inspect_entity` (`world: "Game"`) diagnoses culling, LOD, pending
  textures and skinning; `engine.diagnostics` reports validation/world problems; `profile.cost`
  ranks mesh/material cost; `profile.capture` (compact by default) summarizes CPU/GPU/VRAM.
- **Bot & playtest:** `play.qa.start` + `play.explore` + `play.qa.report` for automated sweeps;
  `play.observe` combines stepping and reading player/UI/targets in one call (`.claude/agents/
  playtester.md`).

## Workflow

`mirai scene`, `mirai ui`, `mirai records` and `mirai texts` support offline edits without an
editor. Use `mirai rpc` with an open editor for visual VFX (`.particle`) and animation
(`.character`) authoring.

### Driving an open editor

1. Open headless with `mirai session start [project] --sandbox` (Kai sandbox by default; `stop`
   restores files without publishing; `stop --orphans` cleans dead runs). `mirai rpc --project <p>`
   and `mirai mcp` auto-start a headless session on an ephemeral port.
2. Discover schemas with `mirai rpc describe [plugin|method...]`. Use `describe --search WORD` for
   the live index or add `--offline` to include project types and presets. Filter outputs with
   `--select` (`_select` in MCP) and wait with `--wait-until` (`_wait_until`). Capture filmstrips
   advance Play ticks and cannot be polled.
3. Edit entities with `scene.write` (partial patch by default; `replace:true` for full subtree under
   `root`). With `transaction:true`, `batch` undoes in-memory scene and document edits on failure.
   Files already written by `asset.*` or offline multi-document commands persist. Use a Kai
   sandbox (`--sandbox`) to roll back disk edits when the session stops.
4. Verify with `scene.inspect`, `scene.audit`, `render.inspect_entity`, `play.audit` or `capture`.
   Use `history.undo` for the last undo step.
5. After project Odin changes, `build.start` (or `play.start`) compiles and hot-reloads in place.
   After engine/shader edits, `mirai build editor` updates or restarts the open session.
6. Close with `engine.shutdown` or `mirai session stop` (edits are already flushed to disk).

### Testing like a player

1. Send real device input via `play.step` `segments` (`keys`, `tap_keys`, `mouse_buttons`,
   `mouse_delta`, `gamepads`, `press` for UI buttons) so taps, holds and thresholds exercise the
   real input path.
2. Combine `segments` and `trace` (including `view`), assert state (`play.check`) and visibility
   (`view` conditions), and verify key moments with a real `capture`.
3. Save passing checks under `tests/scenarios/` and run via `play.scenario.run` or
   `mirai play test`.

For parallel gameplay checks, each agent runs `mirai session start <project> --copy --no-gpu`.
Use the returned `project` path as `<copy>` in `mirai play test <copy> <scenario>` or
`mirai rpc engine.status --project <copy>`. Always run `mirai session stop <copy>` when done, even
after a failure. This deletes the copy. `--no-gpu` skips the editor loop and keeps game UI.
Omit it for editor UI, viewport tools, captures, rendering or audio checks.

### Checking an image

1. Run `mirai capture [project] --out x.png` (or `--camera NAME`); compare references with
   `--reference r.png --threshold 0.95` and `mirai image diff --out d.png`.
2. On exit 1, inspect `validation_messages`, `console` and `engine.diagnostics` before retrying
   (`textures_pending > 0` = streaming unfinished; `instances_drawn == 0` = empty view).

### Adding or changing a method

1. Register via `api_register` in `editor` or a
   [plugin provider](../mirai-editor/references/extensions.md#api-methods) with typed params/result
   structs ([conventions](references/api.md#method-conventions)). Provide a one-sentence `summary`,
   field `label=` (last tag option), `clamp` on bounds, and `flags`.
2. Populate `call.result` using `call.allocator` for slices. Hand-written JSON requires
   `writes_result=true` and a test checking `api.result_mismatch`.
3. Add to [methods.md](references/methods.md) only cross-cutting behavior the schema does not say;
   bump `API_VERSION` on incompatible changes and update consumers in the same task.

## Invariants

- Methods act on the passed entity; selection is never an implicit precondition and stays unchanged
  unless selection is the method's purpose.
- Entities accept name, path, id or live handle (unique match required); assets accept path or id.
  Answers return `core.Id` (or `0x` + 16 hex handle for runtime entities) and 32-hex `Asset_Id`.
- Loose API input normalization lives in one shared layer (`api.params_shape`, `base.name_find`),
  never per method; saved binary assets stay strict.
- Handlers run sequentially on the main thread between frames; long waits hold the server while the
  editor keeps rendering. Disk edits sync automatically before the next API call (`api_disk_sync`).
- Each scene edit is one atomic per-author undo transaction (`history.undo` only undoes the caller's
  steps; AI turns isolate via `X-Mirai-Ai-Task`). CLI edits guard concurrency via `author.read` /
  `author.apply` revisions.
- Schemas are generated solely from Odin types. External MCP defaults to `docs`, `engine_describe`
  and `call` (`X-Mirai-Plugins` expands `core`, plugin names or `*`; tagged editor turns keep
  their `Core` tools).
- Server request/response buffers are preallocated at open; oversized payloads fail cleanly.
- Collision and animation are edited by project names, never raw indices or bitmasks.

## Verification

| Area | Command |
| --- | --- |
| API core, schema, shaping, MCP, CLI | `mirai test editor/api --no-gpu` |
| Play steps, views, scenarios, audit | `mirai test editor api_play_test.odin --no-gpu`, `mirai test plugins/playtest/editor --no-gpu` |
| Captures, images, movies, sessions | `mirai test cook/image --no-gpu`, `mirai test cook/movie --no-gpu`, `mirai test tools/mirai --no-gpu` |
| Profiling & editor methods | `mirai test editor profile_test.odin --no-gpu`, `mirai test editor api_<topic>_test.odin --no-gpu` |
| GPU viewport / record | `mirai test editor api_viewport_gpu_test.odin`, `mirai test editor api_play_record_test.odin` |
| Live smoke | `mirai session start <project> --sandbox`, `mirai rpc` / `mirai play audit`, `mirai session stop` |

More editor tests: [mirai-editor verification](../mirai-editor/SKILL.md#verification).
