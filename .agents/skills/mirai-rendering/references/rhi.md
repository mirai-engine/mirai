# RHI (`rhi/`)

Explicit GPU API: Vulkan (Linux/Windows) and Metal (macOS), selected by compile-time build tags
with zero virtual dispatch. `render` never sees native handles.

## RHI contract

- **Handles & capacities:** Generational handles (`Buffer`, `Texture`, `Sampler`, `Pipeline`,
  `Accel`; 0 = invalid); destruction defers until in-flight frames finish. Fixed pools
  (`Device_Desc.capacities`, `Device_Desc.allocator`) return 0 when full, set `device_error`, and
  increment `device_stats().exhausted`.
- **Memory & init:** Vulkan suballocates blocks per memory type (`rhi/vulkan_memory.odin`,
  `rhi/arena.odin`), respecting `maxMemoryAllocationCount`; `GPU` avoids BAR and spills to system
  RAM (`device_stats().host_memory`). New buffers read zero (Vulkan `GPU` zero-fills unless whole-
  uploaded); new textures are undefined.
- **Cull:** `Graphics_Pipeline_Desc.cull` is what a bind sets; `cmd_set_cull` overrides it for the
  draws after it until another pipeline is bound (Vulkan dynamic `CULL_MODE`, Metal encoder state),
  so one pipeline serves one-sided and two-sided draws.

## Device

- `frame_begin` collects the slot's previous submission; manual captures may call
  `frame_timings_take` between frames to collect a pending frame once without drawing another.
- **Selection:** Discrete > Integrated > Virtual > CPU (lavapipe); `MIRAI_GPU=<text>` overrides
  `Device_Desc.preferred_device`. With a surface, Vulkan requires a presenting graphics+compute
  queue.
- **Messages & tables:** Silent unless `Device_Desc.on_message` is set. Vulkan calls go strictly
  through per-device `Device.ivk`/`Device.dvk` (never `vendor:vulkan` globals); multi-threaded
  create/destroy shares `Device_Desc.loader_lock` (ignored on Metal).
