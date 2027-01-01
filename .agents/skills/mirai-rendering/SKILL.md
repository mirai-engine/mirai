---
name: mirai-rendering
description: Lighting, reflections, glass, water shading, materials, shadows, GI, culling, TAA,
  exposure, UI and debug drawing, Slang shaders, Metal and Vulkan (`render`, `shaders`, `rhi`) of
  Mirai. Use when changing, diagnosing or measuring how a frame looks or what it costs. Particles
  are in mirai-world.
---

# Mirai rendering and RHI

## Map

- **RHI (`rhi/`):** [contract](references/rhi.md#rhi-contract), [device](references/rhi.md#device),
  [device loss & watchdog](references/rhi.md#device-loss),
  [paced presentation](references/rhi.md#paced-presentation),
  [bindings & texture table](references/rhi.md#bindings-and-texture-table),
  [HW ray tracing](references/rhi.md#hardware-ray-tracing), and
  [pipeline cache & worker threads](references/rhi.md#pipeline-cache).
- **Shaders (`cook/shaders/`):** [toolchain & generated
  paths](references/shaders.md#shader-toolchain), [compilation, modules &
  ABI](references/shaders.md#compilation), [programs & stages](references/shaders.md#programs),
  [cache & fingerprints](references/shaders.md#cache-and-fingerprints), [program
  check](references/shaders.md#check-of-a-program), and [project generation, Odin bindings & host
  reload](references/shaders.md#project-generation).
- **Scene (`render/`):** [scene, pools & streamed pages](references/scene.md#scene-and-instances),
  [partial updates](references/scene.md#partial-scene-changes),
  [visual instances](references/scene.md#visual-instances),
  [instance batches](references/scene.md#instance-batches),
  [dynamic textures](references/scene.md#dynamic-textures),
  [multi-frame geometry uploads](references/scene.md#geometry-over-several-frames), and
  [GPU skinning & tangent recompute](references/scene.md#gpu-skinning).
- **Views & extensions:** [frames, views & transients](references/views.md#frame-and-views),
  [cameras, layers & viewmodels](references/views.md#cameras-and-layers),
  [texture & nested views](references/views.md#texture-views),
  [render pipelines, AA & frame gen](references/views.md#render-pipelines), and
  [extension stages, hooks, batches & deformables](references/views.md#extension-stages).
- **Frame graph & UI:** [pass order](references/frame-graph.md#passes),
  [outlines & grid](references/frame-graph.md#outlines),
  [GPU statistics](references/frame-graph.md#statistics), and
  [screen UI, world panels, offscreen UI, debug lines & billboards](references/ui.md#screen-layers).
- **Materials & glass:** [material rows & evaluation](references/materials.md#material-row),
  [BRDF & OpenPBR layers](references/materials.md#layers-openpbr),
  [textures & residency by sampling](references/materials.md#residency-by-sampling),
  [alpha & decals](references/materials.md#alpha),
  [Surface programs, ground color, detail & vertex
  fns](references/materials.md#surface-programs-in-rays-and-raster), [program pipelines & lazy
  features](references/materials.md#program-pipelines), and [glass &
  rays](references/materials.md#glass).
- **Lights, GI & display:** [local lights, light tree & lists](references/lights.md#local-lights),
  [direct light](references/lights.md#direct-light-of-a-view),
  [shadow atlas & swaying](references/lights.md#the-shadow-atlas),
  [GI, BVH & contact occlusion](references/gi.md#lighting-techniques-and-optimization),
  [probe volume & worlds](references/gi.md#probe-volume),
  [sky & atmosphere](references/gi.md#sky-and-sun),
  [units, exposure & display transform](references/display.md#units), and
  [settings, resolution, presets & media grid](references/settings.md#settings).
- **Verification:** [GPU environment & golden reads](references/verification.md#gpu-environment),
  [measuring GI](references/verification.md#measuring-gi), and
  [render check](references/verification.md#render-check). Particles belong to
  [`mirai-world`](../mirai-world/SKILL.md); render plugins (`decals`, `fog`, `portals`, `fsr`,
  `metalfx`, `lens`) to [`mirai-plugins`](../mirai-plugins/SKILL.md).

## Workflow

1. Open only the reference section(s) the Map points to. Check pass inputs/outputs/histories in
   [frame graph](references/frame-graph.md#passes) before editing a pass.
2. Keep `stage_contract` exact when adding/changing stages; optional outputs must leave valid
   defaults in `Pass` (`view_begin`).
3. Edit Slang sources only; `mirai check`, `test`, and `build` regenerate untracked outputs.
4. Game-optional features enter through `engine/render` (`render/extend.odin`), added with their
   first consumer.
5. Mirror RHI backend changes across Vulkan and Metal with identical signatures (type-check Metal
   via `mirai check rhi -target:darwin_arm64`).

## Invariants

- **Single Slang source & shared ABI:** Slang compiles to SPIR-V (Vulkan) and via SPIRV-Cross to
  MSL (Metal). Shared CPU/GPU constants live once in Odin and generate into shaders (never
  redefined in `.slang`). Use specialization `//! constant` over `//! variant` unless the device
  interface changes. Engine ships no Surface programs (test fixtures live in `render/testdata/`).
- **Layer isolation & own RHI:** Own `rhi` over Vulkan/Metal (no wgpu); `render` never sees native
  handles; Vulkan calls go through `Device.ivk`/`dvk` (never `vendor:vulkan` globals). Plugins
  never import `render` or `rhi` outside tests (`mirai check` enforces this).
- **Zero-alloc steady frames & GPU loss safety:** Stable frames allocate no memory and create no
  GPU resources; overflows drop and count (`rhi.device_stats`, `render.Stats`). GPU loss records
  typed `device_failure` and returns immediately without aborting or hanging (`GPU_WAIT_LIMIT_NS`).
- **Origin-relative & incremental scene:** World positions pass through `render/origin.odin` /
  `origin.slang` and project via `view_clip`. `render_sync` pushes only changed rows (unchanged
  frames touch zero rows); announce world/scene swaps with `scene_world`.
- **Opaque visibility and forward shading:** Compute shades visible triangles directly. Masked
  coverage uses mask maps, or the alpha of the material's program in the view and sun maps. Decals
  modify surfaces before lighting. Opaque extension geometry writes HDR and depth once in Lit, with
  motion and normals for declared consumers. Prepare layers via `shading_layers`.
- **Lights, shadows & glass:** Direct light cost scales with samples, never light count. The shadow
  atlas holds sun levels only (redrawn every frame, only casters over squares this frame's
  receivers read; camera depth marks receivers, never occludes casters); local lights trace rays.
  Glass never casts shadows or tints light (colored projection uses textured lights).
- **Deterministic GI & no SSR:** Indirect uses fixed sampling with no screen-space GI history
  (`indirect_compose` and `sun_light` are the single composition/sun paths). Reflections stay soft
  from DDGI probes — **never propose or add SSR** (explicit mirrors use `plugins/portals`).
- **Units & display calibration:** Light converts to render units in one place; every scene encodes
  via `display_encode_as` (PBR Neutral or AgX; previews always PBR Neutral) preserving
  `EXPOSURE_BIAS` -> `DISPLAY_GRAY` calibration.

## Verification

For visual quality sign-off, follow the independent
[reviewer policy](../mirai-playtesting/SKILL.md#reviewer-policy-shared-by-mode-2-and-mode-3).

- **Types & CPU tests:** `mirai check rhi render engine/render cook/shaders` (plus
  `-target:darwin_arm64` for Metal RHI edits); focal CPU tests with `--no-gpu`, e.g.,
  `mirai test engine/render sync_test.odin --no-gpu`,
  `mirai test render texture_residency_test.odin --no-gpu`,
  `mirai test render shadow_atlas_test.odin --no-gpu`, `mirai test rhi arena_test.odin --no-gpu`,
  `mirai test cook/shaders --no-gpu`.
- **GPU tests (with validation):** Run focal files in `rhi/tests`, `render`, or `engine/render`
  with `MIRAI_VALIDATION=1` (Vulkan) or `MTL_DEBUG_LAYER=1` (Metal); zero validation errors
  allowed. Use `MIRAI_GOLDEN=write:<dir>` / `compare:<dir>` for image-preserving refactors.
- **Render check (integrator / release close only, never inside parallel subagents):** Global
  lighting, GI, material, exposure, or cost changes require `mirai render check demo` (`--fast` for
  batch integration, `--quality` for image-only) without regressions against `main`
  ([render check](references/verification.md#render-check)).
