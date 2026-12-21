# Interface, viewport and tools

The entire editor UI runs in one `ui.Context` per frame (`Editor_Ui.ctx`); `shell_build`
(`editor_panels`) builds bars and panels over the scene viewport. Notices use one-line toasts
(`notify`) or console; component/field help lives only in [inspector](inspector.md#descriptions).

## Layout

- The scene renders only in the unobscured region below the top bar and beside the rail/left panel
  (`App.scene`, `dock_scene_left`, `App.scene_shift`), pixel-aligned via `bars_snap`. `Shell_Rects`
  caches frame rects; `free_region(g, size)` returns the scene area.
- **Top bar (44 pt, draggable):** Mirai menu, View, scrollable scene/prefab/asset
  [tabs](document.md#tabs), toolbar (undo/redo, gizmo/snap/space, camera speed, **Tools** with
  plugin tools + [project panels](#project-panels), agent/collab avatars, Find, inspection mode,
  Graphics, Session, Play/Simulate/players/Apply). Prefabs omit scene graphics and add
  variants/Preview sunlight; Watch hides edit tools.
- **Rail (44 pt) & left panel (320..440 pt draggable):** Create, Content Browser (default),
  Hierarchy, World, AI, [Kai](kai.md#working-copy), Profiler. `DOCUMENT_LIBRARY_TABS` filters tabs
  per document kind (prefab omits World; asset docs keep Content/AI/Kai + optional Hierarchy, no
  Profiler). In Play the panel minimizes and overlays the game (AI opens only when paused; Profiler
  stays open if already open).
- **Profiler tab (`editor/profiler_ui.odin`, `profiler_timeline.odin`):** 120-frame live history
  (click/drag freezes a frame), cards, GPU passes/CPU zones/allocations/loads, and on-demand CPU+GPU
  timeline. Lists both UI Record captures and agent `profile.capture` runs, displaying the exact
  same [reading](../../mirai-agent-api/references/methods.md#profiling) as `profile.summary` and
  `profile.frames` (0-based frame indices, losses, worst frame cause, waits, memory notice).
  *Stacks* beside Memory samples the threads' stacks every ms while recording; such a capture adds
  Functions under CPU Zones: functions by self samples (ms and share; inclusive samples and
  `file:line` in the tip) of both threads, the main one or the workers, with the samples lost and
  how long a thread stood still each, as
  [`profile.samples`](../../mirai-agent-api/references/methods.md#profiling) gives them.
  Clicking a function opens, under it, the first 3 functions that call it and that it calls (by
  stacks shared, as `profile.samples function` gives them), then its hottest instructions (up to 16,
  in the order of the code: disassembly, offset, ms and share of its self samples; the line in the
  tip), as `profile.instructions` gives them.
  CPU Zones, GPU Passes and Functions filter rows by name; a row's tip gives its share of the
  frame as `share`/`total_share`, and `%` (`Layout.profiler_shares`) shows CPU Zones in shares.
  Right click copies a row, filters to its name or, for a zone, part or function, toggles *Ignore
  in totals*: the same list as `profile.ignore`, which drops its own time from every share and an
  ignored function from Functions. A zone's menu also has *Functions inside it*: Functions lists
  the samples taken inside that zone (`profile.samples zone`) until *All* takes the whole capture
  back.
  A capture's CPU Zones end with *Call graph* (`profiler_graph.odin`): the graph the Dot export
  writes, drawn with [`ui.graph`](../../mirai-ui/references/ui.md#graph). It shows the 64 hottest
  zones, or with Stacks the functions around the open one (callers above it). Nodes and edges
  are colored by heat. *Expand* opens it in its own window over the editor (Escape closes it).
  With stacks, double-click a main thread zone to see its functions or a function to center it.
  Choosing a capture without stacks returns the graph to *Zones* automatically.
- **Details (right panel):** shown on selection (or deleted-entity review); replaced by an active
  plugin tool or open project panel (`tool_panel_shown`, stays open across selection changes).
  Floating (default) or Docked (`Layout` preference, stays visible when empty to avoid viewport
  resize). Hidden in Play and entity-picker mode.
- **Drag:** `drag_dropped`/`drag_over` hit-test panels; viewport drops call `viewport_drop`.

## AI panel

[Mirai chat](ai-tasks.md) and [reviews](ai-review.md) per project. Mirai and T3 tabs keep separate
drafts and share the composer and expanded view.

- **T3 Code tab:** owned by the editor-only `t3` plugin over the local `t3` CLI (no background
  polling; reloads on tab/picker open; loads up to 4 recent messages on select/refresh/send;
  messages stay out of Mirai history; local images pass as paths; in-flight sends complete even if
  hidden).
- **Top bar & header:** main agent + active/reviewable subagent avatars with badges (`!`, `?`,
  count). Header has Clock (search + finished subagents), expand (full-width + units column), and
  gear (Agents model/effort, Memory editor, Connections, Show agents in scene).
- **Thread & review:** renders Markdown answers (`ui.markdown`), folded `Worked for` steps,
  `entity:`/`asset:`/`play:` pills, subagent report cards, inline permissions (no modal), `finish`
  options, and folded review bar (Revert all / Accept all / Build; Enter on empty composer accepts).
- **Composer:** drops on first message (`AI_COMPOSER_DROP`); Enter sends/steers, Shift+Enter
  newline; `@` entity mention, `/` commands (`/playtest`, `/guided`), `+` attachments/captures,
  image paste, selection/pin chips, context-usage popup with **Compact now**, and **Annotate** tool.

## Viewport

Orbit camera (`Orbit`); `editor_tools` writes `core.View` (Play uses its own camera).

- **Controls:** RMB look + WASDQE fly; MMB pan; wheel zoom (click = [ping](editor.md#pings)); LMB
  gizmo/select/marquee; F focus; stationary RMB menu (Add to chat, Play from here/camera,
  `pick_through` depth list). `Viewport.capture` steals pointer until Escape.
- **Marquee selection:** previews via `Highlight` without altering `Selection` (derived nodes
  resolve to `entity_author`).
- **Debug overlays (`gpu.Debug_Lines`, 4096 verts/frame):** 1 m grid, depth-tested indicator disks
  for bodiless entities (distance-faded, occluded excluded from picking/AI context), light/audio/
  volume bounds, drag ghosts, collab avatars.
- **Picking (`pick.odin`):** tests disks, then mesh AABBs and renderer
  [`mesh_ray`](../../mirai-rendering/references/ui.md#offscreen-ui) (including posed skins); ghosts
  pickable only when `ghosts_shown`.
- **Gizmo (`gizmo.odin`):** constant screen size, World/Local (Scale always local), 1 undo per
  drag, per-mode snap (magnet or Ctrl). Active `Viewport.plugin_tool` claims LMB and hides gizmo
  (W/E/R keep tool active; exit via Select, Escape on empty selection, or another tool).

### Inspection mode

`view_modes.odin`. Per-tab `Viewport.view_mode` (default `lit`, via `host.App.inspection`; texture
views, Play and prefabs stay lit). Includes core `VIEW_MODES`, plugin modes and overlays
([extensions](extensions.md#an-inspection-mode)), and `physics` `collision` / `collision.<category>`
(excluded from offscreen `capture`). API: `editor.view_mode.list`/`set`.

### Studio light

Per-tab View toggle (`Viewport.studio_light`, unsaved, Edit only): swaps `Sun`/`Sky` for
`PREVIEW_SUN`/`PREVIEW_ENVIRONMENT` after `render_sync` without touching world, history or Play.

### Viewport exposure

Menu or `camera.set` (`exposure`/`ev100`): **Scene** (enabled `Sky`, default), **Camera** (from
`camera.set {entity}`'s `Exposure`, resets on scene change), or **Manual** (fixed EV100).

## Outliner

`Parent` tree of entities with `Transform`/`Name` (hides derived un-IDed children; virtualized
visible rows). Double-click renames unlinked entities (F2 in Details for any); drag reparents
keeping world pose (prefab members stay inside instance). Prefab roots and
[sections](document.md#sections) use distinct container colors with Go to root / View as tree.

## World

`world_map.odin`. Scene [sections](document.md#sections) map (Top XZ + Side height, streaming radii,
camera wedge, throttled GPU/file costs). Click travels (`section_travel`); view-only (no undo/save).
API: `editor.sections`, `editor.section_view`, `editor.section_travel`.

## Create

Foldable preset sections (Logic, Shapes, Cameras, [plugin cards](extensions.md#create-cards)). Click
arms repeated placement (Escape/RMB/tool cancels); drag places once with real geometry/prefab bounds
preview (no entities/undo). `.sound`/`.sound_set` places spatial looping `Audio_Source` +
`Audio_Occlusion`.

## Inspector

Details reflection rows, copy/paste, collision and material editing: [inspector.md](inspector.md);
particles: [vfx-editor.md](../../mirai-world/references/vfx-editor.md#particle_emitter-section).

## Projects

`editor/projects.odin`. Machine recent list (`projects.mirai`). Dialog in open project; full
UI-only window in `--launcher` (`App_Desc.render_ui_only`, skips project shaders). Opening builds
editor lib/shaders on a cancellable background thread (`--from-launcher` returns on cancel). New
project copies a template (`build.project_create`) and installs chosen plugins.

Typing on the project list or pressing Ctrl+F opens the bounded search field. Compact windows
show a magnifier until search is active. Escape clears the query. Projects and Explore share
the thumbnail atlas. Only visible tiles claim cells and a returning tile reloads on eviction.
Project art comes from the manifest thumbnail, then the start scene capture, then the icon.
Projects open from a grid. A branch marks Kai workspaces even when synchronized. Missing
art leaves a neutral icon. The launcher never runs a project to render its tile.
Explore searches the loaded games by name, author and description. Installed includes
older local copies. Members includes pending invitations and the admin invite form.
Team options contain automation tokens and subscription management for admins.
Team project actions use the local Kai link even after a workspace moves. The Private and
Public choices at first publish control repository read access independently of game releases.

## Content browser

`content.odin` lists the project + plugin registry (rebuilt whenever library generation changes).

- **Search & filters:** case-insensitive word search across name, path and clips; viewport-selection
  toggle (`host.entity_asset_ids`); single-select family strip (skeletons fold under meshes;
  `scene_data` shows under Plugins/search); Ctrl+wheel zoom.
- **Layouts & groups:** Folders tree, Tabs, Cards; virtual groups Recent, Current scene, Favorites
  (`content.mirai`); gear toggles unused assets and import parts; Alt+click dependency trail.
- **File ops:** Create (`asset.create`: folders/scenes direct, others undo), Delete (`asset.delete`:
  Trash, no undo, rejects open scenes/engine/plugin assets), Rename/Move/Duplicate (`asset.move`:
  no undo, keeps ids/owned parts, updates undo paths & `start_scene`; duplicates get fresh ids).
- **Gestures:** drag places prefabs (linked), scenes (`Scene_Reference`), meshes, or assigns
  materials; double-click opens [asset document](#asset-documents); `content_reveal` clears filters.

## Previews

- **Colliders** (`plugins/physics/editor/colliders.odin`): draws selection + descendant colliders in
  Edit (cached until pose/physics change; AABB fallback on budget cap).
- **Thumbnails (`asset_thumbnail`):** premultiplied-alpha 2048x1280 atlas (128x 64 px + 32x 256 px),
  1 render/load per frame, LRU eviction, keyed by `Thumbnail_Subject` (400k tri budget; plugin types
  via `Thumbnail_Provider`). Cached in the machine store under `THUMBNAIL_NAMESPACE` (shared across
  projects/collab; Slang edits do not invalidate).
- **Scenes (`preview_scene`)** store a 512x512 capture at both atlas resolutions in
  `.mirai/thumbs/<id>-<side>.thumb`. First open uses the active camera when available and
  replaces unreadable captures. Explicit `scene.thumbnail` records the editor view.
  `cook/textures` owns this format and the shared project art selection.

## Asset documents

`asset_documents.odin`. Tabs beside scenes (`App.ui_only` skips rendering scene underneath;
Details/gizmo/Play disabled; shared left panel stays). Uses `Asset_Image` (up to 2 texels/pt,
`Asset_View` orbit/zoom/pan, `PREVIEW_SUN`/`PREVIEW_ENVIRONMENT`).

### Material document

`material_document.odin`. Opens `.mat` (or `.slang` read-only); redraws on change (or every frame
if `ctx.time` is read); toolbar picks debug channel and shape. `editor.material.variants` previews
variants non-destructively (Apply / Save as new). Details drags update in memory and flush `.mat`
once on release; imported fields offer revert. Feeds `Ai.material` context.

### Records document

`records_document.odin` over `cook/records`. Table grid + inspector (`held_schema_row`); `rows_of`
columns are read-only with jump link; edits flush as one undo step when UI rests.

Animation/sound docs: [previews](../../mirai-plugins/references/previews.md); particles:
[vfx-editor](../../mirai-world/references/vfx-editor.md#particle-document).

## Import

`import_file` (`sources.project_import`, Edit only) imports sources in place on a background thread
(blocking other asset writes via `import_busy`), writing native files into the current asset folder
without copying sources ([into a
project](../../mirai-imports/references/imports.md#into-a-project)). Reimport preserves asset IDs
and document edits; new Surface programs auto-publish. Import parts carry `owner` (`asset.detach`
clears with undo).

## Graphics

Popup editing machine `Graphics_Settings` (cards per `section=`; presets set quality fields while
Render resolution and Antialiasing stay independent; auto-bound from `graphics=`/`choices=` tags).
Shows live effective resolution/scaler (`erender.graphics_views`) and effective AA/RT/frame-gen
fallbacks (`erender.graphics_effective`, shared with `graphics.status`). Persists immediately to
machine `settings.mirai` (no undo; project overrides win on reload).

## Project settings

File > Project settings lists `@(storage,life="setting")` by origin (Project, Engine, Plugins,
Game), editing only the Project layer (Engine layer is edited via Graphics/preferences/`settings.set
{layer:"engine"}`). Project section edits `project.mirai` (Build/Plugins changes trigger rebuild/
restart). The plugin picker and new project dialog list explicit choices and available plugins.
Settings groups enabled engine plugins first. Search opens matching sections. Dependencies
and automatic integrations stay out of the picker. Installed Git repositories
retain their update and removal actions. The Input section in `input_settings.odin` updates
`Input_Settings` immediately for each action.

## Project panels

Use [panel.save](../../mirai-agent-api/references/methods.md#project-panels) for custom editor
controls stored in `panels/<id>.mirai` (excluded from shipped games; shown in Tools menu; replaces
Details while keeping targets across selection changes). Describe fields and presets; Mirai builds
native Details widgets:

```json
{
  "title": "House lights",
  "buttons": [
    {"name": "Warm", "sets": [
      {"component":"Point_Light","field":"color","where":{"shadows":true},"value":[1,0.7,0.4]}
    ]}
  ],
  "rows": [
    {"component":"Point_Light","field":"color","where":{"shadows":true},"label":"Light color"}
  ]
}
```

- Targets: component (`entity` ID, `where` filter, or omitted = first match) or `setting` (section
  + dotted field; no hidden/transient). Limits: 32 rows, 12 buttons x 12 sets. Presets on the same
  target must set the same fields. Each press is 1 undo step; **Restore** reverts all modified
  targets to pre-panel values per document.
- In local Play (with input released), component edits preview live with **Keep in scene** (1 undo,
  fails on concurrent scene edit; saved entities/fields <= 64 B without entity refs) and **Revert**
  (Stop drops unkept changes; settings require Edit; no preview in networked Play or Watch).

## Preferences

`preferences.odin`. Machine-wide `editor.mirai` (in `project.machine_folder`) stores non-default
flat structs (`Layout`, `Content_View`, `Viewport_Preferences`, plugin `Preferences_Provider`) when
UI rests/closes/restarts (never during Play; `--headless` reads only with `--preferences` and never
writes). Per-project browser state (`Recent`, `Favorites`, folder/filters) saves to
`.mirai/content.mirai`. API: `preferences.get`/`set` (excludes `content.mirai`).
