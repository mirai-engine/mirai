---
name: mirai-assets
description: Binary assets of Mirai - `.scene`, `.prefab`, `.mat`, `.mesh`, `.tex`, `.anim`,
  `.ui`, `.records`, `.strings` and others; `mirai asset`, `mirai migrate`, registry,
  `std/serial`, versions, compression. Use to read or edit an asset, add a kind or field, or when
  one does not load.
---

# Mirai assets

Packages: `std/serial` (streams, schemas, migration, paths, JSON), `std/compressor/data` (MDC4)
and `asset` (container, compression, typed tables, asset types, scenes/prefabs, registry).

## Map

- CLI inspection, editing, audit, export and three-way merge:
  [subcommands](references/cli.md#subcommands), [paths](references/cli.md#paths),
  [editing by unpack/pack](references/cli.md#editing-by-unpackpack),
  [merge](references/cli.md#merge).
- Container, tables, `Asset`/`Document`, types, versions, registry, compression and asset JSON:
  [container](references/formats.md#container), [compression](references/formats.md#compression),
  [typed tables](references/formats.md#typed-tables),
  [asset types](references/formats.md#asset-types), [versions](references/formats.md#versions),
  [registry](references/formats.md#registry), [text](references/formats.md#text).
- Streams, schemas, migration, paths, text: [serial](references/serial.md#stdserial).
- Engine asset kinds: [mesh](references/kinds.md#mesh), [skeleton](references/kinds.md#skeleton),
  [texture](references/kinds.md#texture), [material](references/kinds.md#material),
  [fracture](references/kinds.md#fracture), [animation](references/kinds.md#animation),
  [sound](references/kinds.md#sound), [sound set](references/kinds.md#sound-set),
  [interface](references/kinds.md#interface), [font](references/kinds.md#font),
  [texts](references/kinds.md#texts), [records](references/kinds.md#records),
  [prompts](references/kinds.md#prompts). Plugin kinds live in their plugins: `.particle`
  ([vfx](../mirai-world/references/vfx.md#format)), `.terrain`, `.pcg`.
- Scenes, prefabs, instances and resolution: [scene](references/scenes.md#scene),
  [prefab](references/scenes.md#prefab), [prefab instances](references/scenes.md#prefab-instances),
  [resolution](references/scenes.md#resolution-against-the-current-prefab).

## Workflow

1. **Inspect before editing.** Use [`mirai asset`](references/cli.md#subcommands); every binary file
   carries its own schema. Offline, `mirai scene` refreshes layouts for `.scene`/`.prefab`
   automatically; `mirai ui`, `mirai records` and `mirai texts` also run offline. For visual VFX
   (`.particle`) and animation (`.character`) edits, use `mirai rpc` against an open editor.
2. **Edit assets.** Use `mirai asset set` or `unpack`/`pack` for general kinds; edit scenes and
   `.ui` files via their document JSON (`mirai scene|ui read|write|patch`, supporting `-` for
   stdin). From code: `asset.Document`, `asset.Scene`, or a project content tool (`cook/content`:
   `Scene_Doc`, `content.scene_write`, `content.records_write`, `content.mesh`,
   `content.material_write`, `content.document_write`;
   [content tool](../../../docs/game/assets/content-tool.md)). Ephemeral runtime assets use
   `engine/render.procedural_*`
   ([run time or content
   tool](../../../docs/game/assets/typed-content.md#run-time-or-content-tool)).
3. **Change a serialized struct.** Game components and records migrate by field name without a
   version bump. Rename fields with `mirai:"was=<old1> <old2>"` and components with
   `@(component,was="<old>")`; earlier names travel in the binary schema so newer and older layouts
   interoperate. Unknown stored fields are never dropped silently (`engine.diagnostics` on load,
   `mirai asset verify` offline). Raise `*_VERSION` (or `SCENE_VERSION` when field names cannot
   express a structural split), register a one-shot step in `cook/migrate`, and run
   `mirai migrate <project>` ([versions](references/formats.md#versions)).
4. **Add an asset type.** Pick a fourcc and extension, declare flat table structs, write with
   `document_put`/`document_put_row`, read with `asset_rows`/`asset_row`, and add `*_check`
   (minimal example: `asset/texture.odin`).
5. **`.ui`, animation and fracture contracts.** Keep `ui_cook.document` (`cook/uitree/write.odin`),
   `uitree.view` (`host/uitree/uitree.odin`) and `asset.ui_check` aligned with `ui.tree_load`
   ([interface](references/kinds.md#interface)). Cross-validate skinned meshes and skeletons with
   `mesh_skeleton_check`. Author pre-fractured geometry with `Fracture_Builder`
   ([fracture](references/kinds.md#fracture)).

## Invariants

- **Flat, canonical, transient-free images.** Tables store plain POD structs (`[N]u8` with
  `mirai:"text"` for strings; variable-length data goes in another table). `serial.value_write`
  zeroes padding, `transient` fields and post-NUL text bytes; `serial.schema_persistent` strips
  `transient` fields from stored layouts so identical documents produce identical bytes.
- **Persistent identity & derived deps.** Header `id` is an asset's sole identity (never derived
  from path/name); `owner` marks part-of-import assets. Stored references use `Entity_Id` and
  `Asset_Id`, never runtime indices (except a component table's `entity` row index). Dependencies
  are derived from referenced `Asset_Id`s.
- **Zero trust & OOM-safe readers.** `blob_open`, `schema_read`, `asset_open` and every `*_view`
  validate bounds/ranges before indexing; decoders allocate no more than the input backs and return
  `Out_Of_Memory` distinctly from invalid files.
- **Compression & store layout.** Working documents write with `WORKING_CODECS` (MDC4) +
  `Profile.Fast` (set by `types_init`); only cooks use `build.compression`/profile. Store objects
  keep canonical `Codecs.None` per-chunk groups read lazily by part (`Not_Here` if absent). Streams
  are self-describing, encoders deterministic, and `Stream_Decoder` scratch preallocated. Block
  formats live once in `asset/texture_bc7.odin` and `asset/texture_bc6h.odin`.
- **Single context & atomic saves.** Create `asset.Types` once and pass it to reads/writes.
  `document_save` and `scene_save` write a temp file and atomically rename (sharing delete).
- **Scenes, prefabs & guest mounts.** A scene or prefab is one file sharing tables/columns; a
  `.prefab` has exactly one root. Shipped registry ids always win over guest mounts.

## Verification

- Core & formats: `mirai test std/serial --no-gpu`, `mirai test asset --no-gpu`,
  `mirai test std/compressor/data --no-gpu`. Add `-sanitize:address` for hostile/fuzz reader checks
  (`asset/fuzz_test.odin`, `asset/document_oom_test.odin`, `std/serial/schema_memory_test.odin`).
  When schema validation changes, run `mirai test std/serial hostile_test.odin --no-gpu
  -define:SERIAL_HOSTILE_ROUNDS=20000`.
- Authoring, migration & runtime loading: `mirai test cook/author --no-gpu` (scene/UI/texts/records
  CLI and documents), `mirai test cook/uitree --no-gpu` (`.ui` validation parity),
  `mirai test cook/migrate --no-gpu` (version steps), `mirai test engine/scene --no-gpu` (scene and
  prefab loading, field-name migration).
- CLI & generated assets: `mirai test asset cli_test.odin --no-gpu` (needs `MIRAI_ROOT`, set by
  `mirai test`) and `mirai asset verify` on written assets.
- Related domains: GPU texture block encoding in [imports](../mirai-imports/SKILL.md#verification);
  `.character` in [animation](../mirai-animation/SKILL.md); Kai scene merges in `cook/kai`.
- Benchmark (on request): `mirai test asset bench_test.odin --release -define:ASSET_BENCH=true`.
