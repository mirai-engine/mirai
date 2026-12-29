# Interfaces and scenes as text

Edit UTF-8 JSON `.ui` files directly or with `mirai ui`. Preserve `"version": 1` and `id` so
references stay valid. Cooking writes a binary copy. `mirai scene` converts binary `.scene` and
`.prefab` files to text. These commands work offline, as do `mirai records` and `mirai texts`. Use
`mirai rpc` with an open editor for visual VFX (`.particle`) and animation (`.character`) edits.

## The loop

```sh
mirai scene read arena/main.scene --out main.json # the document of the scene
mirai scene write arena/main.scene main.json      # the scene says the document
mirai scene patch arena/main.scene --file delta.json # merge changes into an existing scene
mirai ui write hud/score.ui --file score.json     # create or replace the interface
```

- `read` prints compact JSON or indents it with `--out file.json`. Use `--file` for paths starting
  with `{` or `[`. `write` and `patch` take a path, inline JSON or `-` for stdin (once per batch).
- Repeat assets for `read`, asset/document pairs for `write` or `patch`, and key/language/text
  triples for `texts set`. An open editor records a batch as one undo step. Offline writes are
  atomic per file and stop on error. See [workspace ownership](whole-scene.md#as-a-file-of-text).
- To guard an edit, copy the `revision` from `scene read` and pass it as `--revision R`
  on `scene write` or `scene patch`. The JSON field alone leaves it unguarded.
- Scene commands refresh layouts and constant defaults even if unrelated code fails to compile.
  Fix syntax errors in component files. Use the editor for defaults that require compiled code.
- Run `mirai build editor .` for `scene check`, `ui check`, `records check` or `ui paths`.

## An interface

`mirai ui read hud/hud.ui --summary` shows a read-only tree. [Full document](../ui/writing-ui.md)

```json
{"use": ["menu/theme.ui"],
 "nodes": [{"name": "score", "kind": "Text", "style": "chip_value", "text": "{Status.hits}"}]}
```

A widget is a file of its own, named in `use` by its path under `assets/`. Writing a widget whose
`params` moved also writes the files that use it, so what they give still goes where it should.

## A scene

Entities nest under `children`. The editor's `scene.write` takes the same document that
`scene.inspect` with `root` returns in `tree`.

```json
{"entities": [
  {"name": "Sun", "preset": "sun"},
  {"name": "Floor", "preset": "cube", "position": [0, -0.05, 0], "scale": [20, 0.1, 20],
   "components": {"Material_Values": {"color": [0.35, 0.38, 0.42, 1]}, "Collider": {}}},
  {"name": "Lamp", "preset": "point_light", "position": [2, 3, 0],
   "components": {"Point_Light": {"intensity": 7}}},
  {"name": "Hero", "prefab": "player/Player.prefab", "position": [0, 1, 4]},
  {"name": "Hud", "components": {"UI_Screen": {"asset": "hud/score.ui"}}}
]}
```

- `position`, `rotation_deg` (degrees) and `scale` are local to the parent. Code that has a
  rotation gives it whole as `rotation`, the quaternion `[x, y, z, w]`, which the scene keeps to
  the last bit; an entity takes one of the two.
- `preset` is a recipe (`cube`, `sphere`, `plane`, `point_light`, `sun`, `camera`...) or the card
  of a plugin (`spawn`, `fog`...): it gives the components, and `components` changes their fields
  or adds others. A field left out starts as its component does. Every component an entity has
  is in its document; one with no field to show, a marker, is `{}`.
- `prefab` with the path or the id of a `.prefab` is a linked
  instance of it, placed the first time. What the document leaves out of it and of its children
  stays as the prefab gives it; what it says of them, by their names, the instance holds on its own.
- In a field an asset is its path under `assets/` or its id, a `core.Record` is `"<table>/<row>"`,
  and an entity is the `id` of one of the document, which `mirai scene read` shows. It can also be
  one of another scene of the project, by its id in the world: that of its own document, unless
  its scene loads as a section. Then the two ids combine (`scene.id_in(reference, id)`), and
  naming the plain one is refused with the id to use. A prefab names only its own.
- Entities are matched by `id`, else by `name` among their siblings, else by place: keep the names
  and a later write changes those entities instead of making new ones. A file is written whole:
  what the document leaves out goes.
- `"replace": false` beside `entities` keeps what the document leaves out, as `scene.write` does
  in an open editor unless it says `"replace": true`: it names only the entities, components and
  fields it adds or changes, an entity says `"delete": true` to go and a component `null`.
  `"root"` names the one entity the document declares instead of the whole scene, by its name, a
  path `Parent/Child` or its id.
- A `.prefab` has one top-level entity. It shares the document layout of a `.scene`.

## Small edits

```sh
mirai ui describe Button
mirai ui describe select_row --project .
mirai ui paths menu/shell.ui settings_vsync bind Graphics_Settings
mirai ui paths menu/main.ui main Visible Shell
mirai ui read menu/main.ui --node menu_play --summary
mirai asset search Shell.page --kind ui --field bind_value
```

With a project, `ui.describe` lists native kinds and reusable widgets. It includes single nodes,
files with parameters or slots, and files instantiated by other interfaces. A single-root screen
can still be inspected by path. Pass a path or a unique widget name for its native root, slot,
bindings and parameters. Each parameter reports its target and accepted type, even when another
widget forwards it. Names are case sensitive.
`Button` names the native control and `button` names the template widget.
`ui.paths` lists the fields and enum choices of the game. It includes transient fields
and omits hidden fields. `Direct` means the UI writes the storage. `Changed` identifies an
event the game handles. Omit the prefix to list sources first.

`mirai ui patch <asset> <document>` and `ui.patch` take one edit or an ordered array. Each edit
names a `node` and one operation. `set` changes just the keys supplied and `null` resets a
property. `insert` adds a child. `move` names the destination parent. Both take an optional
`before` sibling. `rename` follows local links. `remove: true` deletes a subtree. A failed edit
leaves the file untouched. See [the Audio example](../ui/menus-settings.md#add-a-page).

```json
{"node":"menu_play","set":{"text":"Start","set":{"Shell.page":"Playing"}}}
```

For unequal grid columns, set `"tracks":[120,"grow","25%"]` on the container. Each
entry is a size. The number of entries sets the column count and the direction becomes grid.
See [grid rows and spans](../ui/slots-drag.md#a-grid) for `row_tracks`, `span` and `row_span`.

`mirai asset search` also searches non-UI assets (field names, values, paths; skips bulk tables),
filtered by extension and field name (256 matches/page; pass `--offset next_offset` while
`truncated`). Follow ID deps with `mirai asset deps <file> --users` (`asset.users`), rename an
asset keeping its ID with `asset.move`, and rename UI bindings with `ui.path.rename`.
