# Verification

General verification roles, turns, and profiling workflows live in `AGENTS.md` and
[profiling](../../mirai-agent-api/references/methods.md#profiling). This file covers rendering-
specific test harnesses, image comparisons, GI benchmarks, and `mirai render check`.

## GPU environment

- GPU suites (`rhi/tests`, `render`, `engine/render`) run windowless and fail if device creation
  fails (unless `MIRAI_ALLOW_GPU_SKIP=1`). `rhi` itself is CPU-only; GPU RHI tests live in
  `rhi/tests`.
- **Validation:** `MIRAI_VALIDATION=1` (Vulkan + sync validation; `VK_LAYER_PATH` if uninstalled)
  or `MTL_DEBUG_LAYER=1` (Metal). A single validation error fails the test.
- **Ray tracing:** `_hw` variants require ray queries or Mesa lavapipe (`VK_DRIVER_FILES`).
  `MIRAI_RT=software` forces software BVH on Vulkan (Metal is hardware-only).
- **Shared device:** GPU tests use `shared_device.take_or_skip` (`rhi/shared_device`) and `render`
  tests use `fixture_init` (`render/fixture_test.odin`) — one shared device per RT variant, run
  serially, asserting zero leaks and zero validation errors. Tests exercising device creation/loss
  use `shared_device.create_or_skip` or `shared_device.hold` so the process never destroys its last
  device ([driver defect](../../../../docs/ODIN_WORKAROUNDS.md#drivers)).
- **Test shaders:** `mirai test` generates package/plugin `testdata/` programs into
  `.mirai/test-shaders/<pkg>` before compiling (runtime tests never import `cook`). In `render`,
  `fixture_init(programs = true)` loads `render/testdata/` (`Grid`, `Ocean`, `Pieces`).
- Platform-only checks: Metal unpaced drawable test runs on macOS with `MTL_DEBUG_LAYER=1`; shared
  texture tests need two devices (`VK_KHR_external_memory_fd`/`pidfd_getfd` on Linux, named handle
  on Windows).

## Image comparison and captures

- **Golden reads (`render/golden_test.odin`):** `MIRAI_GOLDEN=write:<dir>` records every GPU read
  of `render` tests; `MIRAI_GOLDEN=compare:<dir>` fails any read outside `GOLDEN_MEAN_LIMIT`. Use
  before/after on the same machine for image-preserving refactors.
- **Scene captures:** `mirai capture demo --plan` (and `templates/game --plan`) captures
  `captures.mirai` views with validation against machine-local `bin/references` (`--write` to
  update after visual review; `--repeat` to set thresholds below repeat noise).
- **Extensions:** Verify nested/texture views, stages, hooks, and deformables by capturing
  [render plugin scenes](../../mirai-plugins/references/render-plugins.md#verification) with
  validation.

## Measuring GI

Synthetic fixture benchmark (does not replace [render check](#render-check)):

```sh
mirai test render gi_benchmark_reports_noise_error_settling_and_cost \
  --release -define:GI_BENCHMARK=true -define:ODIN_TEST_THREADS=1
```

Compares `Debug_View.Indirect` (no TAA) against [indirect reference](gi.md#indirect-reference) and
`Gi_Case.direct` against stochastic direct reference (error, SSIM, bias, leak, noise/boiling/
blotches, pan reprojection, 90%/99% settling time, GPU/CPU cost). Controls: `MIRAI_RT=software`,
`MIRAI_GI_REFERENCE=<dir>`, `MIRAI_GI_DUMP=<dir>`, `MIRAI_GI_CASES`, `MIRAI_GI_SETTINGS=k=v,...`,
`MIRAI_GI_WINDOW=from,to`, `MIRAI_GI_HZ`, `MIRAI_GI_REFERENCE_FRAMES`.

Pass/skin micro-benchmarks (no validation, idle GPU, no frame limit):
`mirai test render --release -define:RENDER_BENCHMARK=true`,
`mirai test render --release -define:SKIN_BENCHMARK=true`, and
`uv run scripts/bench_compare.py presentation|fade`.

## Render check

Run `mirai render check <project>` once at integration for global image, light, GI, shadow, TAA,
exposure, tonemap or pass-cost changes. Only the integrator runs it. The windowless dev editors
compare against `main` by default (`--base <ref|checkout|report.json|none>`), taking the
`mirai measure` turn for cost measurements.

- **External games:** From an engine checkout, run `./mirai render check /path/to/game`.
  The installed CLI lacks the source history needed for comparisons. Each checkout builds a
  separate copy. The head migrates its copy. Pick a base that can read the source assets or
  use `--base none` to check the current build alone. An open editor may keep the original.
  Each copy must be free for writing. The game changes independently of engine commits, so
  the check measures a base checkout again each time.
- **Cameras:** A project's `render_check.mirai` defines the full check. Without it, the check
  uses the named views and scene size in `captures.mirai`, fitting the window around the scene.
  It waits at least the camera plan's frame count. Reference SSIM thresholds belong to
  `mirai capture`. The check compares the two builds by FLIP.
- **Streaming:** When an Edit view first draws stand-ins, the check waits for assets, programs
  and pipelines, then reopens the scene before starting the fixed take. The report records
  the extra frames as `preload_frames`. Play scripts run once.

- **Mode selection:**
  - *No GPU input/work change* (asset storage, UI, tools): skip render check; use `mirai capture`.
  - *Image-only change* (constants, scene values, encoding): `--quality` (no cost assertion, no
    measure turn).
  - *GPU work/pass/format change*: full check on an idle machine (cost invalidated if another GPU
    job runs or GPU memory exceeds `RENDER_MEMORY_SHARE`).
- **Build mode:** Both builds match (dev by default; `--release` only when owner asks). GPU times
  and images match across dev/release; dev CPU times compare only against dev.
- **View types (`render_check.mirai`):** Fixed views (1440x900 default; `--sizes` to override),
  `play` (advances Play, pauses, holds editor camera), `fly` (camera flight at fixed `ev100`
  measuring trail `excess` and `mirai image mottle` blotches, e.g., `main_wall`), and `push`
  (entity move at fixed `ev100` measuring mid-push MAE and settling frames, e.g., `church_push`).
  Editors ignore machine presets (`project.SETTINGS_NO_MACHINE_ENV`).
- **Metrics & verdicts (`tools/mirai/render.odin`):** Median/p95 frame/GPU/CPU/pass times, still
  luma MAE + worst block (boiling), mean luminance vs base and art-direction `luma`, trail/mottle,
  and side-by-side diffs.
- **Visual gate (FLIP):** each view starts the clock of the window at 0 (`engine.step` `seconds`),
  so waves and paused games show the same time in both builds; after its captures it is captured
  alone with `hdr`
  (`<view>-scene.png` and `.exr`) and compared with the base by HDR-FLIP (LDR-FLIP of the PNGs
  when a build wrote no EXR). Verdicts `flip` (mean) and `flip_p99` (error 1 % of pixels pass)
  fail past `RENDER_FLIP_MEAN` / `RENDER_FLIP_P99`, or a view's own `"flip": {"mean": M, "p99":
  P}` in `render_check.mirai` (raise it only for views whose GI or particles differ between two
  captures of one build); a failing view writes `<view>-<WxH>-flip.png` (magma) beside the report.
  Cost regressions auto-repeat in fresh alternating sessions before failing (exit 1 on regression or
  unmeasured view). `mirai render compare <base.json> <report.json>` re-evaluates saved reports.
- **Saved base & flags:** Clean base runs cache in `RENDER_SAVED` (quality permanent; cost valid
  for `RENDER_SAVED_COST_HOURS` as filter, `--fresh-base` bypasses). `--fast` caps capture/profile
  frames (`RENDER_FAST_FRAMES` 60) while keeping full GI/TAA settle (for batch integration);
  `--views a,b`, `--sizes`, `--quality`, `--rerun <report.json>`, `--out <dir>` (default
  `bin/render-check/<date>`).
- **Scales (`--scales 100,67`):** each view at each percent of the lines it spans (100 Native, the
  default; 25 to 100), an editor per scale (`--render-scale`, in memory), judged against the base
  at the same scale; the table prints `1440x900 67%` and a *By scale* block sets the frame, the GPU
  and the costliest passes of each scale side by side with their ratio to the first. `mirai bench
  compare --scale 67` measures one scale.
- **Deterministic metrics (`metrics` of each measure in `report.json`):** the most a frame
  recorded over its passes (`commands`: draws, indirect records, dispatches, binds, barriers,
  render passes, Metal encoders), `command_buffers`, analytic `traffic` and per pass `commands`
  and `pressure`, printed under *Counts of a frame* against the base. Traffic uses the same
  target map as access validation. It counts declared resource footprints, not physical bus
  transfers. Equal command counts can still hide changes in shader work. `thermal` is what macOS
  said of its heat; past Nominal the check warns (Serious/Critical also keep the run from being
  saved as a base).
- Tool unit tests: `mirai test tools/mirai render_test.odin --no-gpu`.
