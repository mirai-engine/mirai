# Import: current behavior

Importers run only at engine time: `cook/import` (what formats share),
`cook/import/{obj,gltf,usd,fbx}`, `cook/import/sources` (which reads what) and `cook/textures`.

## API

- `sources.project_import` is the door for the editor, `mirai import` and content tools
  ([into a project](#into-a-project)). `sources.import_source` writes elsewhere.
- `sources.source_kind` looks at the first bytes, not at the extension, except for TGA and prompts.
- `importer.import_model` reads into an `Imported_Model` and `importer.import_write` writes it;
  `prefab.model_import` adds the prefab. `Outputs` is for a source with many models that share
  parts.
- `Import_Report` says what was written, what was kept and the warnings.

## Formats

A `importer.Format` says its extensions, its version, its space, and how to recognize itself by
content. A match by content wins over one by extension.

### The reader

`Reader` keeps its data in its own arena, refuses unsafe paths and too large files, and builds
meshes with `Mesh_Builder`. Say its `source_space` before the first triangle.

### Source space

Import bakes once to meters and the axes of the engine, without negative scales or extra nodes:
positions, bones, clips, colliders, lights and UVs. A mirrored space turns the triangles over. A
plugin that builds a model by itself bakes it and declares `ENGINE_SPACE`.

### Front

Models face `-Z`. `Auto` turns only rigs whose body is recognized with confidence, and warns about
the ones it left; `front` says it by hand.

### Adding a format

1. A package `cook/import/<format>` that imports only `mirai:cook/import`.
2. Its `FORMAT`, with `version = 0`, that fills a `Reader` in the space of the source, parents
   before children.
3. Register it in `sources.FORMATS` and in `ENGINE_PACKAGES` (`cook/build/engine.odin`).
4. Tests, and a file for `cook/import/sources/fuzz_test.odin`.

### Plugin formats

From the `editor/` part of a plugin
([extensions](../../mirai-editor/references/extensions.md#importers-of-a-plugin)):

- `Import_Format_Provider` adds a format that shares caches and documents.
- `Import_Source_Provider` claims a whole source and writes scenes with `Outputs`. Its `only`
  selects an entry or a folder: ask `sources.only_matches` before opening the content, and answer
  `.Not_Found` if nothing matches. A mesh takes up to 32 slots: split larger ones with
  `mesh_material_part`.

## Import cache

Each asset keeps its `Import_Info`: source, part, hash of what it read, version of the importer and
settings. A mesh or texture is kept if nothing of that changed; documents are always followed.
`--rebuild` ignores it. **A change in what a reader gives raises `Format.version`; one in the
writer, `IMPORTER_VERSION`**, or old results stay.

## Identity and reimport

A part is the file of the output folder whose `Import_Info` names the same source, kind and part.
Importing again writes over it with its id. A new part gets a random id.

- **Entities of a prefab** take their id from their path in the hierarchy, so reordering keeps the
  changes of the instances, and renaming or moving a node may lose them.
- **Made again whole:** meshes, textures, sounds and fonts.
- **Followed:** materials, prefabs, skeletons, clips, texts and prompts keep what was changed by
  hand since the last import.
- Equal textures of one import are one file, whatever their names.
- A part that left the source leaves its file: delete it by hand. An import never writes files of
  another source.
- Everything is written aside and moved at the end. A failure leaves the project as it was.

### Parts

`owner` marks what belongs only to its model: meshes and skeletons always, clips never, and
materials when they look like an atlas of that mesh. `--parts auto|all|none` changes it and
`asset.detach` frees one.

## Into a project

The source can be anywhere and is never copied or modified. It writes in `folder`, else beside the
source when it is in the assets, else at their top.

- A material program goes to `shaders/<name>.slang` with what it includes, so the project compiles
  without the plugin that imported it. A plugin that only imports is needed only then.
- `mirai import <file>... [--project P] [--folder F] [--rebuild] [--only <path>]` prints an asset
  per line. A file that fails does not stop the others. Import many in one command, grouped by their
  options: each command opens everything again.

```bash
mirai import C:/art/hero.glb --project demo --folder characters --front auto
mirai import C:/art/walk.glb --project demo --skeleton <skeleton_id>
```

## In parallel

Jobs build and one writer places, with the same bytes with any number of jobs and in dev or release.
`output_model_ahead` builds a model while the next is read. `--profile` gives the times.

### Texture cache

Encoded textures are kept in the store of the machine by content and settings, for every project
and, in a Kai team, for everyone ([expiry](../../mirai-store/references/store.md#caches)).

### Mesh cache

The same for simplified meshes. It does not depend on materials.

## Settings of a source

`mirai import` without arguments lists them. What is not evident:

- `--scale` replaces the unit of the file: 0.01 for centimeters.
- `--normal-green-down` is for normal maps of DirectX.
- `--skeleton <id>` imports only clips, for a skeleton whose rest must match. A file of clips alone
  finds the one skeleton of the project that fits (`skeleton_resolve`); 32 zeros import it whole.
- A model needs the prefab decorators and types of an editor library. Unless the project declares an
  importer or a decorator in its `editor/` or its own plugins, `mirai import` builds one of its
  engine plugins alone (`project.import_project`): code that waits for its assets need not compile.
- `--blend keep` keeps blended what would be [masked or opaque](#blended-cutouts).
- `--srgb`, `--data`, `--normal`, `--vectors`, `--alpha-coverage` and `--cells` win over
  [what shows the image](#what-shows-an-image).
- `--sound file` (default) keeps the source. `lossless` and `smallest` allow conversion to PCM16.

### Root scale

The uniform scale that exporters leave at the root goes into the vertices when only one node uses
the mesh. Under a skin or an animated node it stays. A mesh left at a suspicious scale (10, inches,
feet) warns.

## The imported model

Rigid meshes in the space of their node and skinned ones in that of bind. Slots keep the id of the
source, never guessed from names. A file with only clips is valid.

## What is written

Native assets. A material keeps apart what was imported and what was changed, so importing again
does not lose the changes
([how](../../mirai-assets/references/kinds.md#what-was-imported-and-what-was-changed)). Skeletons
keep bodies and sockets set by hand, and clips their root. A broken image of a model warns; alone,
it fails.

## Template rigs (`cook/rig`)

`rig` replaces the skeleton of the source with a CC0 one of Mesh2Motion fitted to the mesh
([workflow](../../mirai-animation/references/animation-autorig.md#workflow)). It refuses meshes
shared by several nodes.

## Levels of detail

`lods=Auto` makes a DAG of clusters for every mesh, also skinned, and each part is drawn as fine as
its distance needs. Its error is in units of the object, which `lod_error_pixels` compares on
screen. Leaves and cards are not simplified: some go and the rest grow. `lods=None` keeps only the
original.

### Blended cutouts

A blended material whose format leaves its alpha open (`Imported_Material.alpha_open`) becomes
masked when that alpha only cuts holes, with a warning (`model_alphas`): no transmission, opacity
below 1, translucent vertex or soft gradient. One whose alpha is solid in every texel becomes
opaque. `--blend keep` leaves both. A plugin format sets `alpha_open` only if its source does not
tell them apart.

### Masked cards

Cards with alpha are cut to their outline: small clean leaves become opaque, which is much cheaper,
and the rest keep a tight polygon with alpha. Only one with nothing visible is dropped.

## Collision

Only the colliders the source brings; it never invents one. Names in any format: `UCX_` hull, `UBX_`
box, `USP_` sphere, `UCP_` capsule, `-colonly` and `-convcolonly` only for collision, `-col` and
`-convcol` also drawn. glTF and USD, also by their physics extensions.

## Textures (`cook/textures`)

- Model and standalone textures default to uncompressed storage. Use `--blocks` to opt into
  lossy block compression.
- In blocks, normals go to `BC5`, HDR to `BC6H`, color and data with alpha to `BC7` and opaque data
  to `BC1`. The image use decides between sRGB and linear.
- Mips are averaged in linear light, normals are normalized again, and `alpha_coverage` keeps the
  leaves far away. The cutoff is that of the material over its opacity: an image of a model held
  against several is a texture for each (`model_coverage`).
- `cells` makes an atlas: no level, block or fill mixes two cells, whose sides are multiples of 4.
- Coverage and format are those of the alpha `channels` gives.
- `.exr` (`movie.exr_decode`: scanline, half or float RGB with optional A, uncompressed or ZIP) and
  `.hdr` are floats. An EXR NaN becomes 0 and an infinity the largest half. Uncompressed data,
  alpha below 1 or a negative channel gives `RGBA16F`, which keeps RGB and alpha above 1.
  Otherwise the format is `BC6H`, which has no alpha.
- **A change in the output raises `BUILD_VERSION`.**

### What shows an image

An image imported on its own asks the project what its settings leave out (`texture_resolve`): the
maps of materials give its use, the cutoff of masked ones its coverage (the highest), and the
`flipbook` of effects its cells. Its name decides the use when none or several do. The report says
what each came from, and a conflict warns. It is asked when importing: import again after giving an
image to its first material or effect. Heights by name (`height`, `displace`, `_disp`) of more than
8 bits keep them unless `--blocks` or `--uncompressed` is given.

### Heightmaps (`cook/textures/heightmap.odin`)

8 or 16 bits read as linear from 0 to 1.

## OBJ

Meters, `+Y` up. A mesh per `o` or `g` and a slot per `usemtl`. `map_d`, `map_Pr` and `map_Pm` read
the channel of `-imfchan`; without one, opacity is the alpha of its image or else its gray, and one
image for both roughness and metal is packed as in glTF. A gray `map_Bump` is heights
([packings](#maps-in-other-packings)).

### Maps in other packings

`cook/import/maps.odin` is for every format: `scalar_map` moves a channel, `metal_rough_maps` joins
two images, `opacity_map` takes an opacity apart from the color with its own UVs (joined to the
color when it blends, which needs equal UVs), and `bump_map` turns gray heights into a normal map,
`BUMP_DEPTH` deep.

## glTF and GLB

Metallic-roughness and the usual extensions, converted to OpenPBR. Refused: Draco, instancing,
points, lines and shear. Cameras are skipped. A light without a range ends at 0.5 lux.

### Skinned meshes

One `.skeleton` per skin, up to 8 influences, and no entities for the bones. It detects the body,
and adds `grip_left` and `grip_right` on the palms (X to the fingers, Y across, Z out) unless the
source has them.

### glTF clip markers

`extras.markers` of the animation (`[{"name":"foot_l","time":0.27}]`).

### glTF morph targets

Weights of a node that differ from those of the mesh go to `Morph_Weights`.
Animation curves can drive the other targets. The reader releases the working memory of each
shape after computing its tangent deltas. The mesh builder drops a delta only when its packed
position, normal and tangent are all zero. Target names and weights stay even on empty ranges.

### glTF clips

Tracks, bones and entities name a node by its path (`asset.node_path_join`). Siblings with one name
are told apart by their order in the file: `Lever`, `Lever (2)`, `Lever (3)`. A path longer than
`NODE_PATH_MAX`, which leaves room for the curves of its morphs, keeps its first ancestors, its
parent as `_h<hash>` and its name, in FBX too. Names stay as the source has them, spaces at their
ends included, in the paths and in the entities.
Morph weights are tracks `<path>/@morph/<target>`.

## USD

Composed or binary files need `usdcat`. Polygon meshes, `UsdPreviewSurface` (each input from the
channel it is connected to) and lights. Refused:
subdivision, instancers, time samples and USDZ.

## FBX

FBX 7 or newer, by [ufbx](../../../../third_party/ufbx/UPSTREAM.md). Clips are sampled at the rate
of the scene, and custom animated numbers become curves. Lights and cameras warn. A gloss texture
becomes roughness where the shader says it is one; the shininess texture of a Phong has no defined
scale and only its value is read.

## Sounds

WAV and Ogg Vorbis of one or two channels keep their file and sample rate by default.
`--sound lossless` encodes 16-bit samples at mixer rate. `--sound smallest` also keeps an Ogg
when its file is smaller than the encoded samples.

## Fonts

One TrueType or OpenType per file. For a collection use `fonttools ttLib -y 0`; WOFF is refused.

## Prompts

A folder of images named by the usual packs, or a `<name>.prompts.json`, make a `.prompts` with its
atlas:

```json
{"entries": [
  {"family": "Xbox", "input": "South", "image": "xbox/xbox_button_color_a.png"},
  {"family": "Keyboard", "input": "Key", "key": "Space", "image": "keys/keyboard_space.png"}
]}
```

## What it does not do

It writes prefabs, not scenes (a plugin with a whole source does). A plugin fills its components in
the prefab with a `prefab.Prefab_Decorator`, the only field of an Editor storage; colliders need
that of physics, and clips, skeletons and morphs that of animation: without it the import fails
instead of losing them.
