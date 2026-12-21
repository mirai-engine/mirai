---
name: mirai-imports
description: Mirai importers that convert OBJ, glTF/GLB, USD, FBX, static and skinned meshes, morph
  targets, sockets and animations, and images (HDR, 16-bit, cubes and arrays) to .mesh, .skeleton,
  .mat, .tex and .anim, WAV and Ogg Vorbis to .sound, TrueType and OpenType fonts to .font and
  prompt manifests to .prompts with their atlases (`cook/import`, its formats
  `cook/import/obj`, `gltf`, `usd` and `fbx` (ufbx), `cook/import/sources`, `cook/textures`,
  `cook/rig` template rigs, `cook/cache`, the `mirai import` command), and the formats and whole
  sources a plugin adds to the editor (`Import_Format_Provider`, `Import_Source_Provider`). Use when
  importing or verifying a model, animation, texture, font or prompts, when changing or
  adding an import format, when importing with a plugin or when regenerating the demo's imported
  assets.
---

# Importing models and textures

Importers are *engine-time*: they read art sources and write native binary assets; runtime reads
only the assets.

## Map

- API, CLI, `Imported_Model` and writing: [API](references/imports.md#api),
  [into a project](references/imports.md#into-a-project),
  [what is written](references/imports.md#what-is-written).
- Identity, reimport, parts (`owner`), caches and parallel builds:
  [identity](references/imports.md#identity-and-reimport), [parts](references/imports.md#parts),
  [import cache](references/imports.md#import-cache),
  [texture cache](references/imports.md#texture-cache),
  [mesh cache](references/imports.md#mesh-cache),
  [in parallel](references/imports.md#in-parallel).
- Formats, reader, source space, front, root scale, LODs, collision and template rigs:
  [formats](references/imports.md#formats), [front](references/imports.md#front),
  [root scale](references/imports.md#root-scale),
  [LOD](references/imports.md#levels-of-detail), [collision](references/imports.md#collision),
  [template rigs](references/imports.md#template-rigs-cookrig)
  ([auto-rig workflow](../mirai-animation/references/animation-autorig.md#workflow)).
- Format specifics: [OBJ](references/imports.md#obj),
  [glTF/GLB](references/imports.md#gltf-and-glb), [USD](references/imports.md#usd),
  [FBX](references/imports.md#fbx), [textures](references/imports.md#textures-cooktextures),
  [sounds](references/imports.md#sounds), [fonts](references/imports.md#fonts),
  [prompts](references/imports.md#prompts).
- Plugin importers & decorators: [plugin formats](references/imports.md#plugin-formats),
  [decorators & limits](references/imports.md#what-it-does-not-do),
  [editor extension](../mirai-editor/references/extensions.md#importers-of-a-plugin).
- Output formats & verification: [asset types](../mirai-assets/references/formats.md#asset-types),
  [versions](../mirai-assets/references/formats.md#versions),
  [asset CLI](../mirai-assets/references/cli.md#subcommands).

## Workflow

1. **Import files.** `mirai import <file>... --project P [--folder F]` writes native assets into
   `<project>/assets/` and material programs to `shaders/<name>.slang`. Editor, CLI and content
   tools all share `sources.project_import`. Verify with `mirai asset verify`, `ls` and `info`.
2. **Import from code.** Call `sources.project_import`, or lower-level `importer.import_model` ->
   `importer.import_write` + `cook/prefab.model_prefab` (`Import_Options.world`).
3. **Add or change a format.** Create `cook/import/<format>` (zero cross-format imports), export
   `FORMAT :: importer.Format{...}`, register in `sources.FORMATS`
   ([how](references/imports.md#adding-a-format)). Bump `Format.version` on reader output changes
   or `IMPORTER_VERSION` on writer changes.
4. **Plugin importers.** Provide `Import_Format_Provider` or `Import_Source_Provider` from a
   plugin's `editor/` part ([plugins](references/imports.md#plugin-formats)).
5. **Reimport.** Re-run `mirai import` on the same source to update in place while preserving ids
   and manual edits (`--rebuild` forces full rebuild).

## Invariants

- **Format isolation & single implementation.** Formats never import each other; core knows no
  format. Mips/BC encoding live once in `cook/textures`, PBR conversions in `cook/import/pbr.odin`,
  geometry in `std/geom`, transforms in `std/math`.
- **Bake space, units, root scale and front once.** Readers populate source space; import bakes
  meters, engine axes, `-Z` facing and eligible root uniform scales once with no added nodes or
  negative scales. Source files are never modified.
- **Reject rather than approximate.** Unsupported features (shear, perspective, zero scale, Draco,
  subdivision, time samples, images > `asset.TEXTURE_MAX_SIZE`) fail with a named error; ignored
  non-breaking metadata warns. No size or triangle cap settings exist (mip streaming and projected
  LOD error govern budgets).
- **Explicit, transactional, self-contained outputs.** The editor never auto-imports. Sources stay
  where they are; outputs are native `WORKING_CODECS` project files + `shaders/<name>.slang` (with
  copied helper includes from import-only plugins). Writes stage to scratch and roll back atomically
  on failure (`writer_rollback`); projects build and ship without art sources or import-only
  plugins.
- **Stable identity & non-destructive reimport.** First import assigns random ids; reimport matches
  parts by `(source, kind, name)` in `Import_Info`, keeping ids, `owner`, material overrides,
  manual skeleton body/sockets and clip roots. Imports never modify another source's files.
- **Deterministic & content-cached.** Single-threaded, parallel (`Import_Options.worker`), dev and
  release runs produce byte-identical assets for the same inputs/settings
  (`serial.file_write_changed` skips identical rewrites). Heavy builds cache in the machine store
  (`cook/cache`: `cache-textures`, `cache-meshes`), with batched `cache.lookup` (textures of a
  cook, meshes of a model); the machine sweep expires them
  ([store caches](../mirai-store/references/store.md#caches)).
- **Baked LODs, authored collision, perceptual BC.** LOD chains bake on import; only
  source-authored colliders are stored (no auto-generated colliders); block textures encode with
  perceptual metrics and RDO (`RDO_LAMBDA_DEFAULT`).
- **Safe, bounded readers.** Unsafe/device paths are rejected, reads cap at `MAX_SOURCE_BYTES` and
  `MAX_DEPTH`, and parsing uses its own arena (never draining the caller's `temp_allocator`).

## Verification

- Core & format suites: `mirai test cook/import --no-gpu`, `mirai test cook/rig --no-gpu`,
  `mirai test cook/import/obj --no-gpu`, `mirai test cook/import/gltf --no-gpu`,
  `mirai test cook/import/usd --no-gpu` (crate/composed cases need `usdcat`),
  `mirai test cook/import/fbx --no-gpu`, `mirai test cook/import/sources --no-gpu` (CLI tests use
  `MIRAI_ROOT`; full `mirai import` -> `mirai-import` path needs built engine),
  `mirai test cook/cache --no-gpu`.
- Textures: `mirai test cook/textures --no-gpu` (CPU decode, heightmaps, uncompressed cache); drop
  `--no-gpu` when touching GPU BC block encoding (uses shared device under graphics validation).
- Related packages: `mirai test cook/prefab --no-gpu` on hierarchy changes;
  `mirai test asset --no-gpu` on format/version changes;
  `mirai test cook/build cook_cache_test.odin --no-gpu` on cook cache changes;
  `mirai test plugins/<plugin>/editor --no-gpu` for plugin providers.
- Fuzz & fixtures: `cook/import/sources/fuzz_test.odin` covers truncated/mutated fixtures (extend
  for new formats). Regenerate FBX fixtures with `uv run assets/fixtures/fbx.py` and ufbx bindings
  with `uv run scripts/ufbx_binding.py`. Re-import `prompts_kenney` after prompt changes and run
  `mirai asset verify`.
- Determinism check: import before/after or with `--rebuild` into separate folders and compare with
  `diff -r` / `cmp` (must be byte-identical).
