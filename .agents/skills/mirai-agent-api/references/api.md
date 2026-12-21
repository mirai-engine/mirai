# Server, protocol and CLI

Code: `editor/api/` (`api`), `editor/api_server.odin`, `editor/api_*.odin`, plugin `editor/`
parts, and `tools/mirai/rpc.odin`, `mcp.odin`, `session.odin`, `capture.odin`.

## The server

- Listens on `127.0.0.1:api.DEFAULT_PORT` (`--api-port N`, `--no-api`). Busy default picks a free
  port; busy explicit port disables API. `--api-port 0` (used by `mirai session start`) always
  picks an ephemeral port so tools only reach sessions via `api.json`. Exceeding
  `API_METHOD_CAPACITY` disables API.
- Writes `<project>/.mirai/api.json` (`api.Port_File`) on open, deletes on close.
- Accepts only `POST /rpc` (JSON-RPC 2.0) and `POST /mcp` with `Content-Type: application/json`,
  `Content-Length`, loopback `Host`, and no `Origin`. HTTP rejections return a JSON-RPC error.
- Preallocated buffers (`api.Server_Desc`): response overflow -> `-32000`, temp OOM -> `-32603`.
  No `id` = 202 notification; empty batch -> `-32600`. `API_VERSION` (`editor/api_server.odin`)
  bumps on incompatible changes.
- Polled **once per frame** on main thread. Manual headless (`--headless` without `--frames`)
  waits on sockets (`api.server_wait`) and runs `api_jobs`/`ai_poll` between frames.

## AI turn context

- `X-Mirai-Ai-Task` (`<conversation-id>-<sequence>` or `agent-<serial>`) resolves to
  `Call.client_tag` and clears after each call (HTTP 400 if empty, oversized for
  `api.Conn.client_tag`, non-printable/spaced, or conflicting duplicate).
- Editor sets `MIRAI_AI_TASK` + `MIRAI_API_PORT` (`api.*_VARIABLE`); `mirai rpc`/`mcp`/`texts`
  forward the task only to that port.
- Turn must be Running on the active document (else `-32000`). After `finish`, reads succeed and
  writes fail. Tagged turns list core tools by default, including `Turn` methods such as
  `finish`, `agent.spawn` (main chat only), `chat.note`, `memory.save` and `view.viewport`.
  Turns cannot call `engine.shutdown`, `scene.open` or `scene.new`. Tagged writes close user
  gestures and attribute new transactions to the turn
  ([change review](../../mirai-editor/references/ai-review.md)).