- **Validation:** `Device_Desc.validation` / `MIRAI_VALIDATION=1` enables Vulkan + sync validation
  (`VALIDATION`/`PERFORMANCE` -> `device_validation_errors`; `GENERAL` -> `device_loader_errors`);
  Metal uses `MTL_DEBUG_LAYER=1` ([GPU env](verification.md#gpu-environment)).

## Device loss

- Single path (`rhi/rhi.odin`): first failure calls `device_fail` -> `device_failure` returns
  `Lost` (reset/fault/`VK_EXT_device_fault`), `Hung`, or `Submission` (recorded texture batch
  failed post-publish).
- **Stop place (`Features.stop_place`):** Reports open labels, `cmd_timestamp`, and pipeline via
  `VK_AMD_buffer_marker` (`rhi/vulkan_marks.odin`) or Metal
  `MTLCommandBufferErrorOptionEncoderExecutionStatus`.
- **Post-failure & waits:** `frame_begin`, `immediate_end`, `device_wait_idle`, and uploads/reads
  return `false` immediately; destroy remains valid. Vulkan waits cap at `GPU_WAIT_LIMIT_NS`
  (hidden-window timeout skips frame; hung Vulkan skips teardown on destroy). `device_lose` injects
  loss after next submit (recovery:
  [host](../../mirai-core/references/host.md#gpu-that-stops-working)).

## GPU watchdog

- `MIRAI_GPU_WATCHDOG_MS=<limit>` arms on create (unwatched tool runs set `WATCHDOG_UNWATCHED_MS`,
  interactive terminals unlimited). Past `limit` ms without timeline/event signal, logs frame/stop
  place/`Frame_Passes` and hard-exits (`WATCHDOG_EXIT_CODE`). API failure disarms it.
- `Device_Desc.late_record` + `late_ms` flushes late submissions to disk (deleted on finish;
  leftovers report prior freezes). Metal cannot report stop place while hung; a single > 2 s
  unpreemptable dispatch still hits OS TDR.

## Frames and presentation

- `frame_begin(d, present, &waits)` measures calling-thread `slot_ns` and `image_ns` (zero
  offscreen; includes call overhead, not GPU time).
- `MAX_FRAMES_IN_FLIGHT` (2) with per-frame upload ring; oversized `frame_alloc` allocates
  per-frame up to `max_storage_range`. `immediate_upload_begin` reserves mapped load storage
  kept alive through `immediate_end`.
- Between frames, `buffer_upload`, `texture_upload*`, and `immediate_end(wait = false)` submit
  non-blocking (Vulkan: 32 slots retaining <= 32 MiB; > 1 MiB uses one-shot staging; consecutive
  `texture_upload_levels` batch up to 256 KiB / 32 textures; Metal submits per chain). BLAS builds
  and readbacks block.
- Metal acquires <= 1 drawable ahead (no-VSync renders offscreen if busy). Vulkan without
  `VK_EXT_swapchain_maintenance1` recycles present semaphores via `vkDeviceWaitIdle` and recreates
  lost surfaces up to `VK_SURFACE_TRIES`.

## Paced presentation

`rhi/present.odin`: `swapchain_set_paced(d, true)` renders into `PRESENT_PAIRS` image pairs
(`swapchain_generated_texture`, `swapchain_texture`); `frame_end(cmd, generated)` hands pairs to a
presenter thread that copies and presents generated then real half a smoothed interval apart
(`present_stats` reports counts/intervals/latency). Resizes/off drain the thread; copy-incapable
swapchains refuse pacing until toggled off.

## Bindings and texture table

- **Slots:** Binding N -> Vulkan set 0 binding N (push descriptors) / Metal index N. Parameters
  use uniform buffers (no push constants); one kind per slot per pipeline.
- **Texture table:** Set 1 unsized 2D sampled array (Vulkan `runtimeDescriptorArray`; Metal Tier 2
  arg buffer at `TEXTURE_TABLE_METAL_BUFFER` with per-encoder `useResources`). Doubles from
  `TEXTURE_TABLE_FIRST` to `texture_table_limit`, white default; `TEXTURE_TABLE_COPIES` sync at
  list begin so `texture_table_set` never blocks.
- **Textures:** `Features.texture_bc` gates BC1/5/6H/7; `cmd_copy_texture` copies mip 0 across
  matching/sRGB-pair formats. Arrays/cubes stay outside the 2D table; 3D textures are `Storage`
  only.

## Synchronization and commands

- Automatic per-resource/per-mip hazard tracking. Vulkan buffers render passes and derives barriers
  from bound stages; explicit `cmd_barrier_*` (host read, texture table, shared textures) waits in
  all shader stages. Metal uses one serial compute encoder at a time. Clip space is Y-up, depth
  `[0, 1]` (reversed Z in `render`).
- **Aliased heaps (`Heap_Desc`, `Texture_Desc.heap`/`offset`):** Placed textures (`texture_bytes`
  == 0; heap counted once in `device_memory_report`) share memory sequentially — first access after
  an overlapping texture transitions from undefined and waits (`vk_alias_take`); never access
  overlapping textures concurrently.

## Textures shared between processes

`texture_create_shared` / `texture_open_shared` share 1-mip, 4 B/texel textures on the same GPU
(`device_shares_textures`; Metal: global IOSurface; Vulkan: Linux `pidfd_getfd`, Windows creator
handle). No shared semaphores: wait GPU and transition to shader-read before signaling.

## Hardware ray tracing

- Vulkan (`VK_KHR_acceleration_structure` + `VK_KHR_ray_query`) activates after
  `render/selftest.odin` passes, else falls back to software BVH (`MIRAI_RT=software`). Metal
  (`MTLAccelerationStructure`) is hardware-only (`MIRAI_RT` ignored; failure errors in
  `renderer_create`).
- `cmd_build_tlas` translates neutral `Tlas_Instance` via `tlas_instances.comp.slang`. BLAS/TLAS
  suballocate from `ACCEL_BLOCK_BYTES` (`rhi/arena.odin`); Metal batches BLAS residency with one
  `useResources` per encoder.

## Shader constants

Up to `MAX_SHADER_CONSTANTS` boolean `Shader_Code.constants` per shader (`shader_constant`), folded
via Vulkan `VkSpecializationInfo` or Metal `[[function_constant(id)]]`.

## Pipeline cache

- **Vulkan (`rhi/pipeline_store.odin`):** Per-pipeline content-chunked `VkPipelineCache` blobs at
  `Device_Desc.pipeline_cache_path` (editor/checkout players share
  `machine_folder(engine)/pipelines.bin`; shipped games use `user_folder(root)/pipelines.bin`),
  keyed by code+constants+state + device/driver UUID, LRU-capped at `PIPELINE_STORE_BYTES`, with
  atomic concurrent-writer merge on startup/cancel/teardown and throttled crash checkpoints. Reads
  index only at startup and verifies chunk hashes lazily on read; `pipeline_kept` /
  `pipeline_desc_kept` report driver cache hits (`VK_EXT_pipeline_creation_feedback`) and index
  presence without compiling; `pipeline_bound` stamps first GPU bind. Shader modules share per
  SPIR-V hash.
- **Metal:** Deduplicates concurrent compiles per code via `Device.shaders`
  (`rhi/shader_share.odin`) and loads optional `<stage>.metallib` via `newLibraryWithData`. **Do not
  add `MTLBinaryArchive`**: measured 54x slower warm and 3x slower cold than the OS shader cache.

## Pipelines from other threads

`pipeline_create_compute`/`graphics` run on worker threads (`Device.pipeline_lock`, `message_lock`;
destruction stays on frame thread), bounded by physical cores and learned per-shader-byte RAM
charges (`Pipeline_Memory`). `mirai test` shares `<main>/.mirai/cache/tests/gpu-test-pipelines.bin`
via `MIRAI_PIPELINES_PATH`.

## Limits

Metal fast math can cancel NaN guards — eliminate NaN sources directly.
