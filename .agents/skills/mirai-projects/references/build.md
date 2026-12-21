# Project build: `cook/build`

Generates worlds, compiles project libraries and executables, compiles project shaders, cooks
assets, and assembles shipped games. See [engine binaries](projects.md#engine-binaries) and
[packages](projects.md#which-packages-go-in).

## Targets

`world_write_files(&p)` writes changed generated packages to `.mirai/gen/`. Game, editor and
test worlds share [storage hook discovery](../../mirai-core/references/generator.md#storage-hooks).
The declaring package supplies the procedures by name.

- **`Editor`:** Exports `mirai_project_info` over `gen/editor_world` as `-build-mode:dll`
  (`.mirai/editor<ext>`), linking engine `decl/` and
  [plugin libraries](projects.md#plugin-libraries). Loaded by `mirai-editor` and `mirai-player`
  (`mirai play`, `player.start`). `Size`/`Speed`/`Aggressive` compile as one LLVM module
  (cross-package `#force_inline`); `Minimal`/`None` use `-use-separate-modules`
  (`library_optimization_append`). In dev it compiles at `-o:none`: it is tables and glue whose
  hot loops are in the engine and plugin libraries, which stay at `-o:minimal`.
- **`Game`:** Standalone `main` calling `host.player_run` over `gen/shipped_world` (no
  `development` plugins), compiling engine + plugins + game from source (`-o:speed` with
  `--release`, else `-o:minimal`) into `.mirai/game` or `--out`. `Desc.server` builds the
  [dedicated server](#dedicated-server) (`.mirai/server`).

- **`Program` action (of `Editor`):** a `package main` of the project (`tools/content`) built as
  a test executable is (`test_build_plan` with `tests=false`, probe flags, fingerprint) into
  `.mirai/build/programs`; `mirai content` runs it in the project root with
  `program_environment`. `Check` with `package_folder` checks that package alone
  (`mirai check <project>` does it for the content tool).

## Flags and environment

- On Linux, `platform_flags` selects `DT_RPATH` for engine programs and libraries. This lets
  `mirai-player` and `mirai-author` find engine libraries needed by a project or plugin in
  `$ORIGIN` beside the executable. A default `DT_RUNPATH` on the project library would hide
  that search path. Shipped games keep the default. Tests and standalone tools outside the
  engine folder run with `program_environment`.
- All targets/checks/tests apply manifest `defines` (engine libs take only `#config` ones),
  `platform_flags`, `MIRAI_ODIN_FLAGS`, `Desc.flags`, and `platform_environment`. SDL3 resolves from
  `.deps/linux-amd64/sdl3` (Linux), `.deps/macos-arm64/sdl3` or Homebrew (macOS), or compiler
  `vendor/sdl3` (Windows).
- **Compiler memory cap (`compiler_memory`):** Half of RAM by default; `MIRAI_COMPILER_MEMORY`
  sets GiB (`0` = uncapped; unsupported on macOS, reported by `mirai doctor`). LLVM OOM fails with
  `Out_Of_Memory`; hard OOM (`0xC0000005` on Windows) reports exit code and cap hint.
- **Tools:** Compiler from `Desc.compiler`, `MIRAI_ODIN`, `deps_folder(root)`, or `PATH`. Slang and
  SPIR-V tools come from `deps_folder(root)` (`mirai setup slang`).
- **`mirai build editor --no-import`:** Compiles the engine and project libraries as needed.
  Skips asset checks, project shaders and the editor API check.

## Dependencies and worktrees

`cook/workspace` resolves shared paths via `project.shared_root(root)` (main checkout of a
worktree):

- `deps_folder(root)`: `<root>/.deps`, else main checkout's `.deps`.
- `cache_folder(root, name)`: `<main>/.mirai/cache/<name>` (FreeType keyed by `<library>.key`,
  shader reflection, locks). New worktrees copy nothing.

### Machine caches

Engine, plugin and project libraries and compiled shader stages live in the machine store
(`cook/cache.entry_put`, `cook/build/machine_cache.odin`; `Desc.store_root`,
`Engine_Desc.store_root`, `shaders.Options.store_root`, default `store.default_root`). An entry is
one object under `cache-engine`, `cache-plugins`, `cache-targets` or `cache-stages` holding its
files back to back, names and sizes in the object's meta, MDC3-compressed and deduplicated by
chunk. A hit decodes the library into a temporary file beside its destination and renames it into
place: a library always loads from a file of its own, never a link to or clone of the store.
Retired cache folders (`engine-libraries`, `plugins`, `targets`, `shaders/stages`) are removed
when an engine build sees them. The one collection is the machine sweep
([store caches](../../mirai-store/references/store.md#caches)): a build closing its store sweeps it
with Kai's live set (`cook/kai.sweep`) at most once a day (the `swept` file in the store's machine
root); `MIRAI_CACHE_SWEEP=0` leaves it to `mirai kai workspace prune`.

### Turns between processes

OS-released locks live in `<main>/.mirai/cache/locks/` (`<lock>.owner` shown by `mirai locks`).

- **Build locks:** Each folder a build writes has its own `.mirai/build-turn.lock`. Its owner
  file records the PID and its modification time is the heartbeat. The OS releases the lock
  when an owner exits. An expired heartbeat on a live lock fails the waiting build for that
  folder. Build jobs in other projects keep going. The engine folder is locked while preparing
  shared files or building engine binaries. A shared activity lock lets measurements detect
  concurrent builds. Commands check currency unlocked (`engine_current`, `shaders_current`,
  `target_state`) and print "unchanged" without waiting when current.
- **Import turn (`import.lock`):** The import program takes it across checkouts and prints the
  holder's PID, project and elapsed time when it waits.
- **Measurement turn (`measure.lock`):** Exclusive across checkouts (`mirai measure`, benchmark
  `mirai test` with `BENCH` define, `bench compare`/`flight`, `render check` without `--quality`,
  `profile.capture` with `advance`). Non-GPU builds/tests run at `subprocess.Priority.Low` without
  waiting; non-user GPU work waits (`workspace.measured`). `workspace.gpu_load` reports concurrent
  load. `MIRAI_MEASURE` propagates membership to child processes and `mirai rpc`.
- **GPU turns (`gpu-<n>.lock`, max `workspace.GPU_TURNS`, under `gpu.lock`):** Admits one process
  no person runs at a time (`GPU_AGENTS`; a measurement's own editors run together), beside
  persons' turns whose VRAM charges fit the card (`gpu/card`, per-project peaks in `gpu/peaks/`)
  minus desktop headroom (`gpu_admits`; first turn always admitted). Waiters queue first come,
  first served by a ticket lock each in `gpu-queue/`; a ticket or a turn whose process ended is
  skipped, and the wait names the holders, for how long, and the waiters before it. Dedicated GPU
  outranks integrated; mismatched non-`MIRAI_GPU` sessions close with reason. Editors inherit
  turns via `--gpu-turn` (`lock_hand_over`) and auto-close after `api.SESSION_IDLE`. User windowed
  `edit`/`play` never waits. Measurements take GPU turns *before* `measure.lock` (`measure_try`
  marks own turn idle) so deadlocks cannot occur; `bench compare` takes the turns of both editors
  in one admission (`gpu_acquire` with two charges), holding none while it waits. A turn of a
  measurement that already holds one does not queue.
- `bin/mirai` self-refresh serializes via `bin/.refresh.lock`.

### Implicit Vulkan layers

`mirai test` and `--headless` runs point `VK_IMPLICIT_LAYER_PATH` to an empty cache folder to block
broken overlays (Epic/Steam/OBS). Set `MIRAI_KEEP_LAYERS=1` to keep them.

## Jobs

```odin
import "mirai:cook/build"

job := build.job_start({project=&p, target=.Editor})
for !build.job_poll(job) { /* next frame */ }
res := &job.result
defer build.job_destroy(job)
```

- `Desc`, `Result`, `Status`, `Failure`: `cook/build/build.odin`. `job_destroy` cancels active work
  and frees `Result`. `target_state` checks staleness without writing.
- `job_cancel` kills the compiler trees, leaving prior output intact.
- `Result.diagnostics` holds `-json-errors` + generator warnings; `Result.text` holds unstructured
  output (linker). Compile or `Engine_Time_Code` failures never publish; `Game` `Copy_Failed`/
  `Cook_Failed` leave the executable published and re-run on next job.

## Outputs

Compiles to `.mirai/build/<target>-<moment>-<pid>.*` and atomically renames into place (Windows
renames busy files to `.old` for later cleanup; `-debug` `.pdb` stays until next build). Each job
cleans its own temp files; only a successful compile sweeps other jobs' files older than
`STALE_AFTER`.

## Fingerprint

`<target>.sources.json` and `<target>.stamp` (`cook/build/compiler.odin`) hash the compiler's
identity, flags except `-thread-count:N`, engine-relative paths, and CR-stripped contents of
`.odin` (excluding `*_test.odin` except for test executables) and `#load` files.

- **Compiler identity** (`cook/build/compiler_identity.odin`): the content of the compiler, of the
  shared libraries beside it and in its `libs/`, and on macOS of the libraries outside the system
  that its Mach-O header loads (the LLVM it links). `<root>/.mirai/build/compiler.identity` keeps
  it while the size, mtime and inode of those files match. A rebuilt compiler of another date and
  the same bytes keeps every stamp.
- Engine libraries, plugin libraries and targets compile with `-path-prefix-map:<folder>=.` for the
  engine root and the project, so binaries, locations and debug info name sources relative to
  them and never the checkout's path. Test executables keep absolute paths for `#directory`.

- If a source mutates after compile start, no stamp is saved.
- Each game, server or `--out` folder keeps its own `.mirai/cache/game.stamp` (source fingerprint,
  executable name, size and modification time) and `.mirai/cache/game.cook` (per-asset keys).
  The project's last compile record locates a candidate for copying. The build checks that
  candidate's own stamp before copying it and stamps the destination after publishing.
- The plugin cache includes the project's game, editor and plugin libraries. A checkout
  rebuilds declarations from its own sources before taking a matching local binary. It keys on
  compiler, flags, sources, referenced declarations and linked libraries. A build with debug
  info on platforms other than Windows keeps its libraries within the project. A relinked
  library is stored only when it is the project's: a folder that took the previous one from the
  cache has no objects to link.
- **Project library cache** (`cook/build/target_cache.odin`): every stamped build of the `Editor`
  library, compiled or relinked, stores it with its objects and source list as the entry
  `<target>-<key>-<fingerprint>` of `cache-targets`.
  The key hashes compiler, flags and the names of the linked
  plugin libraries. The entry lists the sources its compile read as `<project>/...`, `<root>/...`
  or relative to `.deps`, the compiler folder or `ODIN_ROOT`. A folder whose own files under
  those names give the entry's fingerprint copies the library before any relink, with its own
  source list and stamp (`Result.restored`, "copied from the cache"). A matching local
  link record keeps its objects. Otherwise the build restores the cached objects in a fresh
  project-local folder and rebases the linker command to that folder, project and engine.
  - Location independence: the generated world names sources relative to the project or the
    engine, so a project has one fingerprint in every folder and a `build_state_copy` of a built
    project is unchanged.
  - Integrity: the build checks the library size and hashes the library, source list and linker
    archive. A damaged entry is removed and the target builds.
  - Not cached: `Game`, builds with `-debug`, and builds that read a source outside those
    folders. Test executables compile and run in every folder. Entries never leave the machine.
- An editor relink keeps the full fingerprint for currency. For object reuse it follows the
  declarations of the engine, its plugins and the project that the generated editor and World
  name, including dependencies (`World_Declarations`; the engine's only while its
  `engine.declared` index stands). An unused constant in an existing file, or a new procedure of
  the engine, can change without recompiling the editor. A new
  file, altered imports, unresolved names or an incomplete index keep conservative checks.
- `build_state_copy` in `cook/build/copy.odin` clones or copies build products into a fresh
  project, rebasing source lists, stamps and linker records. The target owns its objects.
  Shader outputs travel with `shader-cache/generation.json` and `shader-cache/bindings/*.digest`.
  A build checks generated Odin bindings against the files in the destination checkout.
- One build parses each package once: `Parsed` (passed to `sources_read`) carries the ASTs from
  the generator to the hashes and declarations of the plugin libraries in `job_start`, from
  `declare` to `engine_reach` in an engine build, and from `target_state` to `asset_paths_check`.
  Nothing mutates a parsed file. `target_state` hashes what the last build read before it parses:
  an edit is stale without parsing. `engine_sources` hands the texts it read to `fingerprint`.
- **Stat rows instead of reads:** `fingerprint` takes the hash of a listed source from
  `<root>/.mirai/build/sources.index` (engine root and project each keep one;
  `cook/build/source_hashes.odin`, a `kai.Stat_Index`) while its size, mtime and inode match, and
  reads only the others. A plugin build or currency check opens both indexes and identifies
  the compiler once for all its libraries. Only a build writes the collected rows.
  The world generator keeps its last output in
  `<project>/.mirai/build/world.cache` (`cook/build/world_cache.odin`), keyed by the running
  program's file, the manifests and the listing of every folder it walks (each non-test `.odin`
  by name, size, mtime and inode); an unchanged key skips the parse, and a changed one sets
  `Generated.reparsed` (`World generated from the sources: <reason>.` in `mirai build` and `mirai
  generate`). Each plugin library keeps what its sources name and load in `<id>.names` beside its
  stamp, keyed the same way. Rows and generations whose files were written within
  `kai.SETTLED_NANOSECONDS` are not kept. `target_state` reads caches without changing them.
  The build command requests `update_cache` so the first build after the sources settle can
  refill these caches, including the world schema, even when the target is current.
- `Game` with a new `--out` and matching fingerprint copies the executable without recompiling.

## Project shaders

Compiles `<project>/shaders/` + active plugin `shaders/` into `project.shader_generation(root)`
([rendering](../../mirai-rendering/references/shaders.md#project-generation)).

```odin
job := build.shaders_start(&p)
for !build.shaders_poll(job) { /* next frame */ }
res := &job.result
build.shaders_destroy(job) // waits if still running
```

- `first` stages build early (`shaders_first(job)`); `shaders_cancel` kills compilers (`Cancelled`).
- Transactional: failure/cancel preserves prior generation; `None` deletes any old generation.
- Missing Slang/SPIR-V tools or `engine_root` fail with install guidance. `mirai build editor`
  exits 1 on shader failure; `edit`/`play` report and continue.
- The editor and CLI share the `shaders_current` check in `shaders_start`. A current generation
  returns a completed `Up_To_Date` job without a worker. Explicit `first` or `idle` stages still
  need their own outputs. A stale generation runs while libraries compile. Build failure cancels it.

## Shipped game

On each supported desktop, `mirai build game P --target all` cooks assets once. It writes a folder
per platform under `P/.mirai/ship` or `--out`. Select `linux_x86_64`, `windows_x86_64` or
`darwin_arm64` instead of `all` for one platform. A single target writes directly to `--out`.
Omit the flag for a native build in the usual directory.

Use comma-separated target names to select two. The installed engine verifies Zig and each
selected runtime against SHA-256 on first use. The pinned linker and content-addressed
runtimes live in the user's `Mirai/Game tools` folder. The editor's status call only checks
what is missing. Local archives beside the package also pass through checksum verification.
A checkout fetches pinned uv, Zig and SDL3 automatically on the first portable build, then
shares target libraries across worktrees in `.mirai/cache/game-deps`. Preparing a kit removes
superseded kits unused for 30 days under the preparation lock. Installed engines and
checkouts reuse the same verified Zig download. Test on each OS before distribution.
An installed engine uses the packaged commit. A checkout uses HEAD plus local source changes.
A checkout without a Git HEAD can build locally without a publish receipt. Input read failures
stop the build.
Release checks list game inputs and reuse the last Kai snapshot's file addresses when their
path, size, time and file identity still match. A complete match reuses the game digest keyed
by the tree, stat index and selected entries. This excludes unrelated files such as editor code.
`.mirai/cache/game-sources.index` keeps local rows for uncovered or stale entries. Without Kai
it covers the entire selection. Both paths use the same chunked object addresses. Recent files
are read again until settled. Publishing verifies every shipped byte and reads game inputs
from disk once without trusting cached timestamps. A Kai workspace must match its commit.
The final workspace check reuses those fresh game addresses and reads the other tracked files.
Game builds include the launcher artwork as `.mirai/cache/art.png` when available. The
128x128 cover is at most 64 KiB and participates in the build receipt. The project thumbnail
takes priority over the saved start scene and the icon. Servers omit the image.
Portable linking covers the engine runtime. For extra native libraries or frameworks, build
on the target OS without `--target` and pass its output to `release publish --shipped`.
The macOS binary has an ad hoc signature. Apple notarization is separate.

`Game` output (`Desc.output` or `.mirai/game`) receives: executable, `project.mirai`, `icon`,
merged `settings.mirai`, cooked `assets/` (project + `assets/plugins/<name>/`), compiled `shaders/`
(no Slang sources), SDL3 if needed, `.mirai/cache` scene capacities and pipeline keys, and
`render_features`.
Replaces `assets/` cleanly (no raw sources); skips code, `cook.mirai`, and `plugin.mirai`.
`mirai play` copies nothing.

- `shaders/` holds the catalog, a one-line manifest and the code of every kept stage as one MDC3
  `stages.lz` (`abi.SHADER_PACK`, Ultra, the format of the embedded engine pack), never a file per
  stage. It leaves out the code of `abi.TOOL_STAGES` (the manifest keeps their entries without
  code) and their program stages; the renderer never starts with Previews or Debug in a player.
- `render_features` lists what every material of the project draws of Glass and Decals, with the
  values scenes give it (`program_uses`, `abi.material_features`); the player starts without the
  others and makes them in the frame that first needs one (a material made at run time). `Decal`
  entities of the `decals` plugin draw no decal material and are not counted: a game whose only
  decals are those makes the decal pipelines in the first frame that shows one. At launch the
  [player](../../mirai-core/references/host.md#the-player) draws under the loading screen until
  the runtime providers' requests are in place, including glass for generated water surfaces.
- A game without `.mirai/shaders/manifest.json` runs the shaders embedded in its executable, and
  still leaves the pipelines of Previews and Debug for later (`Renderer_Desc.later`).
- `.mirai/cache/game.stamp` and `game.cook` are the builder's receipts. A shipped player
  reads the bundled scene capacities and pipeline keys and writes new ones to the player's data
  folder so installed files keep their signed hashes. The game never reads the receipts and they
  name nothing outside the folder. Keep the entire output for Kai. The builder also writes
  `.mirai/cache/game.inputs` with the target, mode, engine version, project fingerprint and package
  digest. Publishing rejects missing receipts and changed files.

## Dedicated server

`mirai build server` ships the `Game` executable (reused by fingerprint) for `--dedicated`
([player](../../mirai-core/references/host.md#arguments)), omitting icon, `shaders/`, and
`presentation` asset kinds (textures, sounds, UI, fonts, prompts), while keeping `settings.mirai`
and SDL3.

```sh
./mirai build game demo --release --out bin/demo-ship
./mirai build server demo --out bin/demo-server
```

## Imported sources

Imported assets are native files of the project's `assets/` and the programs of their materials
are files of its `shaders/` ([into a
project](../../mirai-imports/references/imports.md#into-a-project)): a build reads them as any other
asset and never imports. The machine store (`store.default_root` or `--store <dir>`, passed to
`Desc.store_root`, `mirai-import`, cook, editor and player) keeps the caches of built meshes and
textures.

- Asset path literals of `project:` code (`Generated.asset_refs`, extensions of `asset.KINDS` and
  the active plugins' `asset_kinds`) are checked once the target stands (`job_target_done`), and
  by `mirai generate` and project checks. Literal `scene.spawn` arguments must name a `.prefab`.
  `--no-import` builds, tests and `mirai content` skip the asset path check, so what makes an
  asset the code names builds first. `library_current` re-checks (`build.asset_paths_check`) so
  a current library does not hide a missing asset.
- A machine without the art sources builds and ships. Cooking writes resolved assets + `.index`
  as loose container files.

## Asset cooking

`cook_assets` (`cook/build/cook.odin`) writes reachable game assets (failure: `Cook_Failed` with
`Result.cook.error` + `detail`).

```json
{
  "roots": ["surfaces/metal/Chrome.mat", "characters/player/",
            "3b4cb4195321a2f7fe61aa57ece0c255"],
  "textures": "blocks",
  "retargets": [["characters/npc/npc.character", "characters/guard/guard.mesh"]]
}
```

- **Roots & plugins:** Every `.scene`, `.prefab`, `.records`, `.strings`, asset path literal and
  `base.Asset_Id{a,b}` literal of shipped code (`Asset_Ref.shipped`: not `editor/` or a
  `development` plugin; `Cook_Desc.code_roots`, `code_ids`; an id naming no asset is skipped),
  `cook.mirai` (`COOK_FILE`: `assets/` paths, trailing-`/` dirs, or asset
  IDs), and asset IDs in merged settings (including `UI_Settings.prompts`) are roots.
  Plugins mount at `plugins/<name>`. A plugin with a `Runtime` part also roots every file
  under its mount. Asset-only plugins follow the same reachability rules as project assets.
  Format paths cook the directory before the first `%` recursively. For example,
  `skins/hero_%s/body.tex` roots `skins/`. A missing prefix is a build error.
  Errors: `Root_Missing`, `Manifest_Invalid`, `Duplicate_Id`, `Resolve_Failed`.
- **Scope & transforms:** Transitive dependencies (`missing` reported; `mirai build game` excludes
  unreached `dropped` assets silently unless `--verbose` is passed); parallel worker cook
  (deterministic order; `Balanced` in dev `quick`, `Ultra` in release).
  - *Textures:* `"blocks"` (default) BCn-encodes RGBA8 (UI-only copied), cached by `content_hash`;
    `"keep"` copies raw.
  - *Animations:* Pre-compressed via `asset.animation_compress`. Each `.anim` a scene or prefab
    plays (`Animation` asset, library or `.character`) on a `Mesh_Renderer` of another skeleton
    gets its retarget beside it, `<anim>.<skeleton id>.anim` (`retargets_cook`,
    `asset.animation_retarget_cooked`), and so does each `retargets` pair of `cook.mirai` (an
    `.anim`/`.character` and a `.skeleton`/`.mesh`, both shipped as roots); pairs that fail are
    listed as `unretargeted`.
  - *Prefabs / Far / Collision:* Resolves stale prefab instances (`asset.Prefab_Resolver`), emits
    `<scene>.far.mesh` when `streaming` is active (`Cook_Desc.far`), and bakes `Auto` dynamic mesh
    convex pieces (`asset.mesh_pieces_put`, `Cook_Desc.collision_cache`).
  - *Compression & check:* Respects `build.compression` (`document_repack` `SHIP`, skips RDO if
    `"none"`), writes `.index` (`asset.REGISTRY_INDEX`), verifies ID/type/hash on readback, removes
    stale outputs, and skips unchanged files via `Cook_Desc.keys` (`COOK_KEYS_VERSION`). Keys cover
    each asset and its dependencies, including header versions, flags, IDs and owners.

## Exclusion guarantee

Before publishing `Game`, `engine_time_packages` inspects `-export-dependencies:json` for engine
`editor/`/`cook/`, `plugins/*/editor/`, project `editor/`/editor gen, and `development` plugins,
failing with `Engine_Time_Code` on any match. Because Odin parses `_test.odin` imports too,
runtime package tests must not import engine-time packages (GPU tests use `package_test_shaders`).

## Known limits

- Cooked assets ship as loose files with `.index` (not packed into a single archive).
- Assets only a path the code formats at run time names (`fmt.tprintf`) are not cooked unless
  `cook.mirai` roots them.
- First project shader build or Surface code edits recompile all material stages (metadata-only
  edits skip stages; PostProcess compiles one stage).
- `shaders_destroy` and editor exit wait for an active shader generation instead of cancelling.
- Removing all project shaders leaves old `shaders/` in an already-shipped output folder.
- Windows shipped games build as console executables.
