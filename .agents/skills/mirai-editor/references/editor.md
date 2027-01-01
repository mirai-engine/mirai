# The editor

`editor.launch` loads the project library and calls `editor.run`: session open, frame loop, close
([binaries](../../mirai-projects/references/projects.md#engine-binaries)). The editor holds no game
types: it acts through `core.World_Info` over `World` and `Editor_World`.

## The session

The window outlives the project: live collaboration closes the application, unloads its libraries
and opens the shared checkout in the same window, keeping the API listener and the original port
file. On leaving, or if the open fails, the local tabs reopen from disk with fresh histories. Only
the first open takes startup requests such as `--join`.

- `Session` is an `Editor_World` `@(storage)` that links the storages per area; `Prefabs`, `Collab`
  and `Api` are reached with `core.world_storage_of`.
- `edited_world(s)` is always the document. `shown_world(s)` is the watched run, the Play or the
  document. A new procedure must choose one on purpose. `status(s)` summarizes the state.
- Paths are absolute with `/`. An empty `engine_root` disables Build. `view_cut` discards temporal
  render history.

## Arguments

An unknown argument prints the usage. Exit codes are the `EDITOR_*` of `editor/editor.odin`.

- `--headless` without `--frames` serves the API and advances only when asked, polling builds,
  network Play and collaboration meanwhile. `--frames n` runs `n` frames and exits.
- **Handoff.** Launching a window on a project whose headless session runs from the same binary
  folder shows that session (`editor.show`) and exits; manual stepping ends. If it is busy too long
  the launch fails instead of stealing the port file. `--launcher`, `--frames`, `--share` and
  `--join` always open their own process.
- `--headless --no-gpu` skips the editor loop and the renderer: Play still runs game UI and
  simulation, but editor steps, viewport tools and captures need the GPU.
- `--density` requires `--headless`. `--hidden` runs a hidden continuous window.

```sh
mirai-editor --project ./demo --scene main.scene --headless --density 1.5 --frames 8 \
  --capture bin/shot.png
```

## The editor loop

The editor runs its own steps around the phases of the game. In Play it runs all but `fixed`, which
is the game's; in Edit `dt` is 0.

- In interactive Edit a settled viewport stays on screen while steps, UI layout and services keep
  running; the renderer
  [checks view and UI separately](../../mirai-rendering/references/views.md#frame-and-views). FPS
  counts fresh images only. Play, explicit advances, captures and profiling always draw.
- Unfocused and idle outside Play it runs slower; a session's transfers do not wait for its frames.
- A plugin orders its steps `after` those of the editor: `editor_begin` (`input`), `editor_tools`
  (`frame`) and `editor_panels` (`ui`) ([package rules](extensions.md#package-rules)).

## Play

Play is an in-process copy of the document's world on the same GPU and library. It ends open edits,
flushes files and starts the clock at 0. It never writes to disk
([the file is the state](document.md#the-file-is-the-editors-state)). Open, New, Import and prefab
operations need `Edit`; API scene edits still write the document.

- **Input.** F1 releases mouse and keyboard, as do losing focus and a desktop screenshot; a click in
  the scene recaptures. F5, Shift+F5 and Esc stop, F6 pauses. With input captured Tab is the game's
  alone.
- **Pause.** A user's pause starts the editor camera at the game's eye, with its roll and lens. One
  started by `play.step` keeps the game camera and steps exact ticks while networking continues
  ([tick](../../mirai-networking/references/multiplayer.md#the-tick)). Stop restores the edit camera
  and selection.
- **Gamepads** follow
  [visible players](../../../../docs/game/character/actions-seats.md#controllers-in-editor-play);
  explicit choices are reserved before automatic ones. Detached runs keep their scripted slots.
- **Agent runs.** `play.start` inside an AI turn creates a detached offscreen run that advances only
  with `play.step`, without `simulate` or `play.pause`. All runs end when the document changes.
- **History.** A run that is not networked records frames and keyframes. `play.seek` replays with
  `Time.resimulating` set (no audio, network or duplicate problems) and returns `matches`, whether
  the replay gave the recorded state. A paused edit or reloaded content updates the keyframe and
  drops later history. Resuming jumps to the newest unless `here`. After Stop the last run stays for
  `play.history` and `play.seek`. A range on the time strip can go to the
  [chat](ai-tasks.md#assets-of-a-message).
- **Recording** (`play.record`) clears prior output, steps a fixed `1/fps` and mixes audio by
  itself. Intermediate simulation ticks skip the editor draw so consecutive recorded images
  share the same temporal history. The recording camera updates indirect light on every draw,
  including warmup.
- **From a place.** Play from here or from the camera feeds `scene.Play_Origin`
  ([spawn points](../../mirai-gameplay/references/control.md#spawn-points)).

```sh
mirai rpc play.start '{"from":"Camera"}'
mirai rpc play.seek '{"to":"15"}'
mirai rpc play.history '{"verify":true}'
mirai rpc play.pause '{"paused":false,"here":true}'
```

## Watching another run

`Watch` views the run of a turn without stopping any run; the user's Play keeps going unseen without
input. It is read-only: edit procedures, gizmo, tools, Details and commands that change are off,
while API document edits still work. It ends when the run ends, the document changes or the user
plays.

## Networked Play

The `multiplayer` plugin provides it
([provider](extensions.md#a-plugins-game-and-player-processes),
[multiplayer](../../mirai-networking/references/multiplayer.md#networked-play)); without it
`play.start` with `online` fails naming it.

- The first player runs in the editor. The others are `mirai-player --attached` processes that share
  the editor's loaded library, so nothing recompiles, and draw into tiles of the editor through a
  shared texture, or in windows of their own
  ([host](../../mirai-core/references/host.md#the-player)).
- A click sends keyboard and mouse to a tile and F1 releases them. Lost input never leaves a key
  held: an overflow resets the focus first.
- `play.step` advances only the group of its owner. Stopping a network game frees its worlds and
  keeps no replay.
- The number of local players overrides the scene's
  ([seats](../../mirai-gameplay/references/control.md#seats)).

## Simulate

`play.start` with `simulate:true` runs a full local copy with neutral input, without screen UI or
game cameras. Stop discards it, but not what it did to external files or services.

- With `physics`, the move and rotate gizmos drive bodies kinematically and give back their type
  without residual velocity. Esc reverts the gesture. Resizing asks to stop.
- **Apply transforms** stops Simulate and writes the selected poses in one undo, without runtime
  entities or velocities.
- **Settle** (`physics.settle`, Drop to rest) drops the selection on a copy with every other body
  frozen, until rest or a cap of ticks
  ([extensions](extensions.md#simulation-and-pose-confirmation),
  [API](../../mirai-agent-api/references/methods.md#simulation)).

## Camera preview

Runs like Simulate through a camera of the document. Details edits the copy without undo; Keep
commits the changed lens, `Camera_Follow` and `Camera_Activation` in one step, and Discard or Stop
reverts.

## Figures of whoever works

`editor/presence.odin` draws [agents](ai-tasks.md#agents-in-scene-and-review) and
[collaborators](collaboration.md#what-travels) as transient visual instances without an entity:
never saved, hidden in Play and Watch. Agents route around colliders; collaborators follow their
camera. Editor assets (`editor/assets`) mount at `.editor` and stay out of listings; import their
sources with `mirai import --root editor/assets`.

### Pings

A middle click without dragging marks a point for a few seconds, for everyone in the session.

## Between frames

Requests (New, Open, Import) run between frames in a fixed order. Replacing the scene asks when
agents work or collaboration is active; the API skips that question.

Files written outside the editor need no restart: the assets folder is watched, also before each API
call, so a new file is in the registry at the next call and whatever named it before it existed
loads it then.

## Build and reload

Builds are explicit (`Ctrl+B`, `build.start`); `target:"built"` loads external builds in place.

- **On Play** it compiles first if `game/`, `editor/`, `plugins/` or the manifest changed. Shaders
  publish apart. A failed build keeps the editor running and shows diagnostics.
- **Reload** happens when idle. Engine, plugin, `game/` and `editor/` libraries rebuilt under their
  names swap in place, so a gameplay body edit builds one library. A new project library compares
  `core.world_layout_hash`:
  - **Same layout:** worlds, history and Play continue.
  - **Different layout:** stops networked Play, Watch and previews, and migrates worlds, histories,
    review records and sections. Agents keep running.
  - **Restart:** only when the engine's own ABI or storage layout changes, or a struct outgrows its
    reserve. Documents are flushed and reopen; histories and pending reviews are lost. A host can
    [reopen its session](collaboration.md#the-project).

### GPU that stops working

On a lost GPU the editor restarts (the work is in files); failing again soon exits
`EDITOR_GPU_LOST`. Test with `engine.gpu_lose`. A headless editor whose starting shaders failed
exits `EDITOR_SHADERS`
([failures](../../mirai-rendering/references/shaders.md#failures-of-a-project)).

## Commands and shortcuts

API methods are the only catalog of commands: a menu, shortcut or button is a `Binding` of a method
(`command_bind`). A command run during an open gesture joins its undo step.

- **Context tokens** fill parameters: `$selection`, `$roots`, `$copied`, `$active`, `$shown`,
  `$document`, `$card`. A method never inspects who called it.
- Actions that only change the view or ask the user use `Binding.view`, without a method.
- **One source of availability** (`binding_state`) for the UI and the API (`-32001`,
  `engine.describe` `unavailable`): library generation, modes, target, context and `Api_Method.can`.
- **Shortcuts.** `Ctrl` is `Cmd` on macOS. Two bindings may share a key when they exclude each
  other. They are off during text edits, popups, modals and tool capture, and only `in_game` ones
  run in Play. Copy keeps ids of roots and Paste duplicates those still alive.

```odin
editor.command_bind(s, {
    name = "profiler.toggle", label = "Profiler", menu = .View,
    group = editor.MENU_GROUP_PLUGINS, view = profiler_toggle, state = profiler_state,
})
```
