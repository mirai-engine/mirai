# Interface, viewport and tools

The whole editor UI is one `ui.Context`; `editor_panels` builds bars and panels over the viewport.
Notices are one-line toasts (`notify`); help text lives only in
[inspector](inspector.md#descriptions).

## Layout

- The scene renders only in the region the bars and panels leave free; `free_region(g, size)` gives
  it.
- **Top bar:** [tabs](document.md#tabs), undo, gizmo and snap, **Tools** (plugin tools and
  [project panels](#project-panels)), Session, Play. **Rail:** Create, Content Browser, Hierarchy,
  World, AI, [Kai](kai.md#working-copy) and Profiler; the kind of document filters it
  (`DOCUMENT_LIBRARY_TABS`). In Play the panel is minimized and the AI opens only when paused.
- **Details** shows on selection, floating or docked. An active tool or an open project panel takes
  its place. It hides in Play and while choosing an entity.
- **Profiler.** Live history, captures and a timeline. It gives the same numbers as `profile.*`
  ([reading](../../mirai-agent-api/references/methods.md#profiling)), whoever recorded the capture:
  - *Stacks* samples the threads while recording and adds Functions; opening one shows callers,
    callees and its hottest instructions. A zone's menu has *Functions inside it*.
  - *Ignore in totals* is the list of `profile.ignore`: it drops that time from every share.
  - *Call graph* draws the hottest zones, or the functions around the open one
    ([`ui.graph`](../../mirai-ui/references/ui.md#graph)).

## AI panel

[Mirai's chat](ai-tasks.md) and [reviews](ai-review.md) of the project. The composer sends or steers
with Enter; `@` mentions an entity, `/` lists commands and `+` attaches. Permissions are asked
inline. Enter on an empty composer accepts the review shown.

The T3 Code tab is the editor-only `t3` plugin over the local `t3` CLI. It keeps its own drafts,
does not poll, and its messages stay out of Mirai's history.

## Viewport

- RMB looks and WASDQE flies, MMB pans, the wheel zooms and its click [pings](editor.md#pings), LMB
  uses the gizmo, selects or draws a marquee, F focuses. A still RMB opens the menu.
- **Picking** tests the disks of bodiless entities, then the meshes
  ([`mesh_ray`](../../mirai-rendering/references/ui.md#offscreen-ui), posed skins included). A
  derived node selects its `entity_author`. The marquee previews without changing the selection.
- **Gizmo.** One undo per drag; Scale is always local; a magnet or Ctrl snaps. An active plugin tool
  owns the LMB and hides it.

### Inspection mode

`view_modes.odin`: core modes, those of plugins and overlays
([extensions](extensions.md#an-inspection-mode)), per tab. Play, prefabs and texture views stay lit.
Collision modes stay out of an offscreen `capture`. API: `editor.view_mode.list` and `set`.

### Studio light

A per-tab toggle that shows a preview sun and environment instead of the scene's, without touching
the world, history or Play.

### Viewport exposure

From the menu or `camera.set`: **Scene** (the volumes where the view is), **Camera** (with the
`View_Volume` and `Lens_Volume` of the camera entity too, until the scene changes) or **Manual**
(fixed EV100).

## Outliner

The `Parent` tree, without derived children. A drag moves an entity keeping its world pose. Prefabs
and [sections](document.md#sections) have their own colors.

## World

A map of the scene's [sections](document.md#sections) with their streaming radii and costs. A click
travels. It only views. API: `editor.sections`, `editor.section_view`, `editor.section_travel`.

## Create

Presets by section, with those of [plugins](extensions.md#create-cards). A click arms repeated
placement and a drag places once. A sound places a spatial looping `Audio_Source` with
`Audio_Occlusion`.

## Inspector

Rows, copy and paste, collision and materials: [inspector.md](inspector.md); particles:
[vfx-editor.md](../../mirai-world/references/vfx-editor.md#particle_emitter-section).

## Projects

The list of recent projects is of the machine. `--launcher` shows only UI and compiles no project
shaders. Opening a project builds its editor library and shaders on a thread that can be cancelled.
Art comes from the manifest's thumbnail, the start scene's capture or the icon: the launcher never
runs a project to draw it. Private or Public at first publish controls reading the repository, not
game releases.

## Content browser

- It lists the registry of project and plugins in one view: chips of the folders right in the one
  shown (capped at 3 rows with `+N more`), over the assets of it and below (`All below`) or right
  in it. A chain of folders that hold only the next one is one chip. Entering a folder keeps the
  filters. Alt+click follows dependencies.
- **Size and order.** Ctrl+wheel and the gear go from 2 to 4 columns and then to the list, for
  Create too (`Content_View`). Sort defaults to type (`Prefab`, `Model`, `Material`, `Scene`, then
  support kinds), with name and last-use options; a search ranks by match, always looks below and
  ignores excluded types.
- **Filters.** A click on a type includes it and a right click or Alt+click excludes it
  (`Content_Filters`, kept per project; support kinds start excluded so visual scene assets show
  first). What the viewport selection uses is in the gear, which stays lit while a filter of its
  menu is on.
- **Drags.** A folder chip or a name of the breadcrumb takes an asset; held over one, the asset
  enters it and can then be let go over the cards.
- **File operations.** Create enters undo, but folders and scenes do not. Delete (`asset.delete`)
  goes to the Trash without undo and refuses open scenes and assets of the engine or plugins. Move
  and rename (`asset.move`) have no undo and keep ids; a duplicate gets new ones.
- A drag places a prefab (linked), a scene (as a reference) or a mesh, or assigns a material. A
  double click opens the [asset document](#asset-documents).

## Previews

- **Colliders** of the selection are drawn in Edit by the `physics` plugin, as boxes over a budget.
- **Thumbnails** render one per frame and stay in the machine store, shared by every project.
  Editing a `.slang` does not invalidate them. Plugins add kinds
  ([provider](extensions.md#thumbnails-of-an-asset-type)).
- **Scenes** keep a capture in `.mirai/thumbs/`: the first open takes the active camera and
  `scene.thumbnail` records the editor's view.

## Asset documents

Tabs beside the scenes, without Play or gizmo; the scene underneath does not render.

### Material document

Edits a `.mat`; a `.slang` opens read-only. Drags update in memory and the file is written once on
release. `editor.material.variants` previews variants without changing it (Apply or Save as new).
The open material goes into the AI's context.

### Records document

A grid and an inspector over `cook/records`. Computed columns are read-only and link to their
source. Edits flush as one undo step when the UI rests.

Animation and sound: [previews](../../mirai-plugins/references/previews.md); particles:
[vfx-editor](../../mirai-world/references/vfx-editor.md#particle-document).

## Import

`import_file` reads the source in place, never copying it into the project, and writes native files
in the current folder ([into a project](../../mirai-imports/references/imports.md#into-a-project)).
It needs `Edit` and blocks other asset writes meanwhile. Reimporting keeps ids and edits. Parts
carry their `owner`; `asset.detach` clears it.

## Graphics

Edits the machine's `Graphics_Settings`, written at once without undo; a project's overrides win on
reload. Presets set quality but not render resolution or antialiasing. The popup and
`graphics.status` show what is really in effect after fallbacks.

## Project settings

Lists each `@(storage,life="setting")` by origin and edits only the project's layer; the engine's is
edited in Graphics, preferences or `settings.set {layer:"engine"}`. The Project section edits
`project.mirai`, and changes of build or plugins rebuild. The plugin picker shows explicit choices,
not dependencies nor automatic integrations.

## Project panels

[panel.save](../../mirai-agent-api/references/methods.md#project-panels) keeps custom controls in
`panels/<id>.mirai`, shown in Tools and never shipped. Describe fields and presets; Mirai builds the
widgets:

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

- A target is a component (by `entity`, by `where`, or the first match) or a `setting`. Up to 32
  rows and 12 buttons of 12 sets. Presets on one target must set the same fields. Each press is one
  undo; **Restore** returns every target to its value before the panel.
- In local Play, component edits preview live: **Keep in scene** is one undo and fails if the scene
  changed meanwhile, and Stop drops what was not kept. Settings need `Edit`. There is no preview in
  networked Play or Watch.

## Preferences

`editor.mirai` of the machine keeps what differs from the defaults, plugins included, written when
the UI rests and never during Play. `--headless` never writes it and reads it only with
`--preferences`. Per-project browser state is in `.mirai/content.mirai`. API: `preferences.get` and
`set`.
