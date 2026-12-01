---
name: mirai-assets
description: Mirai binary assets (.scene, prefabs, .mat, .mesh, .tex, .anim, .sound, .sound_set,
  .ui, .font, .strings, .prompts, .records and those of plugins, such as .terrain and .pcg),
  their container, the `asset` package, the registry, prefab resolution (`cook/prefab`), the
  compression of assets (MDC2 in `std/compressor/data`),
  `std/serial` and the `mirai asset` tool. Use when reading, creating or editing an asset, adding
  an asset type or a serialized component, compressing or decoding asset data, or when an asset
  does not load.
---

# Mirai assets

The packages are `std/serial` (streams, schemas, migration, paths, JSON), `std/compressor/data`
(MDC2) and `asset` (container, compression, typed tables, asset types, scenes and their prefab
instances, registry).

## Map

- Inspecting or editing a file: [subcommands](references/cli.md#subcommands),
  [paths](references/cli.md#paths) and
  [editing by unpack and pack](references/cli.md#editing-by-unpackpack); three-way merge, which
  Kai's asset driver runs: [merge](references/cli.md#merge).
- Container, tables, `Asset`/`Document`, types, versions, registry and asset JSON:
  [container](references/formats.md#container), [typed tables](references/formats.md#typed-tables),
  [asset types](references/formats.md#asset-types), [versions](references/formats.md#versions),
  [registry](references/formats.md#registry) and [text](references/formats.md#text).
- Changing what a kind stores, or a component's layout past what field names follow, and the
  files an older engine wrote: [upgrades](references/formats.md#upgrades).
- The records of imports in the machine store (package and build manifests, `packages.mirai`
  and the manifest files a root carries), their refs and `packages_resolve`:
  [packages](references/formats.md#packages).
- MDC2, profiles, streams and decoders:
  [compression](references/formats.md#compression).
- Streams, schemas, migration, paths, text: [serial](references/serial.md#stdserial).
- Mesh, skeleton, texture, material, fracture, animation, sound, sound set, `.ui`, font, texts,
  prompts and game data tables (`.records`): [mesh](references/kinds.md#mesh),
  [skeleton](references/kinds.md#skeleton), [texture](references/kinds.md#texture),
  [material](references/kinds.md#material), [fracture](references/kinds.md#fracture),
  [animation](references/kinds.md#animation), [sound](references/kinds.md#sound),
  [sound set](references/kinds.md#sound-set), [interface](references/kinds.md#interface),
  [font](references/kinds.md#font), [texts](references/kinds.md#texts),
  [records](references/kinds.md#records) and [prompts](references/kinds.md#prompts). A plugin's
  types are its own: `.particle` ([vfx](../mirai-world/references/vfx.md#format)), `.terrain`,
  `.pcg`.
- Scenes, what makes one a prefab, instances and overrides:
  [scene](references/scenes.md#scene), [prefab](references/scenes.md#prefab),
  [prefab instances](references/scenes.md#prefab-instances) and
  [resolution](references/scenes.md#resolution-against-the-current-prefab).

## Workflow

1. **Look before touching.** Inspect with the [CLI](references/cli.md); the file's schema allows
   reading any type.
2. **Editing an existing asset.** `mirai asset set` or `unpack`/`pack`; a scene or a `.ui`, by
   its document (`mirai scene|ui read` and `write`), its only text: `dump`
   prints it ([CLI](references/cli.md)). From code: `asset.Document`, or `asset.Scene` for
   scenes. Scenes and prefabs are files of `assets/` written by `scene.write`, `mirai scene
   write`, the editor or a project's content tool (`cook/content`, `content.scene_write`, the same
   validation); tables of game data by `records.*`, `mirai records` or `content.records_write`.
   Meshes from code go through `content.mesh` over the shapes of `std/geom`
   ([content tool](../../../docs/game/assets/content-tool.md)).
3. **Changing a serialized struct.** A component or a record of a game changes without a version
   or a converter: the reader migrates its rows by field name.
   - Renaming a field keeps its values only when it says the names it had:
     `mirai:"was=<earlier name> <one before>"`; a renamed component says them on its type,
     `@(component,was="<earlier name>")`. A path (an override, a `@field/` target) names a field
     by any name it had, a table under an earlier name is the component's, and the names travel
     in the schema of every file written since, so a newer file also reads into an older layout
     (a prefab saved after the rename, a scene before it). A stored field the type has under no
     name is a loss, never silent: the editor's console says it on load (`engine.diagnostics`
     for an agent) and `mirai asset verify` prints it, with the scene, the component and the
     field.
   - A change in what an asset type stores (a field of its rows too) or in what a value means
     raises its `*_VERSION` and ships the step that reads the version before, as does a change
     of a component a scene stores that field names do not follow (a field that changes shape
     or splits): raise `SCENE_VERSION` ([upgrades](references/formats.md#upgrades)).
4. **Adding an asset type.** Choose a fourcc and extension, declare the flat structs of its tables,
   write them with `document_put`/`document_put_row` and read them with `asset_rows`/`asset_row`.
   Minimal example: `asset/texture.odin` (description, `*_document`, `*_view`, `*_check`).
   `mirai asset` reads it unchanged.
5. **`.ui` interfaces.** When changing their records, keep `host.ui_tree_document`/`ui_tree_view`
   and `asset.ui_check` in line with the expansion and validation of `ui.tree_load`
   ([contract](references/kinds.md#interface)).
6. **Animation, skeleton and skin.** Keep the bind contract of the [mesh](references/kinds.md#mesh),
   the independent `.skeleton` and the `Keyframe` tangents. The limits of clips, tracks, keys and
   markers are checked before building the document; a mesh and its skeleton are checked together
   with `mesh_skeleton_check`.
7. **Pre-authored fracture.** Follow [`.fracture`](references/kinds.md#fracture): `Fracture_Builder`
   for separate meshes and proximity, or explicit tables. The runtime consumes the source by
   persistent identity and validates its budgets before creating bodies.

## Invariants

- **Flat data.** A table keeps images of structs without pointers, strings or slices: texts are
  `[N]u8` with tag `mirai:"text"`. What varies in length is another table.
- **The image is canonical.** `serial.value_write` zeroes the padding, the `transient` fields and
  what follows a text's NUL: equal values are equal bytes and writing the same document twice gives
  the same file. Do not write raw memory into a column.
- **A file stores no transient field.** `document_write` writes the types its columns use, in
  the order they reach them, through `serial.schema_persistent`: a struct with a `transient`
  field is laid out again over the rest, so it costs the bytes of a struct without it, and the
  reader migrates it by name (the field starts at zero).
- The JSON view may omit fields (`text_write.omit_fields`, [serial.md](references/serial.md));
  hiding authoring fields does not remove them from the persistent image.
- **The header id is an asset's identity**: nothing derives it from its path, name or source;
  `owner` says which asset it is a part of ([container](references/formats.md#container)).
- **Persistent identity.** What is stored names entities by `Entity_Id` and assets by `Asset_Id`,
  never by runtime index. The only stored position is the `entity` column of a component table. In
  a scene a `base.Entity` field contains the `Entity_Id` of its target.
- **Dependencies are derived** from the `Asset_Id`s the values name; there is no separate list.
- **Nothing in the file is trusted without validating.** `blob_open`, `schema_read` and
  `asset_open` validate header, directory, schema and tables; each `*_view` validates ranges of its
  type. Code that indexes with file data validates first or uses checked accesses. The decoders
  (`unpack`, `schema_read`, `text_read`) allocate no more than the input backs.
- **Store objects have a canonical asset representation.** They are written with `Codecs.None`.
  The store compresses the chunks of that representation where bytes rest and the exchange sends
  those frames (`document_written_as` with `Codecs.None`).
- **One compression for every working document.** Whatever writes a document into the assets of
  a project, a plugin or the engine (an import, the editor, `mirai scene`, `ui`, `records`,
  `asset pack`, a content tool) writes it with `WORKING_CODECS` (MDC2) and `Profile.Fast`, which
  every `Types` starts with (`types_init`): the same content is the same bytes, whoever wrote it
  last, and no column is stored larger than raw. Only a cook writes with its project's
  `build.compression` and profile; an import's pin hashes the canonical form, so a file written
  again with other compression counts as unchanged.
- **A stream says what decodes it**: a read needs no profile.
- **Decoders are preallocated.** A `Stream_Decoder` holds the scratch allocated once by whoever
  reads. A decode never allocates or reads or writes outside its buffers.
- **The encoders are deterministic**: the same input, profile and codecs give the same bytes.
- **A block format is described once.** `asset/texture_bc7.odin` and `asset/texture_bc6h.odin`
  hold the modes, partitions, anchors, weights and decode of BC7 and BC6H.
- `asset.Types` is the context with the schema of the program's types: it is created once and
  passed to reads and writes.
- **Atomic writing.** `document_save` and `scene_save` write a temporary and rename;
  `mirai asset set` does not leave the file half-written if a value is invalid. The readers of
  `std/serial` share delete and the rename has POSIX semantics, so a save replaces a file that
  is being read; on Windows it waits a moment for a scanner that holds the file.
- **A scene is one file**, not one per entity.
- **The header says Scene or Prefab.** One `.scene` extension and kind; `Header_Flag.Prefab` is
  what whoever made the file chose, never guessed from its roots, and a prefab has exactly one root
  ([prefab](references/scenes.md#prefab)).
- **A package asset is an object of the store read by parts**, never a file opened by path: what
  a load needs reads only its chunks, a part not here is `Not_Here` to its caller, and encoding
  the same input twice gives the same object ([store](references/formats.md#container)).
- **A project pins the manifest of each package it uses, never a build**, and carries the text
  of each manifest it pins; builds are found by key through refs, and resolving a list never
  removes nor rebuilds ([packages](references/formats.md#packages)).
- **A guest mount never takes an id the registry has**: what the program shipped wins over what a
  player adds ([guest mounts](references/formats.md#registry)).

## Verification

- `mirai test std/serial` and `mirai test asset`, whose cases are named for what they check;
  generated assets, with `mirai asset verify`. Focal tests by topic:
  - merge: `asset/merge_test.odin`; through Kai:
    `a_scene_merges_by_field_through_the_driver` of `cook/kai`;
  - prefab instances: `asset/scene_test.odin`, `mirai test engine/scene` (on loading) and
    `cook/build/cook_test.odin` (on cooking);
  - textures: `asset/kinds_test.odin` (round trip of every format, layers, partial reads of the
    small levels) and the blocks and planes of fields in `texture_blocks_test.odin`;
  - animation, skeleton, skin and fracture: `content_test.odin`, `kinds_test.odin`,
    `skeleton_test.odin` and `fracture_test.odin` of `asset`; font, texts and prompts:
    `asset/interface_kinds_test.odin`; the one table of texts and its fallback:
    `std/base/texts_test.odin` and `host/content_interface_test.odin`; the tools of the texts
    (keys, CSV, what is missing): `cook/author/texts_test.odin`; game data tables:
    `asset/records_test.odin`;
  - versions: `asset/versions_test.odin`; upgrades: `mirai test cook/upgrade --no-gpu` (the
    steps reach the version of each kind, a scene of version 5, hostile files); a plugin's own
    kind, in its plugin (`.character`); a
    renamed field and what a load reports it loses:
    `a_renamed_field_keeps_its_value_through_each_name_it_had` of `std/serial` and
    `a_scene_saved_with_another_layout_of_a_component_loads_it_by_field_names` of `engine/scene`;
  - the document of a scene or a `.ui` from a file outside the assets (what `dump` shows):
    `the_commands_read_write_and_check_the_document_of_an_asset` of `cook/author`;
  - records of packages: `package_records_read_back_what_they_write`,
    `packages_resolve_lists_the_objects_of_what_a_project_uses`,
    `package_records_refuse_hostile_text` and `a_root_carries_the_manifests_it_pins` of
    `asset/packages_test.odin`;
  - registry: `asset/registry_test.odin` and, in the editor, `editor/content_test.odin`;
  - assets of the store: `every_kind_loads_equal_from_a_file_and_from_the_store`,
    `the_small_levels_of_a_texture_load_before_the_large_ones_arrive`,
    `a_chunk_stored_as_it_is_is_read_in_place` and `hostile_object_meta_and_groups_fail_the_asset`
    of `asset/parts_test.odin`;
  - layers of an imported material: `asset/kinds_test.odin`, and the overrides shared with prefabs
    in the editor, `editor/prefabs_test.odin`;
  - JSON inspection with transient fields: `std/serial/text_runtime_test.odin`.
- CLI: `asset/cli_test.odin` when touching `tools/mirai/asset.odin`, `asset/doc_text.odin`,
  `asset/locate.odin` or `asset/diff.odin`; it needs `MIRAI_ROOT`, which `mirai test` defines.
- Readers: files truncated at every length and mutated bytes in `asset/fuzz_test.odin`, which a new
  format or chunk extends; damaged files must give exit 0, 1 or 2 in `asset/cli_test.odin`.
  `-sanitize:address` repeats the tests with the sanitizer.
- Out of memory: `std/serial/schema_memory_test.odin`, `asset/document_oom_test.odin` and
  `asset/types_memory_test.odin`. If schema validation changes, add `hostile_schema_binary` and
  `hostile_random_schemas_validate` of `std/serial/hostile_test.odin` with
  `-define:SERIAL_HOSTILE_ROUNDS=20000`.
- `.character` is verified in its [plugin](../mirai-animation/SKILL.md).
- Compression: `asset/compress_test.odin` (every profile and codecs, hostile streams, range reads
  of covering pieces, parallel pieces, block tables), `asset/container_test.odin` (chunks with
  alignment and pieces) and the chains of meshes in `asset/mesh_pieces_test.odin`. Codecs:
  `mirai test std/compressor/data`. The
  [imports skill](../mirai-imports/SKILL.md#verification) covers GPU block encoding.
- Benchmark (not routine):
  `mirai test asset scene_file_against_a_file_per_entity --release -define:ASSET_BENCH=true`.
