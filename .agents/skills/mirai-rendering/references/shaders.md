# Shaders (`cook/shaders/`)

Single Slang source in `shaders/`. All generated outputs are **untracked** and produced
automatically by `mirai shaders`, `mirai check`, `mirai test`, and `mirai build` (no-op when
current):

- Engine outputs (untracked): `shaders/build/` (packed SPIR-V/MSL + cook shaders),
  `render/shaders_gen.odin`, `rhi/shaders_gen_test.odin`.
- Project outputs (untracked): `<project>/.mirai/shaders/` (`catalog.json`, `manifest.json`,
  compiled stages).
- Exception: generated Odin shader bindings (`BINDINGS_FILE` under `game/shaders` and
  `<plugin>/runtime/shaders`) **are** tracked in git (see [Odin bindings](#odin-bindings)).

`cook/shaders` (`shaders.generate`) drives builds and editor hot-reload; `mirai shaders`
(`tools/mirai/shaders.odin`) is its CLI.

## Shader toolchain

- `mirai setup slang [--archive <file>]` installs pinned `SLANG_VERSION` (SHA-256 verified) into
  `.deps/slang/`. `MIRAI_SLANGC` / `MIRAI_SLANG` override it (env-pinned compilers are never
  overwritten); `mirai doctor` reports the active version.
- Requires precompiled `spirv-val` and `spirv-cross` (Vulkan SDK; macOS:
  `brew install --force-bottle spirv-tools spirv-cross`), searched in `.deps/` then `PATH`.
- `mirai shaders --project <path>` includes active plugin `shaders/` (`build.shader_sources`) and
  compiles Surface programs for project asset uses (`build.shaders_uses`).
- **Compiler workers:** Spawns `mirai shaders compiler <slangc>` processes (`runner_close`) that
  load the Slang shared library once and run sequential requests per stage (byte-identical to
  `slangc`, atomic `.slang-module` writes, crash-isolated).

```sh
mirai setup slang
mirai shaders --project demo
mirai shaders --backends all
mirai shaders check templates/empty/shaders/pulse.slang --project demo
```

## Compilation

- **Targets & flags:** Column-major, `sm_6_5`, SPIR-V 1.5 (Vulkan 1.2), Slang `-O0` +
  `SLANG_OPTIMIZATION` (`spirv-opt` without inliner/unrolling/first-redundancy, `--strip-debug`),
  `-fvk-use-scalar-layout` (flat Odin/Metal ABI; validated by `spirv-val --scalar-block-layout`).
- **No SPIR-V inlining:** Functions stay functions so drivers/Metal inline (avoids 2–8x size bloat
  and ~6x slower Slang). Only program probes (`PROBE_OPTIMIZATION`) inline to test constant
  folding/reads.
- **Metal:** Validated SPIR-V (names stripped to avoid MSL keyword collisions) -> SPIRV-Cross MSL
  2.4 (`--msl-decoration-binding`, set 1 arg buffer; `OpImageTexelPointer` stages emit MSL 3.1).
- **Slang modules:** `shaders/include/` / `engine/render/shaders/` files starting with
  `module <name>;` (`base`, `texture_table`, `brdf`, `air`, `mirai_dual`, `mirai_dual_ops`)
  precompile into cached `<digest>.slang-module` files before reflection/stages. Exports must be
  `public`; `#ifdef`-configured code stays in includes (`common.slang`, `scene.slang`). Never
  `import glsl` inside a module (alters generated instructions).
- **Shared ABI & constants:**
  - `SHARED_STRUCTS` (`cook/shaders/layouts.odin`): every variant must match layout;
    `render/shaders_gen.odin` emits `#assert` for `size_of` and every `offset_of`.
  - `include/material_schema.slang` (from `mirai:asset`) and `include/shared_constants.slang` (from
    `render/abi`, `asset`, `rhi`) are generated — no `.slang` file may redefine them.
  - Plugin/project constants: `//! mirai constant <NAME> <int|uint|float> <file.odin>` generates
    `include/constants/plugins/<name>.slang` (or `project`).
- **Half precision (`mhalf`, `include/base.slang`):** colors, directions and BRDF terms a stage
  holds in registers (the color, direction and term fields of `Shading`) are `mhalf`/`mhalfN`,
  `half` unless `MIRAI_HALF_PRECISION` is 0; depth, positions, world-space math, alphas a lobe
  squares, light intensities and sums stay `float`. Assign with an explicit `mhalfN(...)` (Slang
  warns on implicit narrowing). A half is computed only: no 16-bit buffers, textures, stage
  inputs/outputs or bit casts (`f32tof16`/`asuint16`; `halves.slang` packs bits without them). Each
  compiled stage with `Float16` is widened (`rhi.spirv_widen_half`) and the result re-validated, so
  a stage whose halves do not widen fails the generation by name.
- **Local memory:** Dynamic-indexed local arrays inflate driver `outside_bytes` across all threads;
  share non-nested scratch via `static` arrays or read from buffers.
- **Light a stage never takes:** `MIRAI_NO_SUN_LIGHT` drops the sun of `direct_lighting`,
  `MIRAI_LAMBERT_LIGHTING` the surface lobes; `media.slang` sets the first and
  `MIRAI_MEDIUM_LIGHTING` (phase function alone), so include it before `lighting.slang`.
- **Constants vs variants:**
  - `//! constant <name> <DEFINE>` (`native.slang`): specialization boolean (`pipeline_of`, zero
    extra shader compiles; bound resources need stand-ins when off). Mandatory sets build at
    startup; `optional` sets (`unlayered`, `color`) build on first use. `cost` (cull, raster,
    shadow clusters, translucent) adds the per-mesh count of `profile.cost`; off, the stages bind
    `Cost_State.stand_in` (`cost_bind`).
  - `//! variant <name> <DEFINE>...`: separate compilation only when device interface changes
    (`hw`, `clip`, `plain`/`layers`/`values`/`impostor`, `batches`, `sharpen`). Non-`hw` bases of
    `hw` stages and `//! software rays` skip Metal codegen (reflection-only cache).
  - **Deferred (dev):** a project generation for development (`build.shaders_deferred`) runs no
    compiler for software-ray stages where the last runs of the project (`pipelines.keys`) traced
    by hardware alone (always on Metal), unless the stage cache or prior output has them. An
    engine stage keeps the engine's entry without code, others leave the manifest, which names
    the kind (`deferred`). A software tracer asks for them (`render.renderer_stages_lack`; traced
    by hardware meanwhile or, on a device without, no scene drawn), and the editor compiles them
    from then on. Game builds, `--whole`, `--backends all` and the engine generation compile all.

## Backends of a generation

Default builds `HOST_BACKEND` only; `--backends all` verifies cross-backend compilation;
`mirai check <pkg> -target:<sys>` requests that target's backend. Uncompiled branches `#panic`
asking for `mirai shaders --backends all`.

## Programs

Declare `//! mirai surface|postprocess|vfx|ui|sky Name` and `//! parameter field {json}` (`group`
sets Details card); parameters pack into a fixed reflected block.

| Domain | Contract & key helpers |
| --- | --- |
| Surface | `mirai_material.slang`: `evaluate(Mirai_Surface_Context, Parameters)`, optional `//! vertex [reach <m>\|<param>]` + `vertex(...)` ([vertex functions](materials.md#vertex-functions)). Helpers: `mirai_surface_standard`, `mirai_surface_mix`, `mirai_noise`, `mirai_sample_triplanar`, `mirai_height_blend`, `origin.slang`, duals (`mirai_uv0`/`uv1`/`world_position`/`vertex_normal` carry gradients through transforms), `mirai_sample_texture_projected`, `mirai_ground_color`. `surface_probe` computes `abi.Program_Reads` (only `frame.time` marks `MATERIAL_PROGRAM_CHANGING`; failed probe assumes all reads). `ctx.particle_*` populated on sprites/blended mesh particles (`ctx.vertex_color` stays mesh's). |
| Vfx | `mirai_vfx.slang`: `Attributes` (`<= ATTRIBUTE_BYTES`), `initialize`, `update`, `render`, optional `//! moves`, `//! births`, `//! resource <name> surface\|channel\|grid\|bones\|transform`, `//! stage <name> over particles\|<res> [iterations N]`. `mirai_vfx_trace` hits opaque outside `render`. |
| PostProcess | `Mirai_PostProcess_Context`, `mirai_scene_color`/`depth`/`normal`, `mirai_outline`. Builtins: `Blur`, `ColorGrade`. |
| UI | `evaluate(Mirai_Ui_Context, Parameters)` -> straight-alpha display color; up to 4 floats (16 B, no catalog defaults). Builtins: `shaders/materials/ui_*.slang`. |
| Sky | `evaluate(Mirai_Sky_Context, Parameters)` -> sky color baked into equirect ([sky programs](gi.md#sky-and-sun)). `sky_probe` sets `abi.Program.sun` when reading sun. |

## Programs and stages

- **Domain includes:** Generated per-domain stubs/headers (`surface/<Name>/surface_programs.slang`,
  `postprocess_programs.slang`, `vfx_programs.slang`, `ui_programs.slang`,
  `sky/<Name>/sky_programs.slang`). `alpha_probe` flags `coverage`: the program cuts its
  [masked materials](materials.md#alpha), and alone keeps the use `mask`.
- **Dual overloads:** Engine stages import `mirai_dual` only; `PROGRAM_LIBRARY` imports
  `mirai_dual_ops` only in program headers/probes (avoids Slang overload overhead on engine stages).
- **Stage expansion:** `//! per surface program <uses>` (`opaque`, `mask`, `blend`, `glass`,
  `overlay`, `mesh`, `particle_sprite`, `preview`, `impostor`, `decal`; `glass` is what the glass
  layers draw, transmissive and blended, with `glass_layer`/`glass_filter` of its own, `blend`
  additive), `//! per vertex program [only]`, and `//! per sky program`. `Options.unlayered` skips
  `layers` variants when no project material/program uses layers. Editing one program recompiles
  only its domain stages.
- **Program uses (`build.program_uses`):** Inferred from project materials, overlays, plugin
  `program_uses` (`mesh` only for an asset that depends on a `.mesh` or has a row that renders as
  `Mesh`), `//! use <uses>`, and editor `preview`. Missing runtime use falls back to plain
  stage and reports `Stats.problem` with the `//! use` directive to add.

## Inputs and outputs

- `--project <path>` adds `<path>/shaders` and plugin `shaders/` under
  `include/programs/plugins/<name>/` and writes `<project>/.mirai/shaders` (no Odin tables).
  `--output <path> --no-odin` writes loadable `catalog.json` + manifest (`shader_assets_load`).
- Engine generation compiles `rhi.TEST_SHADERS`, writes `@(rodata)` `render/shaders_gen.odin` and
  `rhi/shaders_gen_test.odin`, and MDC4-packs `shaders/build/shaders.{spv,metal}.lz` (generation
  stamp and embedded cache key include `asset.STREAM_VERSION`). Code-only edits keep
  `render/shaders_gen.odin` unchanged. `renderer_reload_shaders` swaps live.

### Texture cook shaders

Engine generation builds `shaders/cook` into `shaders/build/cook` (shipped with installed engine).
`cook/textures.Gpu_Context` encodes all mips/layers in one immediate transaction (positive lambda
runs activity-guided GPU palette RDO; BC7 preserves exact alpha extrema and cutoff side).

## Cache and fingerprints

- **Stage cache (`cache.odin`):** compiled stages live in the machine store's `cache-shaders`
  namespace (`STAGES_CACHE`, `cook/cache.entry_put`; `Options.store_root`, default the machine
  store): one object per digest with its entry and the code of each backend, MDC4-compressed and
  shared by every checkout and project of the machine. Code is hash-verified on read; hits set
  their refs again in one commit at the end, and the machine sweep forgets entries unread for
  14 days ([store caches](../../mirai-store/references/store.md#caches)).
- **Shared cache folder:** `<main checkout>/.mirai/cache/shaders` keeps reflection, embedded
  packs, flight locks, `peaks.txt` and the ledger (atomic writes, 30-day pruning). Project stamps
  store project-relative paths and content hashes of published outputs + tools (survives moves
  and coarse timestamps). Adding Metal after Vulkan translates the cached, validated SPIR-V and
  reuses its reflection. Reflection-only entries never supply executable code.
- **Declaration-level fingerprint (`declarations.odin`):** Hashes tools, flags, ABI,
  `GENERATOR_CONTRACT`, own source, and reachable transitive declarations only (`__LINE__`/
  `__COUNTER__`/raw strings/binary modules hash full file).
- **Visibility stages:** `//! specialize` inlines the per-Surface call tree before constant
  propagation. This drops work for unused inputs and lobes. Scope it to these stages because
  duplicating a large ray traversal increases both compiler time and driver work.
  All opaque Surface programs run in independent compute bins with triangle gradients.
- **Per-stage `extensions.slang`:** Defines only macros referenced by that stage's dependencies
  (`common.slang` names none; `depth.slang`/`pixel.slang`/`probe_light.slang` are opt-in).
- **Refused & metadata edits:** Failing project/plugin programs cache `<fp>.refused.txt` and fail
  alone ([failures](#failures-of-a-project)). The compiler cache ignores `//! parameter` and
  `//! use` comments, keeping their newlines. Editing a use republishes the catalog and compiles
  only newly requested stages missing from the cache.
- **Memory admission:** `peaks.txt` tracks per-compile peak RAM; jobs admit largest-first
  (`//! specialize` stages first where no peak tells them apart) against
  free RAM minus `MEMORY_RESERVE` and cross-process `compiling` charges (`BACKFILL_WINDOW`).
- **One compile per digest:** a miss takes `flights/<digest>.lock` (`stage_flight`) before
  compiling; a thread or process that waited reads the entry the holder committed instead of
  compiling it again.
- **Reused tool facts:** the Slang version (`slang-version.txt`, keyed on its files' size and
  time), the frame reflection (`<digest>.frame.json`) and refused program probes (taken with
  conservative reads) are cached, so a no-op generation runs no compiler.
- **Workers:** the default stays one per logical processor; 8 of 16 measured slower.
- **Stage sizes:** `mirai shaders` lists the largest compiled stages by instructions after
  inlining every call from the entry point and their `RayQuery` loops (`spirv_size`), and warns
  above `STAGE_INSTRUCTIONS_BUDGET` or `STAGE_RAY_QUERIES_BUDGET` (reused stages are not parsed).

## Early stages and cancellation

- `Options.first` (`thumbnail.frag`) publishes early to `Options.first_output`.
- `Options.idle` (`abi.TOOL_STAGES`) compiles last; `Options.publish_active` publishes active
  stages first so `mirai edit`/`mirai play` launch while idle stages finish. `cancel(&progress)`
  kills workers without publishing (`Result.cancelled`).

## Generation without changes

Matching `generation.json` skips all compilers (`Result.current`, prints `up to date`).

## Publication

Atomic staged directory swap with rollback on failure. Executables embed `SHADERS_INTERFACE`;
interface-preserving edits hot-reload via `mirai shaders`/`mirai build editor`, while interface
changes return `Stale` and require rebuilding `render` and restarting the editor.

## Failures of a project

A generation of the engine (`odin`) publishes every stage or none. One of a project fails per unit:
a refused program, or a stage that does not compile (also through a broken include it takes), is
listed in `manifest.json` `failed` (`abi.Shader_Failure`) and `Result.failed`, and its siblings
publish. The failed stage keeps the code the previous output had when `Shader_Entry.abi` (engine
interface, shared structs, frame layout, its constants and its program's parameters) is unchanged
(`kept`); an engine stage otherwise runs as the engine builds it; any other is left out. No stamp
is written, so the next generation reports it again.

- `mirai shaders`, `mirai build editor|game`, `mirai test` exit non-zero on any failure; a game
  never ships with one.
- The renderer names the failures (`Shader_Assets.failed`) and stages passes ask for that the
  shaders lack (`renderer_shaders_missing`) in `Stats.problem`; the host logs them and reports
  `shaders.failed` (`host.app_shaders_problem`); the editor toolbar shows **Shaders failed**.
- A headless editor started with such shaders (`render check`, `bench`, `capture`, `play test`,
  `session start`) exits `EDITOR_SHADERS` before its API opens, or after the frame that found a
  missing stage; shaders its own session published later only show.

## Diagnostics

`slang_diagnostics` maps Slang diagnostics back to original source paths (`Result.diagnostics`).

## Check of a program

`program_check` (`check.odin`) validates any domain without publishing (`mirai shaders check`,
`material.program.{check,create,edit}`):

- Compiles at `-O0` in a temporary folder. Surface checks run the visibility compute stage
  and raster and ray wrappers. Vfx checks run plugin `//! per vfx program` stages. Undefined
  identifiers receive a suggested fix.
- Graph rules (`mirai.<rule>` on [derived graph](materials.md#derived-graph)): errors on bad
  headers/entries, own textures, GLSL API, unpacked parameters (proposes `fix`), UI > 4 floats, Vfx
  `Attributes` overflow, and derivatives/`.Sample` in Surface/Vfx; warns on manual sRGB (except UI)
  and Surface range/normal/loop issues.

## Project generation

- `mirai build editor|game`, `mirai edit`, `mirai play` generate `<project>/.mirai/shaders`.
  Program names are globally unique (`pbr` reserved; engine ships no Surface programs — see
  `templates/empty/shaders/pulse.slang`, `plugins/terrain/shaders/terrain_slope.slang`,
  `render/testdata/`).
- Plugin/project `shaders/` also supply extension stages (`name.{comp,vert,frag}.slang`) and
  [hooks/constants](views.md#extension-hooks-and-constants).

### Odin bindings

`cook/shaders/odin_gen.odin` (`bindings_generate`) writes tracked `BINDINGS_FILE` beside Odin
code (`game/shaders`, `<plugin>/runtime/shaders`, imported as `"shaders"`) before Odin compiles and
in `mirai shaders --project` (without `--project`, updates all engine plugins with shaders). Only
rewrites on change so stage body edits never recompile Odin. Never hand-edit or hand-mirror.

- Emits `<Program>_Parameters`, `<PROGRAM>_DEFAULTS`, `<PROGRAM>_<PARAM>`, typed setters
  (`<program>_set_<param>`, plus `<program>_set` when non-texture params fit
  `MATERIAL_VALUES_CAPACITY`), `//! mirai frame` (`frame_write_<name>`), `//! mirai shared`, and
  per-stage `<stem>_params`, `SLOT_<STEM>_<BINDING>`, `<stem>_upload_<binding>`,
  `<stem>_constants_<binding>` with scalar offsets, `pad_<offset>`, and `#assert` layout checks.
- Cached via `.mirai/shader-cache/bindings/<owner>.digest` under `bindings.lock` (runs in parallel
  with full shader generation). The stamp holds the digest of its files, a reach digest of only
  the declarations its stages and `//! mirai frame|shared` sources reach (`reach_hash`, as stage
  fingerprints) and that of its output: an edit that reaches nothing bound skips reflection.
- `mirai shaders` without `--project` writes every engine plugin with `shaders/` and `runtime/`
  in one `bindings_generate` call over the union of their sources and dependencies.

### Publication from the editor

`editor/material_programs.odin`: edits via `material.program.{create,edit}`, undo, or revert write
to disk and trigger background generation (`thumbnail__<Program>.frag` publishes early; program-only
edits call `program_stages_publish`; idle stages compile last; newer edits cancel in-flight jobs).
`mirai shaders --project P` delegates to an open editor (`--whole` forces offline and compiles
deferred stages). Engine source
edits report `Stale` and require rebuilding the editor.

### Loading in `host`

`host/shaders.odin`: `app_create` loads `<project>/.mirai/shaders` (or `<folder>/shaders` in
shipped builds; fallback embedded). Polls `manifest.json` every `SHADERS_POLL_FRAMES`;
`app_shaders_reload`/`load` dedupe tickets, compile changed pipelines off-thread, and swap via
`app_shaders_poll` (keeping temporal history/probes on preview/idle updates and probes unless
`Ddgi_*` changed). `Stale` ignores with warning; `Failed` keeps resident pipelines; missing
material program marks `Unsupported` and draws PBR.
