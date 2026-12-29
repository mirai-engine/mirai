# Server, protocol and CLI

Code: `editor/api/` (`api`), `editor/api_*.odin`, the `editor/` part of plugins and
`tools/mirai/{rpc,mcp,session,capture}.odin`. Every command prints its usage.

## The server

- It listens on loopback only and accepts `POST /rpc` (JSON-RPC 2.0) and `POST /mcp` with
  `Content-Type: application/json`, a loopback `Host` and no `Origin`, so no web page reaches it.
- `<project>/.mirai/api.json` holds the port while the editor is open. A busy default port picks a
  free one; a busy explicit `--api-port` disables the API.
- Requests run one at a time on the main thread, between frames; a manual headless editor waits on
  its sockets. Buffers are preallocated: a response too large fails with `-32000`.
- `API_VERSION` rises on incompatible changes.

## AI turn context

- `X-Mirai-Ai-Task` ties a request to a turn of the editor's chat. The editor gives its processes
  `MIRAI_AI_TASK` and `MIRAI_API_PORT`, and `mirai rpc`, `mcp` and `texts` forward the task only to
  that port.
- The turn must be running on the active document. After `finish` it can only read. It lists the
  core tools and those of a turn (`finish`, `agent.spawn`, `chat.note`, `memory.save`,
  `view.viewport`), and cannot call `engine.shutdown`, `scene.open` or `scene.new`. Its writes go to
  its [review](../../mirai-editor/references/ai-review.md).
