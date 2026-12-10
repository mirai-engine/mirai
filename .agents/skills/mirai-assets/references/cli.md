# `mirai asset`

Reads and edits binary assets of any type through the schema each file carries: it has no
per-format code, so a new type or a plugin's type works unchanged. Implementation:
`tools/mirai/asset.odin` over `asset.Document`; `mirai asset` without arguments lists the
subcommands with their usage.

- Results go to **stdout** in stable forms for parsing; errors to **stderr** as
  `mirai asset <subcommand>: <file>: <reason>`.
- **Exit codes:** 0 done; 1 failed, found differences (`diff`) or problems (`ls`, `verify`,
  `deps`); 2 incorrect usage (in `diff`, also a file that cannot be read).

## Subcommands

- `info` says whether the hash matches (`ok` or `MISMATCH`); `ls` reads only headers and appends
  the problems at the end (`! broken`, `! duplicate`, `! missing`). With `--json` it returns
  the `assets`, `broken`, `duplicates` and `missing` arrays and still exits 1 for problems.
  `dump` omits the data of `Bulk` tables ([JSON shape](formats.md#text)).
- **A scene and a `.ui` have one text: their document**, the one `mirai scene read` and
  `mirai ui read` give and `scene.write`/`ui.write` take. `dump` of one prints
  that document, read by the author program of the engine against the project the file is of: the
  one it is in, else the one of the current folder, else, from a folder with several (a checkout
  of the engine), the one whose assets have its id. A file outside the assets (another version of
  one) reads as the asset with its id. `unpack`, `pack` and `dump --schema`
  refuse them.
- **`repack`** writes each file in the store's canonical form (`Codecs.None`). It leaves a file
  that already has that representation untouched.
- **`verify`** checks container, hash, decompression, schema and tables, that the stored
  dependencies are the derived ones and that each value meets its schema. For the engine's types it
  checks their version (for one the build does not read, the reason is `version_message`, with the
  `mirai import` that rebuilds it) and their rules (`*_check`). All but the values against their
  schema (the editor's check) and the sample rate of a sound (the mixer's) is `asset.verify`, which
  the merge of Kai also applies ([merge](#merge)). For a `.ui` it only checks the
  tree's structure (`asset.ui_check`): the rest is validated on loading it
  ([interface](kinds.md#interface)). The scenes that pass then go through `mirai scene check`
  against the game of their project: whether their documents write them back, and each component
  stored otherwise than the game reads it (one the game lacks, a stored field it has under no
  name, a value that does not convert), named by scene, component and field; a loss is a problem.
  A scene of no project says it was not checked against a game. Without names it checks the
  scenes of the project and the recipes of the engine and of its plugins, and checks again only
  those whose key (the types of the game, the scene and its prefabs) moved since the last check
  of all of them. `mirai build editor` ends with one line when that check finds problems, and
  runs it only when a scene, a recipe or a library changed; it changes no scene.
- **`upgrade <folder>`** writes the files of a folder an older engine wrote as this build reads
  them ([upgrades](formats.md#upgrades)); a project needs none: opening it does.
- **`rm <file>`** removes a native asset after checking for dependents in its assets folder.
  **`rm <file> <table>[row]`** removes one row by index or `[@key]` and updates later row
  indices. A row referenced by another row is refused. Removing a scene entity also removes
  its descendants and component rows. The resulting asset is verified before replacing the file.
- **`set`** rewrites the file atomically, with the dependencies recomputed; if an assignment fails
  nothing is written. The value is JSON of the field's type; from a shell, texts, enum members and
  ids need no quotes, and in a struct the unnamed fields are kept. A number must fit exactly in its
  field. It neither adds nor removes rows: for that, `unpack`, edit and `pack`, or the document of
  a scene or a `.ui`.

  ```sh
  mirai asset set level.scene 'Light[@0x20].value.intensity=7.5' 'entities[@0x20].name=Lamp'
  mirai asset set level.scene 'Transform[@0x30].value={"position": [9, 8, 7]}'
  mirai asset set leaf.mat material.alpha_mode=Blend material.maps.normal.uv_set=1
  ```

- **`diff`** pairs rows by key (or by the key of the referenced row), not by position, and fields
  by name through each file's schema, comparing values as text: two scenes with the same entities
  in another order, or two files with different layouts and the same values, do not differ. `Bulk`
  tables are compared whole.

## Paths

```text
mesh.bounds_min[0]                     one-row table: field and element
levels[1].triangle_count               row by position
entities[@0x1f].name                   row by key
Transform[@0x1f].value.position        row by the key of the row it refers to (the entity)
Light                                  whole table
Light[0]                               whole row
mesh.flags.Skinned                     a bit set member, as bool
```

- After the row goes the column name, except when the table has a single unnamed column (`mesh`,
  `levels`, `triangles`).
- The key is written in hexadecimal with or without `0x` (entity ids and integers), with 32 digits
  (asset ids) or as text (text columns). Component tables have no key of their own: `[@id]` finds
  the row whose `entity` column points to that entity.
- Path and value errors give the column of the character with the problem.

## Merge

`asset.document_merge` and `asset.scene_merge` merge three versions of a document into ours and
list what did not merge. Kai merges assets through them: the asset driver of `cook/kai`, which
the editor and `mirai kai` use.

- Rows are paired as in `diff` and values field by field: a field that one side left as it was in
  `<base>` takes the other's. A vector is a whole value. A column whose type only theirs changed
  (a component that gained or lost a field) takes theirs' type first, so a field only theirs added
  keeps its values.
- In a conflict, ours stays: Kai writes that partial result and keeps the conflict, which the
  [editor](../../mirai-editor/references/kai.md#conflicts) resolves field by field.
- A row that one side removed goes away if the other did not change it; if it changed it, or hung
  rows from it, it stays and is a conflict. What the other side added under something ours removed
  does not enter.
- Without a key, a table is a set of rows; a `Bulk` table is compared whole. Without a base (a
  file both added), every difference is a conflict.
- Rows of one table may name rows of another by what they hold (a socket its bone by path, an
  entry of `.strings` its key by row), which pairing rows does not follow. A merged asset that
  breaks the rules of its kind (`asset.verify`, the inspector `verify` shares) or a scene that
  does not read, where ours kept them, is no result: the file conflicts whole as ours, like a
  binary file, and resolves as one side.
- In scenes (`asset.scene_merge`): a removed parent leaves the child at the root, a
  cycle between the two sides is opened with ours' parent, the instances theirs added with an id
  that ours already gave take a new one (with their members and overrides), and the `Scene_Info`
  counters end at the larger.

## Editing by `unpack`/`pack`

Of any kind but a scene and a `.ui`, which are edited as their documents.
`asset.json` is the complete asset (with schema), next to one file per bulk column: rows of `data`
can be added or removed, values or columns changed. `pack` of an unedited `unpack` gives the same
bytes.

- Read order: `"schema"` before `"tables"`; in a table, `"name"`, then `"columns"`, then `"data"`.
- `"rows"` must match the rows; a bulk file must measure rows × size. Bulk file names are names,
  never paths.
- Errors come out as `asset.json:<line>:<column>: <reason>`.
