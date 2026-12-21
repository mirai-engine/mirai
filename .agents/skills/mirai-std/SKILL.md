---
name: mirai-std
description: Mirai standard library for games, with the packages `std/base`, `std/jobs`, `std/math`,
  `std/anim` (clips, poses, motion matching, inertialization, IK), `std/ai` (A*, tiled navmesh,
  avoidance, minds, considerations), `std/input`, `std/geom`, `std/spatial`, `std/subprocess`,
  `std/diff` (line diff of texts and three-way merge) and `std/x86` (x86-64 decoder). Use when
  changing, extending or consuming any of those packages; enemies and NPCs that decide are in
  `mirai-world`.
---

# Mirai standard library

## Map

- `std/base`: budgeted allocators, handles, fixed-capacity containers, hashing, identities, radix
  sort, listings of sources and profile zones —
  [allocators](references/base.md#allocators-allocodin),
  [containers](references/base.md#containers),
  [listings](references/base.md#listings-of-sources-foldersodin).
- `std/jobs`: work-stealing scheduler, `.Frame`/`.Background` classes, `parallel_for`, temp memory
  and single-threaded mode — [workers](references/jobs.md#workers),
  [classes](references/jobs.md#classes).
- `std/math` (`mirai_math`): TRS composition, Euler, cameras, shapes/queries, deterministic math,
  easing, RNG/noise, color/quantization and FFT —
  [transforms](references/math.md#transform-and-trs-composition-transformodin-typesodin),
  [deterministic](references/math.md#deterministic-functions-deterministicodin).
- `std/anim` (`mirai_anim`): clips, blending, additive blend spaces, skeletons, IK, retarget and
  procedural gait — [clips & poses](references/anim.md#tracks-keys-and-clips-trackodin-clipodin),
  [adaptation](references/anim.md#adaptation-ikodin-retargetodin-followodin); ACL compression &
  streaming — [storage](references/anim-storage.md#error); motion matching, inertialization &
  warping — [matching](references/anim-motion.md#motion-matching-matchingodin); multi-IK, chains,
  dynamics & twist — [rigs](references/anim-rigs.md#ik-with-several-targets); body map, metrics &
  editing verbs — [body](references/anim-body.md#body-map-bodyodin).
- `std/ai`: A*, tiled navmesh/volume/coarse routing, ORCA avoidance, minds, influence maps,
  considerations and perception — [navigation](references/ai.md#navigation),
  [minds](references/ai.md#decisions-minds-mindodin).
- `std/input` (`mirai_input`): device enums and action bindings —
  [actions](references/input.md#actions-inputodin).
- `std/geom`: surface edit, booleans, isosurface, hull, slice, Voronoi fracture, triangulation,
  simplification, clusters, convex decomposition & tangents —
  [data & memory](references/geom.md#data-and-memory),
  [clusters](references/geom.md#clusters-and-partitioning).
- `std/spatial`: uniform grid, spatial hash and loose octree —
  [grid](references/spatial.md#grid-uniform-grid-and-spatial-hash),
  [which to use](references/spatial.md#which-to-use) (AABB tree & BVH live in
  [physics](../mirai-physics/references/physics.md#stdspatial)).
- `std/subprocess`: cross-platform child process trees, pipes and console handling —
  [API](references/subprocess.md#api), [tree](references/subprocess.md#tree).
- `std/blake3`: BLAKE3 and 64 KiB group hashes (official vectors in `std/blake3`).
- `std/diff`: line diff and three-way merge preserving bytes/line endings
  ([Kai drivers](../mirai-kai/references/model.md#drivers-and-diff)).
- `std/serial` & `std/ui_format`: [serial](../mirai-assets/references/serial.md#stdserial),
  [interface](../mirai-assets/references/kinds.md#interface).
- `std/x86`: a decoder of x86-64 instructions in 64-bit mode (legacy, VEX, EVEX, x87), for the
  instructions a profiler names; `tables_make` builds its opcode tables once, `decode` and
  `format` allocate nothing. Compared with LLVM's disassembler (`x86_test.odin`).

## Workflow

1. Before adding code, check whether `core:` already meets Mirai's contract (explicit capacity, no
   hidden growth, plain data); wrap or implement only what is missing (`odin root` shows `core/`).
2. One topic per file with `*_test.odin` covering exhausted capacity and zero-initialized use.
3. New hot paths require a benchmark in `bench_test.odin`; revert optimizations without measured
   gains.
4. Update the owning package reference when behavior changes.

## Invariants

- State lives in caller-initialized structs (`*_init` with capacity + allocator, or
  `*_init_buffer` over caller memory). Zeroed structs are safe: operations fail cleanly without
  dereferencing memory.
- Stable paths do not grow or allocate: overflow returns `false`, `nil` or handle `0` and
  increments `failed` (`Usage` / `Alloc_Stats`). Creation, destruction, explicit `Hash_Map`/
  `Region` growth and geometry processing are transactions.
- Public functions never panic or hang on hostile inputs (overflowing sizes, non-power-of-two
  alignments, out-of-range handles/indices, short buffers, NaN/Inf). Validate at function entry,
  outside inner loops.
- **No game rules in `std`.** Inventories, dialogues, waves, quests, timers and localization belong
  in games using [game data](../mirai-core/references/core.md#game-data).
- **One AI decision model:** `std/ai` provides only scored minds (no FSM, BT, HTN or GOAP);
  [minds](references/ai.md#decisions-minds-mindodin).
- Shared definitions (`Library`, `Match_Database`, `Nav_Mesh`, `Input`) are immutable during use;
  runtime states (`Player`, `Fader`, `Inertial_State`, `Mind`, `Action_State`) are pointer-free POD
  copyable for snapshots.
- Containers and allocators are single-threaded except `Spsc_Queue` (SPSC) and profile rings
  (per-thread). Work that outlives a frame uses `.Background` so frame waits never hitch
  ([classes](references/jobs.md#classes)).
- `Handle(0)` is null; released handles never become valid again, even after `handle_pool_clear`.
- `std/math` is declared `mirai_math` (`import "mirai:std/math"`); alias if also importing
  `core:math`.
- TRS composition uses `transform_compose` (never affine matrix multiplication, which adds shear,
  and never reordered, since composition is non-associative). Conventions: right-handed, `+Y` up,
  `-Z` forward, radians, column vectors, reversed depth `1..0`, Euler `X -> Y -> Z`.
- Seed-reproducible math (`Rng`, distributions, lattice noise, Euler-to-quat, fixed-step damping)
  uses pure arithmetic, `sqrt` and software `core` functions (never libc `sin`/`cos`/`pow`/`exp`).
  Use branchless `float_min`/`vec3_min` on hot paths to avoid Odin's NaN-ordering cost.
- `Ease` enum values, `normal_pack`, `quat_pack`, `rgba8_pack`, identity hex formats and RNG/noise
  bit sequences are persisted/replicated contracts pinned by `std/math` tests — never change
  without versioning consumers.

## Odin notes

- Escape literal braces in `fmt.*printf`/`sbprintf` as `{{`/`}}`; prefer `strings.write_string`
  for code/JSON/Slang generation.
- State paths that a command walks with `base.file_state`, `base.is_file`, `base.is_folder` and
  `base.file_modified`: `os.stat` and the procedures over it open each path on macOS
  ([workaround](../../../docs/ODIN_WORKAROUNDS.md)).

## Verification

- Focal tests: `mirai test std/<package> [file_test.odin] --no-gpu` (`std/base` also with `-vet`,
  and `-define:MIRAI_PROFILE=false` after memory/thread changes).
- Concurrency stress (`std/jobs`): run `./mirai test std/jobs -keep-executable` 20x + once with
  `--release` after touching deques or waiting.
- Hostile fuzzing (all packages except `subprocess`): after changing validations or
  `#no_bounds_check` paths, run with `-define:<PKG>_HOSTILE_ROUNDS=20000` (e.g.
  `BASE_HOSTILE_ROUNDS`, `GEOM_HOSTILE_ROUNDS`, `ANIM_HOSTILE_ROUNDS`,
  `ANIM_BLEND_HOSTILE_ROUNDS`, `ANIM_PROCEDURAL_HOSTILE_ROUNDS`, `ANIM_INERTIAL_HOSTILE_ROUNDS`,
  `ANIM_WARP_HOSTILE_ROUNDS`, `ANIM_RIG_HOSTILE_ROUNDS`) and once without `#no_bounds_check`.
- Optional benchmarks: `-define:MIRAI_BENCH=true` (or `GEOM_BENCH=true`, `SPATIAL_BENCH=true`,
  `ANIMATION_BENCH=true` in `asset`) with `--release -define:ODIN_TEST_THREADS=1`.