- `X-Mirai-Client` names an [external
  agent](../../mirai-editor/references/ai-tasks.md#agents-outside-the-editor): `--client`, then
  `MIRAI_CLIENT`, then Claude Code by itself. `mirai mcp` takes it from the client.

## Sessions

`mirai session start|restart|stop|status|sync [project]` manages a detached headless editor.

- `start` builds first (unless `--no-build`) and reuses a live headless session, with a warning if
  its binaries are stale. It never reuses or closes a windowed editor. `--timeout` counts again each
  time shader compilation advances. A session that does not answer needs `stop --force`.
- **`--size WxH`** is what the view renders, the one meaning of a size in every measuring command;
  the tool makes the window as large as bars and panels need. It implies native resolution unless
  `--no-native-resolution` or `--render-scale P`. A session of another size, or a render resolution
  below it, fails. The editor's `--width` and `--height` are the window.
- **`--sandbox`** opens the project in place in a Kai sandbox, copying nothing, and `stop` restores
  every file: the default for agents ([AGENTS.md](../../../../AGENTS.md#verification)). It excludes
  `--copy`.
- **`--copy`** clones the project with caches and builds, sharing blocks where the file system can.
  `stop` deletes the copy. Commands that never write assets link `assets/` instead of copying it.
- `mirai build editor` works with sessions open: it swaps what is compatible or restarts them with
  their documents ([binaries](../../mirai-projects/references/projects.md#engine-binaries)).
- Sessions with a GPU hold a
  [turn](../../mirai-projects/references/build.md#turns-between-processes) and close when idle. Stop
  `--no-gpu` ones yourself.
- **Orphans.** `stop --orphans` closes headless editors without an owner, sessions whose agent
  ended, and abandoned copies. Use it instead of killing processes.

## `mirai capture`

`mirai capture [project]` borrows or opens a session, loads the scene, captures and prints JSON with
validation, console, stats and the [difference](image.md) against a reference. It exits 1 on
validation errors or SSIM below `--threshold`.

- `--of Game` needs an active Play and includes its HUD; `--size` lays both out at that aspect. RPC
  `ui:true` captures the editor's window. The default `--of Scene` resets the clock to 0.
- When `settling` is true the image is not final and `settling_reason` says what is pending.
- `--hdr` also writes the linear image before the tonemap as `.exr`, for
  `mirai image diff --metric flip`.
- **Named cameras** live in `captures.mirai`: `--camera NAME` takes scene, pose, size and frames,
  and `--plan` captures them all against `--references`. `--repeat` loads again and compares.

```sh
mirai capture demo --camera main_overview --reference demo/bin/references/main_overview.png
mirai capture demo --plan --views main_overview,church --repeat
```

## `mirai record`

`mirai record [project]` records Play at a fixed rate through `play.record`, with the same exit
codes.

## `mirai play test`

`mirai play test [project] [scenario...]` runs the named
[scenarios](../../../../docs/game/testing/scenario.md), or all of `tests/scenarios`. `--rollback`
checks a snapshot and replay on each tick. A `network` header steps several peers. The session it
opens takes no GPU, nor its turn, unless a step needs one (`play_scenario_gpu`) or with `--gpu`. It
exits 0 on pass, 1 on failure and 2 if it could not run.

## `mirai ui` and `mirai scene`

The [text commands](../../../../docs/game/assets/text-sources.md) read and write documents with the
same code as [`ui.*`](../../mirai-plugins/references/ui-inspector.md#api) and
[`scene.*`](methods.md#scene).

- `scene` (also `.prefab`), `ui`, `records` and `texts` work without an editor. Particles
  (`.particle`) and characters (`.character`) need one open, through `mirai rpc`.
- **One writer.** With an editor open they send the edit to it (`author.apply`, one undo step);
  without one they take the workspace lock. A busy or unreachable editor fails the edit.
- **Revisions.** `scene read` returns an opaque `revision`; pass `--revision R` to `patch` or
  `write` to refuse an edit over someone else's change. The field in the JSON is only information.
  If it expired, read again and reapply.
- `patch` merges and `write` replaces. Existing ids stay; a new file gets ids from its path.
- `scene` derives component schemas from the source without compiling the game. A syntax error there
  stops it, and a default it cannot evaluate needs the editor.
- `ui paths`, `ui check`, `records check` and `scene check` need the editor library built.

```sh
mirai ui read interface/hud.ui --project demo --summary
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

- JSON results use one compact line. With `--select`, the CLI prints each field separately,
  unquotes strings and keeps objects and arrays compact.
- Parameters are `key=value`, a JSON object, `-` for stdin or `--file F`.
- The port comes from `--port`, `--project` (which starts a headless session if none),
  `MIRAI_API_PORT` or the project of the folder. An editor that hung or crashed is never replaced by
  itself: the error gives its pid and log.
- It exits 0, 1 on an error (JSON in stderr) or 2 on bad usage. Codes of the client: `-32099`
  unreachable, `-32098` bad answer, `-32097` timeout, `-32096` closed or restarted, `-32095` hung.

### Fields and waits

- `--select` (`_select`) returns only those paths: `"a.b,c[0].d"`, negative indices allowed. A
  missing path is named in `note` and does not fail.
- `--wait-until` (`_wait_until`, with `_wait_seconds`) repeats a read-only method until
  `<field><op><value>` holds, without blocking other clients. It fails on methods that change and in
  a batch, and a `capture` filmstrip advances Play, so it cannot wait either.
- **Handlers that wait.** A handler whose work runs off the frames never blocks. If `Call.can_wait`
  it starts the work, keeps a ticket in `Call.kept` and sets `Call.waits`; the server calls it again
  with `retry` until it answers. Without `can_wait` (a batch, a scenario step) it fails.

### `mirai rpc describe`

- Without arguments it lists areas and plugins; with a prefix, summaries; with a method, parameters,
  an example and the result.
- For a plugin, active or not, it says why it is active or what activates it, its components,
  presets, cost and problems. `detail:true` gives the full breakdown.
- `--search WORD` searches the live session. `--offline` also covers components, records, input
  actions, presets, inactive plugins and public Odin helpers, without an editor; if the project's
  library does not build, its own methods may be missing and a notice says so. An `--offline` lookup
  checks that the engine and the library are current only when a file of theirs changed since the
  last one (`.mirai/build/describe.stamp`), and `--search` reads its index of the sources from
  `.mirai/cache/search.index`.
- An unknown method names the closest ones, and invalid parameters include their usage in
  `error.data`.

## `mirai mcp`

`mirai mcp [--project P|--port N] [--plugins core|A,B|*]` bridges stdio to the editor's `POST /mcp`.

- External clients get three tools: `docs`, `engine_describe` (give it `methods` for schemas) and
  `call`, which runs any method. Put `_select` and `_wait_until` inside the `params` of `call`.
- `--plugins` lists more methods as tools: `core`, plugin names or `*`. Methods of a turn never
  appear outside [editor turns](#ai-turn-context).
- With `--project` and no editor, `call` starts the session and the list of tools changes then.

### MCP over HTTP

- Direct tool names replace dots with underscores. An unlisted method can still be called.
- With a progress token and `Accept: text/event-stream` a call streams its progress. A cancellation
  ends the wait (`-32094`); a build goes on.
- Errors come as text with `isError`, and images as PNG, or as their path if they do not fit.

```json
{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{
  "name":"call",
  "arguments":{"method":"scene.inspect","params":{"limit":5,"_select":"path,entities[0].id"}}
}}
```

## Method conventions

Plugins register theirs with an [API
provider](../../mirai-editor/references/extensions.md#api-methods).

- **Entities** are a name, `Parent/Child`, an id or a Play handle (`0x` and 16 hex digits); an
  ambiguous name errors with candidates. **Assets** are a path or a 32-digit id. Answers return ids.
- **Loose input.** One shared layer accepts singular or plural keys, one value for a list, numbers
  for text, and a unique close name of a component, enum or preset. Only API input: binary assets
  are strict.
- **Schemas** come from the Odin structs: a field is required unless tagged `optional`. Unknown keys
  and wrong types give `-32602` with usage.
- **Values.** Enums by name, bitsets as arrays of names, floats that are not finite as `"nan"`,
  `"inf"` or `"bits:0x…"`, rotations in degrees and distances in meters. Transforms are local;
  `world_position` is read-only. `transient` fields do not appear.
- A method refused by the editor's mode gives `-32001`, with the way out in `data.fix`.

## Concurrency, transactions and undo

- Edits through RPC take no revision: the last writer of a field wins, or of the whole file in the
  methods that write one (`*.set`, `material.program.edit`).
- An edit first closes the user's gesture and cancels active tools
  ([document](../../mirai-editor/references/document.md#edits-and-undo)), then is one atomic, named
  undo step of its caller ([undo by
  author](../../mirai-editor/references/document.md#undo-by-author)).
- During Play or Simulate edits go to the document. Viewport tools and `physics.settle` need `Edit`
  ([simulation](methods.md#simulation)).

## Remote sessions

Start the session on the other machine, forward a free local port to the port its `api.json` gives,
and use `mirai rpc --port <local-port>`: `--project` finds only local projects. Stop it when you
finish, so it gives back its GPU turn.
