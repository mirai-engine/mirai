# Import: current behavior

All packages are *engine-time*: `cook/import` (core: `Imported_Model`, `Reader`, source space, PBR
conversions, writer, settings, images/sounds/fonts/strings/prompts), format packages
`cook/import/{obj,gltf,usd,fbx}` (each exports `FORMAT`, zero cross-format deps),
`cook/import/sources` (`FORMATS`, `source_kind`, `project_import`, `import_source`, used by
`editor/import.odin` and `mirai-import`), and `cook/textures`.

## API

- `sources.project_import(root, path, folder, options, imports)` imports a source from anywhere
  into the project at `root` ([into a project](#into-a-project)); `sources.import_source` imports
  into `Import_Options.documents`: a model (assets + prefab if nodes exist), image (`.tex`),
  sound, font or prompt pack, or a source a plugin imports whole.
- `sources.source_kind` sniffs first bytes (TGA by extension, prompts by `.prompts.json`).
- `importer.import_model` parses into an arena-backed `Imported_Model`; `importer.import_write`
  writes assets (`Import_Report`); `prefab.model_import` adds `cook/prefab.model_prefab`.
- `Outputs` (`outputs_begin`, `output_root`/`part`/`parts`/`model`/`input`/`info`/`written`/
  `warn`/`program`, `outputs_end`) handles multi-asset whole-source imports, deduplicating shared
  parts by `(kind, name)`.
- `Error` is `{code, message}` (`temp_allocator`). `Import_Options` carries settings, `store`
  (its caches; nil: none), `cache_source`, `documents`, `root`, `registry`, `world`, `rebuild`,
  `worker`, `gpu` and `progress`. `Import_Report` lists each `Written` asset (`id`, `kind`,
  `name`, `path`, `bytes`, `kept`), the warnings and the `programs`. Also exposes `mesh_levels`
  and `pbr.odin` conversions.

## Formats

`importer.Format` declares `extensions` (fixed array), `version` (bumps rebuild key), default
`space`, output `folder` (default stem), and `sniff` (`SNIFF_BYTES` -> `Content`, `No`,
`Extension`). `format_find` prefers `Content` matches over `Extension` matches.

### The reader

`Reader` accumulates into the model arena, rejects unsafe paths, reports `fail`/`warn`, and builds
meshes via `Mesh_Builder` (`Corner` defaults missing UV to 0 and `uv1` to `uv`). `builder_morph`
records sparse engine-space deltas (unsharing flat deformed faces; computing MikkTSpace tangent
deltas at weight 1). `source_space(r, space)` sets file space before the first triangle.

### Source space

`Source_Space{meters_per_unit, axes, v_origin}` maps source axes to engine `+X/+Y/+Z` (negative
determinant = mirror; `ENGINE_SPACE` is meters, `{X,Y,Z}`, V from top; `GLTF_SPACE` uses
`FACING_PLUS_Z`). Import bakes once so assets hold meters and engine axes with no negative scales:
- **Corners:** transforms position/normal/UV (`1-v` on `Bottom`), flips winding and bitangent sign
  on mirror, generates MikkTSpace tangents (`geom.corner_tangents`) per normal-map UV (splitting
  vertices when needed).
- **Space bake (`space_bake`):** conjugates node/bone TRS (`C T C⁻¹`), inverse binds, clip keys,
  light sizes/frames (lights shine `-Z`), and material UV transforms (`Bottom`). Identity space is
  a no-op.
- **Ingest:** `basis_validate` requires `ENGINE_SPACE` on `Imported_Model.space`. A provider
  building a model directly declares that space after baking its data. Models, skeletons and clips
  are written through `output_model` / `output_model_ahead`.

### Front

All models face `-Z`. `Import_Settings.front` rotates about `+Y` after parsing (`model_front`,
`space_turn`) without re-reading. `Auto` rotates purely-skinned rigs using confident `body_detect`
(mixed static+skinned levels stay untouched; unrotated rigs warn because `.skeleton` stores no
forward).

### Adding a format

1. Add `cook/import/<format>` importing only `mirai:cook/import` (or put in a plugin).
2. Export `FORMAT :: importer.Format{...}` (`version = 0`) plus optional `format(&options)`.
3. Populate `Reader` in source space (meshes, `.mat` values, images with `green_down` for DX
   normals, parents before children).
4. Register in `sources.FORMATS` and `ENGINE_PACKAGES` (`cook/build/engine.odin`).
5. Add format tests (`importer.import_model`) and fuzz fixtures in `cook/import/sources`.

### Plugin formats

Plugin editor packages provide
([extensions](../../mirai-editor/references/extensions.md#importers-of-a-plugin)):
- `Import_Format_Provider{format}`: extra `importer.Format` with `prepare`/`release` options,
  sharing standard cache/documents. `mirai import` loads the project's editor library (building if
  stale) when needed (`editor.import_library`).
- `Import_Source_Provider{source}`: claims files via `claims(path, head)` before formats and emits
  whole scenes/assets via `Outputs`. Example: external `unreal` catalog plugin, which a project
  needs only while importing ([into a project](#into-a-project)).
  Its `run` receives `only`, an optional case-sensitive source-relative path with forward slashes.
  Use `sources.only_matches` before opening an entry's payload. An exact match selects one entry
  and a directory prefix followed by a slash selects its subtree. Return `.Not_Found` if no entry
  matches. Use a separate lifetime for each model read or hand ownership to `output_model_ahead`.
  Providers can read meshes with `keep_oversized_material_meshes` and partition their slots with
  `mesh_material_part` before writing. Each cooked mesh holds up to 32 slots.

## Import cache

Each asset's `Import_Info` (`asset.import_peek(path, types)` reads it without the bulk) records
source file name, part name, index, size/hash of decoded input, `importer` and `importer_version`
(`IMPORTER_VERSION` + `Format.version`) and `settings_hash` (mesh: levels/front/rig/
`MESH_CACHE_VERSION`; texture: `Build_Options`/`BUILD_VERSION`/encoder; sound: its coding;
materials/skeletons/clips: 0). Changing texture settings preserves cached meshes and vice versa.
`writer_reuse` keeps a mesh or texture file as it is (`Written.kept`) when its version, `owner`
and `Import_Info` match what the import would build now. Documents (materials/skeletons/clips/
prefabs) are always followed; `--rebuild` bypasses reuse.

## Identity and reimport

`cook/import/identity.odin`: every part of a source is a file of the folder of the outputs
(`Import_Options.documents` and the import's folder under it), named after what the source calls
it (`asset.safe_path`), then `<name> (2)` and on. The file there whose `Import_Info` names the
same source file, kind and part name is that part: importing again writes over it, keeping its
id and whether it is a part of the prefab. A part without one gets a new file and a random id.
Each part is written to the scratch folder `.mirai/tmp/import-*` of the project and moved over
its file once whole; a failure gives back every file the import wrote over and removes those it
made (`writer_rollback`).
- **Made again whole:** meshes, textures, sounds, fonts (never edited by hand).
- **Documents** (`followed`): materials, prefabs, skeletons, clips, texts, prompts. The import
  writes the document as the source gives it and follows it onto the file there
  (`document_follow`, `cook/import/documents.odin`): what was changed in it since the last import
  stays ([what is written](#what-is-written)). A material of a model is followed from what the
  import gives (`material_follow_save`), encoded once, with no file in the scratch folder.
- **Shared textures:** a texture part whose content (`texture_content`: the image's hash and
  texels, its decoder and `settings_hash`) is that of an output the import gave before is that
  output, whatever its name: the models of one `Outputs` (each package of a level, named after
  itself) and the rows of one model share one `.tex`, built and written once under the first
  name; re-importing keeps its id. A model after the first names it only when the first wrote
  it (`Output.written`), and none builds it again, `--rebuild` included. A copy written by an
  import before this lookup is a part the source no longer has (below): delete it.
- **Root & parts:** root is prefab/texture/sound without `owner`. Renamed source parts become new
  assets; a part the source no longer has leaves its file as it is. Imports never write another
  source's files.

### Parts

`cook/import/parts.odin` sets `owner` to the model prefab when an output belongs solely to it:
meshes/skeletons always; clips/unused textures never. Under `Parts.Auto`, a material is a part iff
it has textures, serves one mesh, UVs stay in `0..1` (`PARTS_UV_SLACK`) without spanning edge-to-
edge, leaves `PARTS_MIN_UNUSED` grid cells empty, and its texture does not tile (`PARTS_SEAM_STEPS`
/ `PARTS_EDGE_CONTENT`). Textures used exclusively by part materials become parts. `owner` persists
across reimports (`asset.detach` clears it) unless overridden by `--parts auto|all|none`.

## Into a project

`sources.project_import` is the one entry point the editor, `mirai import` and content tools
use. It reads the source where it is (a file or a folder anywhere on disk, never copied) and
writes under the project's `assets/`: in `folder` when given (relative, forward slashes, never
leaving the assets), else the source's own folder when it is under them, else their top. The
formats and whole sources the plugins of the project add, and the game's types the prefab is
written in, come from `Library_Imports` (`editor.import_library` in the import program).
- **Programs of materials:** `output_program` writes a generated program as
  `shaders/<name>.slang` of the project (first line `//! mirai <domain> <name>`), over a file of
  that name; two programs of one import with one name and other text fail. Each `#include`d file
  of an import-only plugin's shaders (`program_helpers`) is copied beside it, so the project
  compiles without that plugin.
- **Plugins that only import:** `importer.import_only(manifest)` is a plugin without a runtime
  part that reads sources, or one that depends on such a plugin (such as `unreal` and
  its bridges). The project needs it only while importing.
- **CLI:** `mirai import <file>... [settings] [--project P] [--folder F] [--rebuild] [--store S]
  [--only <path>] [--profile]` needs a project: `--project`, else the one that holds the file.
  It prints one asset per line (id, kind, bytes, path) with what it holds indented, then warnings;
  progress and failures (`mirai import: <file>: <reason>`) go to stderr. Exit 0 done, 1 failed,
  2 misuse. Several files of one command share its options and its process (the import program,
  the editor library and the org's cache of the project open once), each with its report; one that
  fails is said, the others go on, and the exit code is the worst. Group a bulk import by options
  (color images, `--normal` images, models), not one command per file.

```bash
mirai import C:/art/hero.glb --project demo --folder characters --front auto
mirai import demo/assets/fx/*.png
mirai import C:/art/walk.glb --project demo --skeleton <skeleton_id>
```

## In parallel

Workers build and write one mesh or texture at a time into a scratch file, then release its
buffers. The writer places the files and follows documents in order, holding only transaction
metadata across models. `output_model_ahead` plans a model's ids at once and builds it in a job
while the caller reads the next model. One model can be pending. `outputs_settle` writes it and
releases it before another model is queued.
`--profile` / `asset.import {profile:true}` reports per-zone timings (`importer.profile_totals`).

### Texture cache

`cook/textures/cache.odin` caches encoded textures in store `cache-textures` (`cook/cache`) keyed
by `textures.cache_key_build` (the hash of the source bytes/texels + `settings_hash`) or
`cache_key_blocks` (for RGBA8 cooking). Shared across projects/worktrees; `cache.lookup` batches
remote `cache.Source` fetches before jobs run (in a project of a Kai org, `cook/kai.org_cache_open`
takes keyed results from the org's cache on its server and gives it what it built). `--rebuild`
bypasses reads.

### Mesh cache

`mesh_cook` caches simplified levels/clusters/colliders in store `cache-meshes` keyed by
`mesh_content_hash` + `mesh_build_hash` + `MESH_CACHE_VERSION` (without materials/id). Skips
simplification and DAG construction on cache hit; `--rebuild` bypasses reads.

## Settings of a source

`Import_Settings` (zero = defaults; `IMPORT_USAGE`) are given to each import; an asset's
`Import_Info.settings_hash` records those it is made from:
- `image` (`Normal_Green_Down` flips green); `alpha_coverage` preserves mip alpha coverage.
- `rdo_lambda` (0 = default, negative via `--rdo-lambda 0` = lowest error).
- `front` (`auto|negative_z|z|x|negative_x`); affects mesh hash.
- `scale` (`--scale <meters-per-unit>`): replaces the file's unit before baking, including for
  geometry, bone translations, inverse binds and translation keys. Use `0.01` for centimeters.
- `rig` (`Humanoid` or Mesh2Motion animal; `rig_crotch`/`rig_neck` override humanoid fit).
- `skeleton` (`--skeleton <id>`): imports `.anim` only, bound to an existing skeleton (no meshes/
  materials/prefab). The tracked bones and their ancestors must match the destination rest frames.
- `sound` (`--sound smallest|lossless|file`): `Smallest` (default) keeps a short Ogg's file where
  smaller than its samples coded, `File` every file as it is ([sounds](#sounds)).

### Root scale

`model_scales` (`cook/import/scale.odin`), with no setting, after the space (whose
`meters_per_unit` already turned the declared unit into meters): the positive uniform scale of a
root node and of each node that is the only child of one of those that draws nothing (the groups an
exporter adds to change units) goes down the hierarchy into every mesh one node alone draws
(vertices, bounds, morph deltas, colliders; LODs and outlines are built after). The nodes above
take 1 and their children the scale and offset they lost, so world transforms stay exact. It is
never moved under a root that holds a skin or a node a clip moves, and a mesh other nodes also draw
keeps it on its nodes; scales of nodes below the root are their own (a level's props). A
non-skinned mesh still drawn at a factor of `UNIT_FACTORS` (10ⁿ, inches, feet) warns once, naming
why it was not baked.

## The imported model

`Imported_Model` is engine-agnostic plain data: rigid meshes in node space, skinned meshes in bind
space, parents before children in engine space, only referenced materials (deduped as `name (n)`).
Clip-only / skin-only files are valid models.

## What is written

Every output is a file in the target folder (existing ids followed in place) with `Cooked` flag,
`Import_Info`, BC textures and compressed mesh/texture streams.
Materials preserve user overrides via `asset.material_follow` (`imported` vs `material` layers,
program params, `overlays`, `hidden`); skeletons preserve manual body/sockets; clips preserve
manual roots. Broken model images warn; broken loose images fail. `mirai import` builds engine
first (stderr) and prints asset report (stdout; exit 0 ok, 1 fail, 2 usage).

## Template rigs (`cook/rig`)

Non-`Source` `rig` replaces source skins/skeletons (`cook/import/rig.odin`) with CC0 Mesh2Motion
rigs (`Humanoid`, `Fox`, `Horse`, `Bird`, `Dragon`, `Kaiju`, `Shark`, `Snake`, `Spider`; generated
by `scripts/gen_rig_templates.py` from `fetch_mesh2motion.py`). Humanoid fits horizontal slices
(floor/crotch/neck/top, mirrored; warns if `rig_crotch`/`rig_neck` needed); animals deform template
surface to mesh (`register.odin`). Rejects nodes with mesh + children or shared multi-node meshes.

## Levels of detail

`lods=Auto` builds a cluster DAG (`asset.mesh_build_dag`, `geom.cluster_dag_build`) for every
mesh, static or skinned: a mesh has no levels of its own, and the cut of its DAG takes each part
as fine as its distance needs (`lods=None` keeps level 0 only, `geom.cluster_level_build`):
- Skin and morph targets ride the vertices of the DAG, whose simplification keeps the borders
  its groups share (`geom.simplify` with locked borders).
- **Foliage pruning:** submeshes with >= `ISLANDS_MIN` small islands (<= `ISLAND_MAX_TRIANGLES`)
  bucket by radius octave and prune via `geom.islands_reduce` instead of quadric collapse.
- A cluster's `error` and `parent_error` hold the max geometric/attribute/island error in object
  units, which the renderer's `lod_error_pixels` cuts by.

### Masked cards

`cook/import/cutout.odin`, `outline.odin` (always active, no toggle): cuts small `Mask` islands
into conservative opaque outlines (supports skinned/morph meshes by interpolating corner weights).
Clean leaves (`<= OUTLINE_TRIANGLES`, `<= 1/OUTLINE_COVERAGE` area, error `<= CUTOUT_LEAF_ERROR`)
become two-sided opaque geometry (`<name> outline` material slot if mixed, with `alpha_fill`
bleeding base color into transparent texels); complex clusters keep alpha-tested tight convex
hulls (<= 8 corners). Empty cards drop.

## Collision

Import stores only source-authored `asset.Collider` rows (never auto-generates; prefabs add `Auto`
`Collider` only when present):
- Naming conventions (all formats): `UCX_` (hulls per piece), `UBX_` (box), `USP_` (sphere),
  `UCP_` (capsule), `-colonly`/`-convcolonly` (collision-only), `-col`/`-convcol` (drawn+collider).
- glTF: `KHR_physics_rigid_bodies` / `KHR_implicit_shapes` and `OMI_physics_body`/`shape`.
- USD: `PhysicsCollisionAPI` (`Mesh` approximation, `Cube`/`Sphere`/`Capsule`/`Cylinder`/`Cone`).
- Plugins: fill `Imported_Mesh.collision` directly (e.g. Unreal `BodySetup`).
  A whole-source provider whose components refer to named collision meshes reads the model
  with `keep_named_collision_meshes` so their names and geometry remain available.

## Textures (`cook/textures`)

`source_decode` (`vendor:stb/image`) decodes `.hdr` (`RGBA32F`), 16-bit PNG (`RGBA16`) and other
formats (`RGBA8`; no EXR). `build` generates full per-layer mip chains (linear-light color,
renormalized normals with optional `green_down` flip, direct HDR average, optional `channels`
swizzle/invert, bisected `alpha_coverage` preservation; rejects sides > `asset.TEXTURE_MAX_SIZE`).
`channels.decode_srgb` linearizes source RGB before remapping, leaving source alpha linear.
- Formats (`stored_format`): `BC5` normals and `vectors` (two linear channels averaged as they
  are, `Image_Use.Vectors`, `Texture_Flag.Vectors`), `BC6H` opaque non-negative HDR (else
  `RGBA16F`), `BC7` color/alpha-data, `BC1` opaque data (or uncompressed `RGBA8`/`RGBA16`/`RGBA16F`
  when requested).
- Slang compute encoder runs on a shared headless GPU context and applies `rdo_lambda`. Non-BC
  GPUs decode on load in `host`. Bump `BUILD_VERSION` on output changes.

### Heightmaps (`cook/textures/heightmap.odin`)

`heightmap_decode` reads 8/16-bit images linearly into `[0,1]` (no sRGB, mips or alpha); rejects
HDR and PNM before decoding.

## OBJ

Meters, `+Y` up, V from bottom; splits meshes by `o`/`g`, triangulates polygons via `std/geom`,
assigns slots per `usemtl`. Reads MTL `Kd` (0.8 default), `Ke`, `Pr`/`Pm`/`Ns`, `d`/`Tr` (`blend`
or glass transmission `1-d` with `Ni`), `map_Kd`, `map_Ke`, `norm`/`bump` (`-bm`); skips `map_Pr`/
`map_Pm`.

## glTF and GLB

Uses cgltf (default scene, TRS/decomposed matrix, `NORMAL`/`TANGENT`/`TEXCOORD_0..1`/`COLOR_0`,
`EXT_meshopt_compression` for attributes/`QUATERNION`/`EXPONENTIAL`).
- Materials: metallic-roughness, relative emission, `alphaMode`, `doubleSided`,
  `KHR_texture_transform`, transmission/ior/volume/specular/clearcoat/diffuse-transmission/unlit;
  converts specular-glossiness, `ior=0`, sheen -> LTC fuzz, anisotropy -> OpenPBR.
- Lights: `KHR_lights_punctual` (`Sun`, `Point_Light`, `Spot_Light` with `innerConeAngle` as
  its `inner` share of the outer cone; missing range -> 0.5 lux).
- Rejects Draco, compressed indices/normals/`OCTAHEDRAL`, GPU instancing, points/lines, shear,
  zero scale, missing `TEXCOORD`; skips cameras.

### Skinned meshes

Each skinned node writes a unique mesh (`JOINTS_0..1`/`WEIGHTS_0..1`, up to 8 influences, quantized
to sum 255 via `asset.skin_weights_quantize`, affine invertible inverse binds). One `.skeleton` per
skin (bones are not prefab entities); auto-detects body map (preserving manual body/sockets on
reimport) and sets `Animation_Root` to moving pelvis parent (preserving manual root).

### glTF clip markers

`extras.markers` (`[{"name":"foot_l","time":0.27}]`) imports as sorted clip markers (rejects empty
name or negative/non-finite time).

### glTF morph targets

Stored in `morphs`/`morph_deltas` (up to `asset.MESH_MAX_MORPHS`; uniform across primitives;
`POSITION`/`NORMAL`/`TANGENT`). `node.weights` differing from mesh defaults store in
`Morph_Weights` (capped at `asset.MORPH_WEIGHTS`).

### glTF clips

Tracks target escaped name paths (`%25`, `%2F`) with `name_hash` (duplicate sibling names fail;
unnamed nodes become `Skeleton`/`Mesh`/`Node`). Preserves `STEP`/`LINEAR`/`CUBICSPLINE` (Hermite);
`weights` becomes `<path>/@morph/<target>` Float tracks. Rejects duplicate channels, matrix-animated
nodes, null quaternions and non-increasing/non-finite times.

## USD

Flattens crate/composition via `usdcat --flatten --skipSourceFileComment` (bare non-composed USDA
works without it; otherwise `Tool` error). Reads polygonal `subdivisionScheme="none"` meshes
(`primvars:normals`, `st`/`st1`, `displayColor`), `metersPerUnit` (0.01 default), `upAxis`, xform
ops, `UsdPreviewSurface` + `UsdUVTexture` + `UsdTransform2d`, and UsdLux lights (`SphereLight`,
`RectLight`, `DiskLight`, `Spot_Light` cone, `DistantLight`). Rejects subdivision, instancers,
curves, NURBS, time samples, specular workflow, multi-`UsdTransform2d`, shear, USDZ.

## FBX

FBX 7+ binary/ASCII via [ufbx](../../../../third_party/ufbx/UPSTREAM.md) (FBX 6 rejected).
Declares `GlobalSettings` units/axes, strips namespaces when unique, bakes Maya `Rrs` segment scale
compensate (zero animated parent scale rejected), bakes `Geometric*` transforms, keeps top 8 skin
influences per vertex, imports blend shapes, converts ufbx PBR shaders (assembling single-channel
roughness/metalness into `.Metallic_Roughness`), samples Euler stacks at scene FPS with linear
reduction, maps `DeformPercent` to `@morph` and animated custom numeric properties to Float curves.
Rejects NURBS, multi-skin meshes, non-root skin bones; warns on lights/cameras/curves.

## Sounds

`cook/import/sound.odin` decodes WAV/Ogg (1-2 ch; >2 -> `Unsupported`) via `audio.decode` and
stores `Lossless` 16-bit (`audio.sample_pcm16`) resampled to `audio.MIXER_RATE` (Kaiser-windowed
sinc), or the file, at its own rate. By default (`Smallest`) an Ogg keeps its file where it is
smaller than `MLPC` (most are 2-4x smaller; a click with silence codes smaller), whatever its
length. Either form stays as it is in the mixer, which decodes it as it plays
([feeds](../../mirai-platform/references/audio.md#feeds)): memory holds the stored bytes.
`.Lossless` always codes, `.File` keeps every file; the coding is in the settings hash.
Verifies Ogg page CRCs before stb_vorbis (`Malformed` if no intact pages).

## Fonts

`cook/import/font.odin` validates TrueType/OpenType (`ui.font_init`) and stores compressed bytes as
`<name>.font`. Rejects TTC (suggests `fonttools ttLib -y 0`) and WOFF; FreeType errors ->
`Malformed`.

## Prompts

`cook/import/prompts.odin` imports prompt folders (`prompts_names.odin` picks simplest filename
variant) or `<name>.prompts.json` manifests into power-of-two sRGB atlases owned by `.prompts`:

```json
{"entries": [
  {"family": "Xbox", "input": "South", "image": "xbox/xbox_button_color_a.png"},
  {"family": "Keyboard", "input": "Key", "key": "Space", "image": "keys/keyboard_space.png"}
]}
```

## What it does not do

Does not write scenes (whole-source plugins do), USD blend shapes/cameras/USDZ, or compile OpenUSD.
`cook/prefab.model_prefab` builds prefabs via `author.scene_file_bytes` keeping rigid
`Animation_Target.path`, `Mesh_Renderer`, `Pose_Source.rig`, `Bone_Attachment` (`bone.<hash>`
sockets), `Animation`, and `Hidden` (omitting bone entities and unavailable plugin components).