- `X-Mirai-Client` -> `Call.client_name` (`< api.CLIENT_NAME_BYTES`, omitted when tagged):
  `--client` > `MIRAI_CLIENT` > `CLAUDECODE=1` (`claude-code`); `mirai mcp` takes `clientInfo.name`
  ([external agents](../../mirai-editor/references/ai-tasks.md#agents-outside-the-editor)).

## Sessions

`mirai session start|restart|stop|status|sync [project]` manages a detached headless manual editor
([`subprocess.detached`](../../mirai-std/references/subprocess.md)) via `.mirai/session.json`,
`api.json`, and `.mirai/session.log`.

- `start` builds (unless `--no-build`) and waits up to `--timeout`, counted again each time the
  `mirai: compiling shaders N/M` the editor logs on a cold driver cache rises (shown on stderr
  every 10 s); a stall names the count and asks for a larger `--timeout`. Live headless sessions are
  reused (warns if binaries/library are stale); windowed editors are never reused/closed (fails
  with pid); unresponsive headless needs `stop --force`. `restart` keeps prior mode/args.
- **Sizes**: `--size WxH` (start, restart) is what the view renders, the one meaning of a size every
  measuring command takes (`bench compare`, `bench flight`). It implies `--native-resolution` unless
  `--no-native-resolution` keeps the configured resolution or the editor argument `--render-scale
  P` draws P % of it (the view then spans the size). The tool opens a window of that size,
  reads `graphics.status` after a frame and, when panels and bars take part of it, opens once more
  in a window larger by what they take (`headless_fit`, `session_fit`). A Render resolution under H
  lines, a build whose `graphics.status` has no `rendered`, or a reused session of another size
  fails. Editor `--width`/`--height` are the window.
- **Open-session builds**: `build.engine_unlock` retires running binaries to
  `.mirai/engine/<mode>/retired/`. `mirai build editor` invokes `build.start` target `built`
  (hot-swaps compatible libraries/shaders or restarts preserving docs; `Session.program` tracks
  launch stamp; [binaries](../../mirai-projects/references/projects.md#engine-binaries)). `mirai
  build engine` only lists running sessions.
- **Copies**: `start --copy` takes the project, its caches, its shader generation (so
  `--copy --no-build` loads the package materials) and its builds, each file a clone where the
  volume shares blocks (APFS `clonefile`, Btrfs/XFS `FICLONE`; `base.file_clone`), else a
  copy. `bench compare`, `bench flight` and `play audit --copy`, which never write assets, link
  `assets/` to the project's instead (symlink, or junction on Windows; `read_only_assets`), and
  deleting the copy deletes only the link.
- **Sandboxes**: `start --sandbox` opens a Kai-tracked project in place inside a Kai sandbox
  (`cook/kai.sandbox_enter`, zero bytes copied, no `.mirai/tmp` copy) and `stop` restores every
  file to its pre-session state (`sandbox_leave`). Mutually exclusive with `--copy`.
- `stop` quits cleanly, restores `--sandbox` projects (the default for agent experiments; never
  publish unless asked; [AGENTS.md](../../../../AGENTS.md#verification)) and deletes `--copy`
  copies. Only sessions with a GPU hold
  [GPU turns](../../mirai-projects/references/build.md#turns-between-processes) and close
  automatically after `api.SESSION_IDLE`. Stop `--no-gpu` sessions explicitly.
- **Orphans**: `status` lists unowned `.mirai/engine/` editors; `stop --orphans [project]` kills
  headless orphans, closes the sessions whose owner ended (`Session_Record.owner`: the nearest
  ancestor of `session start` that is no shell or launcher, as the agent) and removes dead
  `--copy` dirs (guarded by `SESSION_COPY_LOCK`). It is what an agent runs instead of killing.

## `mirai capture`

`mirai capture [project]` (`CAPTURE_USAGE`; default `.mirai/captures`) reuses or opens+closes a
session, loads scene, sets camera, runs `capture` (`of:"Scene"`), reads `engine.diagnostics`, and
prints JSON (`validation`, `console`, `stats`, `diff` via [`mirai image`](image.md)). Exits 1 on
validation errors or SSIM < `--threshold`.

- `mirai capture demo --of Game --out hud.png` needs active Play. It uses the game's camera
  and includes its HUD. `--size WxH` lays out the camera and HUD at that aspect.
  RPC `ui:true` captures the entire editor window.
- `--preset Low|Medium|High|Ultra` applies to the image only. Check `preset` and, when
  `settling` is true, `settling_reason` for GI probes, exposure or textures still pending.
- `--hdr` (Scene only) also writes the image before the tonemap (linear Rec.709, exposed,
  unclipped) as `x.exr` beside `x.png` (RPC `capture` `hdr:true`, answer `exr`), for
  `mirai image diff --metric flip`.
- The default `--of Scene` resets the window clock (`seconds=0`). `--repeat` reloads and compares
  against `REPEAT_SSIM`. `--view` sets and restores `editor.view_mode.list` (`collision` has no
  lines). `--frames 0` waits for texture streaming.
- **Named cameras (`captures.mirai`)**: `--camera NAME` uses view's scene/pose/plan size & frames.
  `--plan` captures all views (`--views`, `--references` default `bin/references`, `--write`,
  `--repeat`); exits 1 on validation error, missing ref, or SSIM below view `threshold`.

```sh
mirai capture demo --camera main_overview --reference demo/bin/references/main_overview.png
mirai capture demo --plan --views main_overview,church --repeat
```

## `mirai record`

`mirai record [project]` (`RECORD_USAGE`) borrows a session, loads `--scene`, starts/stops Play if
needed, calls `play.record`, prints result + validation, and exits 1 on validation errors.

## `mirai play test`

`mirai play test [project] [scenario...] [--rollback]` runs `play.scenario.run` for named
[scenarios](../../../../docs/game/testing/scenario.md) or all `tests/scenarios` (auto-building
editor if code changed). `--rollback` requests per-tick snapshot and replay verification in
standalone play (`rollback:true`). Use a `network` header for stepped multiplayer runs, selecting
a peer with `params.player`. Exit codes are 0 for pass, 1 for failure and 2 if unable to run.

## `mirai ui` and `mirai scene`

The [text commands](../../../../docs/game/assets/text-sources.md) use `cook/author` for
[`ui.inspect`/`ui.write`](../../mirai-plugins/references/ui-inspector.md#api) and
[`scene.inspect`/`scene.write`](methods.md#scene) documents.

- `mirai scene` (including `.prefab`), `ui`, `records` and `texts` support offline authoring without
  an editor. Use `mirai rpc` with an open editor for visual VFX (`.particle`) and animation
  (`.character`) authoring.
- `scene read|write|patch` refreshes `.mirai/gen/world_schema.bin` from source when missing or
  stale. It checks source paths, sizes and modification times and uses portable layouts and
  constant defaults without compiling the game. Fix syntax errors in files that declare
  components. An edit that needs an unevaluated default requires the editor.
  UI, records and texts carry their own schemas. The asset scan reuses `.mirai/registry.idx`
  entries with matching path, size and modification time. Batch reads and edits open once.
- `scene read` returns an opaque `revision`. Pass it to `scene patch` or `scene write` with
  `--revision R` to protect the interval since that read. The JSON field alone is metadata.
  Reread and reapply your changes if the revision expired.
- The editor holds `.mirai/writer.lock`. `author.read` returns the document and workspace revision
  together (supports `root`, `entity`, `name`, `component` and `summary` filters for scenes). The
  CLI verifies the workspace and PID and sends edits to `author.apply` for one undo step. Without
  an explicit revision it uses a fresh `author.revision`. A stale revision, disk conflict, busy or
  unreachable editor fails the edit. Offline the same lock covers the batch and an explicit
  revision guards one scene or prefab by file contents.
- `scene patch` merges by default. `scene write` replaces by default. Both use `scene_apply`
  and preserve existing ids. New files receive path-derived ids.
- `ui describe [Kind]` lists kinds or properties. `ui paths <asset> <node> <binding> [prefix]`
  queries game types. `ui read` accepts `--node N`.
- For `scene`, `ui` and `records` writes and patches, follow each asset with a path, `--file path`,
  inline JSON or `-` for stdin (once per batch).
- **Checks and library**. CLI UI read, describe, write and patch work without a current editor
  library. Build the editor for `ui paths`, `ui check`, `records check` and `scene check`.
  `ui check` validates binding paths and `@(draw)` procs (node names checked at runtime via
  `gui.names`). `scene check` verifies lossless round-trip of tracked assets.
- **Scene doc**: `{"entities": [...]}` supports `preset`, `prefab` (`asset.scene_instantiate`,
  path/id alone or `{asset, root}`), overrides, and preserves unknown components.

```sh
mirai scene read control/control.scene --project demo --out /tmp/control.json
mirai scene write control/control.scene /tmp/control.json --project demo
mirai scene check --project demo && mirai ui check --project demo
```

## `mirai rpc`

```sh
mirai rpc camera.set position=[0,2,8] target=[0,1,0] --project demo
mirai rpc build.start --project demo
mirai rpc build.status --project demo --wait-until 'phase=Built' --select phase,ok
mirai rpc batch --project demo --file calls.json
```

- Params: `key=value` (JSON or string, dot-nested objects), JSON object, `-` (stdin), `--file F`.
- Port resolution: `--port` > `--project` (auto-starts headless session except
  `RPC_NEEDS_OPEN_EDITOR`) > `MIRAI_API_PORT` > enclosing project > `DEFAULT_PORT` outside
  projects. Crashed/hung editors are never auto-replaced (fails with pid + log tail).
- Waits while editor is alive and using CPU (`--timeout S` caps call/wait). Exit: 0 ok, 1 error
  (`{"error":{...}}` stderr), 2 usage. Client codes: `-32099` unreachable, `-32097` timeout,
  `-32096` closed/restarted, `-32095` hung (`api.CLIENT_HUNG_SECONDS`), `-32098` bad JSON-RPC,
  `-32601` unknown method.

### Fields and waits

Server reserved params (sent by `--select` and `--wait-until`):
- `_select` (`"a.b,c[0].d"`, negative indices, numeric array keys): returns only selected paths;
  missing paths appear in `note` (exit 0).
- `_wait_until` (`<field><op><value>`, ops `=`, `==`, `!=`, `<`, `<=`, `>`, `>=`) +
  `_wait_seconds` (max `api.WAIT_UNTIL_SECONDS`): read-only methods only (`-32602` on mutating or
  in batch); polls per connection without blocking other clients; cancelled via
  `notifications/cancelled` (`-32094`); survives `-32096` restarts; timeout returns `-32097` with
  `data:{field,value}`. A `capture` filmstrip (`count` or `segments`) advances Play and rejects
  `_wait_until` even though single captures can be polled.

A handler whose work runs off the frames (a thread that asks a server) never waits for it: when
`Call.can_wait` (the request is alone in its body) it starts the work, keeps a ticket in
`Call.kept` and sets `Call.waits`. The server writes nothing, keeps the request on its connection
and calls the handler again every `api.WAIT_WORK_PAUSE` with `retry` and what it kept, until it
answers or fails; other clients are answered meanwhile. `api.kept_waits` says whether the request
of a ticket still waits. Without `can_wait` (a batch, a scenario step) the handler fails the call
(`editor/api/fields_test.odin`).

### `mirai rpc describe`

Calls `engine.describe`: no args -> core index + plugin list; plugin/`editor`/prefix -> area
summaries; method(s) -> flags, params (type/bounds/unit/default/required), example, result fields.
A name no method starts with -> the word search below.

- **A plugin, active or not** (`card`, `editor/api_plugin_card.odin` through
  `Server.plugin_card`): why it is active (`project.mirai`, a dependant, automatic) or the
  `project.set` that activates it and what comes with it; its components from the sources of its
  runtime (`build.components_declared`) with their rows in the open scene; its presets (recipes);
  with an editor, the cost of its loop functions (`Step_Info.plugin`, `App.step_ns`) and its
  problems (`core.report` codes `<plugin>.`). Derived on each call: no list to keep. GPU passes
  carry no plugin. Read them by name in `engine.status`. Pass `detail:true` for the full
  `gpu_timings`, `counters`, `functions` and `shadow_maps` breakdowns.

- **No editor running:** with a project (`--project` or the current folder) and no open editor,
  the import program registers the methods over the project's library (built first if stale) and
  answers through `editor.describe_command`. If the library fails to build or load, a notice
  explains that discovery uses editor methods and source declarations. Game and plugin methods
  may be missing. No session starts.
- **`mirai rpc describe --search WORD`** uses the live session by default. It sends
  `{"search":"WORD"}` to `engine.describe` and matches the joined query as a case-insensitive
  substring of each registered method's name, full summary or plugin name.
  Both live and offline searches include components, records, named values, input actions,
  presets, inactive plugins and public Odin helpers by signature or documentation. Use
  `--offline` to force local discovery, including for an exact method or type name.
- **Unknown method & bad params** (RPC, MCP, `batch`): unknown-method errors name the closest
  method (`entity.create` -> `scene.write`) and up to 5 similar names without dumping usage.
  Invalid params include compact `error.data.usage` (<= 1024 bytes: required fields, offending
  field, 1-line example, and a `mirai rpc describe <method>` hint).

## `mirai mcp`

`mirai mcp [--project P|--port N] [--timeout S] [--plugins core|A,B|*] [--client NAME]` bridges
stdio JSON lines (<= `MCP_MAX_LINE`) to `POST /mcp`.

With an editor running, external clients get three tools by default. `docs` reads game docs
(omitted without a docs root), `engine_describe` discovers methods, and `call` runs any method,
including `batch`. Pass `methods` to `engine_describe` for JSON schemas, or `prefix` or `plugin`
for summaries and guides. Put `_select` and `_wait_until` inside `call`'s `params` object.

- `--plugins` sets `X-Mirai-Plugins`. Use `core` for common editor methods, `animation` for just
  that plugin, `core,animation` for both, or `'*'` for every external method. Even `*` omits
  `Turn` methods outside [editor turns](#ai-turn-context).
- With `--project`, re-reads `api.json` per message; without an editor, answers `initialize`
  (`listChanged:true`), `docs`, and a placeholder `call` that starts the session, sending
  `notifications/tools/list_changed` when an editor appears. Without `--project`, retries every
  `BRIDGE_RETRY` s.
- `.mcp.json`: `bin/mirai mcp` in engine repo; `mirai mcp` in projects (`mirai setup path`).

### MCP over HTTP

`POST /mcp` implements [MCP](https://modelcontextprotocol.io/specification/2025-11-25/server/tools)
(`MCP_VERSIONS`, stateless).

- **Streaming & cancel**: `tools/call` with `_meta.progressToken` + `Accept: text/event-stream`
  streams `notifications/progress` then final answer. `notifications/cancelled` cancels waiting
  calls (`-32094`; aborts pending `play.start` while builds continue).
- **`initialize`**: `_meta` gives `engine_version`, `process_id`, `project`, `project_folder`.
- **`tools/list`** follows the [stdio defaults](#mirai-mcp). Send the same `X-Mirai-Plugins`
  on every page and pass `nextCursor` back as `cursor`. Direct tool names replace dots with
  underscores. There is no `outputSchema`. Unlisted methods remain callable by direct tool name
  or through `call` with the dotted method name. Each method still checks its own preconditions.
- **`tools/call`**: result as JSON text only (`isError:true` on error). `api.call_image` appends
  PNG (`capture`, `view.viewport`) or falls back to path. Malformed JSON -> `-32603`, overflow ->
  `-32000`.

```json
{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{
  "name":"call",
  "arguments":{"method":"scene.inspect","params":{"limit":5,"_select":"path,entities[0].id"}}
}}
```

## Method conventions

Plugins register via [API providers](../../mirai-editor/references/extensions.md#api-methods)
(rebuilt on reload without dropping sockets).

- **Entities & assets**: entity params (`Api_Entity_Text`, `x-entity`, `api_call_entity`) accept
  name, `Parent/Child`, id, or Play handle; ambiguous names error with candidates; results return
  `0x` + 16 hex digits. Asset fields accept relative path (with/without ext) or 32-hex id; results
  return ids.
- **Coercion & matching**: `api.params_shape` normalizes singular/plural keys, scalar <-> 1-item
  array, number/bool -> string. `base.name_find` fuzzy-matches components/enums/keys/presets
  (unique match only; API input only, binary assets exact).
- **Struct schema**: fields are required unless tagged `optional` (defaults/zero; empty optional
  result fields omitted). Supports `text`, `[]T`, `serial.Json`, `min`/`max`, `label`, `unit`
  (`x-unit`), `clamp` (marks `_clamped`), `trim`. Unknown keys/bad types return `-32602` with
  `serial.text_error_message`, `data.usage`, and `data.unknown_field`.
- **Values & flags**: enums by name, bitsets as name arrays, non-finite floats as
  `"nan"`/`"inf"`/`"bits:0x…"`, local transforms (`rotation_deg`, meters, scale; `world_position`
  read-only), no `transient` fields. `Call.raw` carries normalized JSON; `writes_result` for
  manual writers. Wrong editor mode -> `-32001` with `data.fix`. Flags live in `api.Method_Flag`.

## Concurrency, transactions and undo

- No revision tokens: field-level (or whole-file for `*.set`, `animation.modifier.set`,
  `skeleton.*`, `material.program.edit`) last-writer-wins.
- Before edits, server cancels active gizmos and closes user gestures
  ([document](../../mirai-editor/references/document.md#edits-and-undo)). Every edit is an atomic
  transaction (`edits_begin`/`edits_commit`/`edits_cancel`) creating 1 named per-author undo step
  (`history.*`, [undo per author](../../mirai-editor/references/document.md#undo-by-author);
  `ai.revert`/`ai.review.accept`/`ai.retry`:
  [review](../../mirai-editor/references/ai-review.md)).
- During Play/Simulate, edits target the document/assets (written on stop); viewport tools and
  `physics.settle` wait for Edit; `simulation.apply` commits transforms in one undo
  ([methods](methods.md#simulation)).

## Remote sessions

When driving an editor on another machine, start a headless session there (`mirai session start`),
forward a free local loopback port to the remote ephemeral port reported in `api.json`, and target
it with `mirai rpc --port <local-port>` (since `--project` resolves only local projects). Stop the
remote session with `mirai session stop` when finished so its GPU turn and lock are released.
