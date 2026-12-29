# Asset formats and API

[std/serial](serial.md), [each kind](kinds.md), [scenes and prefabs](scenes.md) and the
[CLI](cli.md).

## Container

Header (kind, versions, id, owner, hash of the content), directory and aligned chunks
(`asset/container.odin`).

- **The `id` of the header is the only identity**: neither path nor name count. `owner` marks a part
  of an import.
- `header_read` reads only the header, for scans; `blob_open` checks the rest.
- In the [store](../../mirai-store/SKILL.md) an asset is an object without compression and in parts,
  which is read by pieces: a part that is not on this machine is `Not_Here`.
- Who writes does not choose compression per column: one rule does (`column_compression`), so a save
  and a cook with the same codec give the same bytes.

### Compression

A stream says its version and its format, and goes in pieces that are decoded apart, so a range is
read without the rest and in parallel.

- **MDC4** (`std/compressor/data`) is the only general codec: `Fast` for work, `Balanced` for
  development cooks and `Ultra` for shipping. Decoders are reused, one per thread.
- `Codecs.None` or compressed in a build is `build.compression` of the project.
- **A change of format raises `STREAM_VERSION`**, and with it caches and shaders are made again. An
  old stream answers `Version`.

## Typed tables

An asset is tables of plain structs. A column can be the key of its rows, or point to another table.

- **To read:** `asset_rows` and `asset_row`. They give the bytes in place if they can, else a
  migrated copy. `asset_load_front` skips the heavy part.
- **To write:** a `Document`, always the same bytes for the same content. Dependencies come from the
  ids it names. An `Out_Of_Memory` can be tried again.
- One `asset.Types` per process, passed to all.

```odin
types: asset.Types; asset.types_init(&types); defer asset.types_destroy(&types)
a: asset.Asset
if asset.asset_load(&a, path) == .None {
    defer asset.asset_close(&a)
    info, err := asset.asset_row(&a, &types, "material", asset.Material_Info, whole=true)
    _ = info; _ = err
}
doc: asset.Document
asset.document_init(&doc, asset.KIND_SOUND_SET, id)
defer asset.document_destroy(&doc)
doc.kind_version = asset.SOUND_SET_VERSION
sounds := asset.SOUND_SET_DEFAULTS
_ = asset.document_put_row(&doc, &types, "sound_set", &sounds)
_ = asset.document_save(&doc, out_path)
```

## Asset types

`asset.KINDS` has those of the engine, and `mirai asset info` the tables of a file. Those of plugins
(`.character`, `.pcg`, `.terrain`, `.navmesh`, `.particle`, `.fracture`,
[`.physics_cache`](../../mirai-plugins/references/physics-cache.md)) live with their plugin. A `.ui`
is JSON text until the cook.

### Versions

- A file of another version is refused with `Version`, and opening a project never changes it. A
  plugin calls `kind_check` with that of its
  [manifest](../../mirai-projects/references/projects.md#manifests).
- **To change a format:** raise the version of the kind, register the step from the previous one in
  `cook/migrate`, and update the assets of the demo, the templates and the tests.
- `mirai migrate <project>`, with the editor closed, is the only one that applies the steps, once
  per file.
- Components of a game migrate by the name of their fields, without versions. `SCENE_VERSION` is for
  what names cannot say. Rows of a kind of asset need every field.

## Registry

`asset.Registry` gives id, kind and dependencies of a folder by reading only headers, with a cache
by size and date.

- Borrowed texts last until `Registry.revision` moves.
- `registry_mount` adds plugins. `registry_mount_guest` adds content of players, which never
  replaces an id of the game.
- What the editor has not saved yet is seen first (`registry_memory.odin`): read through the
  registry, not the disk.
- No generated Odin file lists the assets: it would rebuild the game on each edit and keep unused
  ones from being left out. Code names a path and the build checks it.
- Two files with the same id: in development the newer takes another in memory; the cook fails.

## Text

Any asset as JSON (`mirai asset dump`). Scenes and `.ui` have [a document of their
own](cli.md#subcommands).
