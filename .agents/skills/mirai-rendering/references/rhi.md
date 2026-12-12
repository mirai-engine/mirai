# RHI (`rhi/`)

Explicit GPU API: Vulkan (Linux/Windows) and Metal (macOS), chosen via compile-time build tags
without virtual dispatch. `render` never sees native handles.

## RHI contract

- **Handles & capacities.** Generational handles (`Buffer`, `Texture`, `Sampler`, `Pipeline`,
  `Accel`; 0 = invalid); destruction defers until in-flight GPU frames finish. Fixed pools
  (`Device_Desc.capacities`, `DEFAULT_DEVICE_CAPACITIES`, `Device_Desc.allocator`) return 0 on
  full, set `device_error` and increment `device_stats().exhausted` (counts exclude internal
  objects). Per-slot `deletions` waits between frames and grows in-frame (`deletion_overflows`).
- **Memory, names & init.** Vulkan suballocates blocks per memory type (`rhi/vulkan_memory.odin`,
  `rhi/arena.odin`), respecting `maxMemoryAllocationCount`; `GPU` avoids BAR and spills to system
  RAM (`device_stats().host_memory`, `Stats.problem`). Names appear in debuggers and
  `device_memory_report` vs `device_memory`. New buffers read zero (Vulkan `GPU` zero-fills unless
  whole-buffer uploaded); new textures are undefined.

## Device

- `frame_begin` collects the previous submission in its slot. Between frames a manual capture
  can call `frame_timings_take` for a pending frame number to wait and collect it exactly once
  without drawing another frame. Read the timings before collecting the next slot. Adjacent
  marks with no GPU work in between share a boundary.
- **Selection.** Discrete > Integrated > Virtual > CPU (lavapipe); `Device_Desc.preferred_device`
  substring overridden by `MIRAI_GPU=<text>`. With `Device_Desc.surface`, Vulkan requires a
  presenting graphics+compute queue.
- **Messages & tables.** Silent by default; `Device_Desc.on_message` receives errors/validation
  (`message_print` -> stderr). Vulkan uses per-device `Device.ivk`/`Device.dvk`, never
  `vendor:vulkan` globals; multi-threaded create/destroy shares `Device_Desc.loader_lock`
  (`App_Desc.gpu_loader_lock`; ignored on Metal).
- **Validation.** `Device_Desc.validation` / `MIRAI_VALIDATION=1` enables Vulkan + sync validation;
  Metal uses `MTL_DEBUG_LAYER=1` ([GPU env](verification.md#gpu-environment)).
  `VALIDATION`/`PERFORMANCE` errors count in `device_validation_errors`
  (`device_validation_messages`, `VALIDATION_HISTORY`); `GENERAL` goes to `device_loader_errors` as
  `Loader_Warning` (`[loader]`). Metal reports 0.

## Device loss

- **Single path (`rhi/rhi.odin`).** All loss points call `device_fail` (keeps first);
  `device_failure` returns `Lost` (reset/fault/removed + `VK_EXT_device_fault`), `Hung` or
  `Submission` when a recorded texture batch failed after its entries could be published.
- **Stop place (`Features.stop_place`).** Reports open labels, `cmd_timestamp` section and pipeline
  name via Vulkan `VK_AMD_buffer_marker` (`rhi/vulkan_marks.odin`) or Metal
  `MTLCommandBufferErrorOptionEncoderExecutionStatus`.
- **Post-failure & waits.** `frame_begin`, `immediate_end`, `device_wait_idle`, uploads/reads
  return `false` immediately; destroy stays valid. Vulkan waits cap at `GPU_WAIT_LIMIT_NS`
  (hidden-window swapchain timeout skips frame; hung Vulkan skips teardown on destroy). Metal OS
  `Timeout` maps to `Hung`. `device_lose` injects loss after next submit (`provoked by device_lose`;
  recovery: [host](../../mirai-core/references/host.md#gpu-that-stops-working)).

## GPU watchdog

- `MIRAI_GPU_WATCHDOG_MS=<limit>` (`WATCHDOG_VARIABLE`) arms on create (invalid value refuses
  device); unwatched tool runs set `WATCHDOG_UNWATCHED_MS`, interactive terminals stay unlimited.
- Submissions signal timeline/shared event (`watchdog_sent`); waiter + CPU-clock timer threads log
  one stderr line (frame, wait, stop place, `Frame_Passes`) past `limit` ms and hard-exit with
  `WATCHDOG_EXIT_CODE` (`TerminateProcess`/`_exit`). API failure disarms it.
- `Device_Desc.late_record` + `late_ms` flushes late submissions to disk and deletes on finish;
  leftovers report freezes/resets on startup. Metal cannot report stop place while hung. Kills
  backlogs, but one unpreemptable > 2 s dispatch still triggers OS TDR (`LiveKernelEvent 141`).

```odin
dev, err := rhi.device_create({
    app_name = "app", validation = true, allow_hardware_ray_tracing = true,
    upload_bytes_per_frame = 8 << 20, pipeline_cache_path = "pipelines.bin",
    on_message = rhi.message_print,
})
if dev == nil { return err }
if kind, text := rhi.device_failure(dev); kind != .None { return text }
```

## Frames and presentation

- `frame_begin(d, present, &waits)` resets `Frame_Waits` and measures the calling thread.
  `slot_ns` covers the timeline or command buffer wait for the slot's previous submission.
  `submitted` makes `submission` valid, including frame zero. An unused slot or one already
  collected by `frame_timings_take` has no submission to report. `image_ns` covers direct image
  acquisition or the presenter's existing pair wait, once. It stays zero offscreen. These
  intervals include call overhead even when ready. They cannot tell how long the GPU ran.
  `waits_ms` adds both for the profiled draw. The renderer's `cpu_begin_ms` also includes timing
  collection, table updates, deletions and recording setup. Readbacks follow it.
- `MAX_FRAMES_IN_FLIGHT` (2) with per-frame upload ring; oversized `frame_alloc` allocates a
  per-frame buffer (capped at `max_storage_range`, `MAX_FRAME_OVERSIZED`).
- Between frames: `buffer_upload`, `texture_upload`, `texture_upload_levels` and
  `immediate_end(wait = false)` submit without waiting for completion. Vulkan waits on reuse of
  a busy slot. Its 32 slots retain up to 32 MiB of staging in total. Uploads over 1 MiB use
  one-shot staging until slot reuse. Other immediates, BLAS builds and readbacks block.
- Vulkan packs consecutive `texture_upload_levels` calls into the first 256 KiB of a slot,
  up to 32 textures. The source can go on return. The table accepts the texture immediately.
  The batch submits before the next immediate list, frame or idle wait, or on reaching either
  limit. A rejected chain records nothing. If submission fails, the consumer fails too. A
  single larger upload uses its own slot. Metal submits each chain with its own staging.
- Metal acquires <= 1 drawable ahead (no-VSync renders offscreen if busy, `swapchain_texture == 0`).
  Vulkan without `VK_EXT_swapchain_maintenance1` recycles present semaphores via `vkDeviceWaitIdle`
  and recreates lost surfaces via `Surface_Desc.vulkan_create` up to `VK_SURFACE_TRIES`.

## Paced presentation

`rhi/present.odin`: `swapchain_set_paced(d, true)` renders into `PRESENT_PAIRS` image pairs
(`swapchain_generated_texture`, `swapchain_texture`); `frame_end(cmd, generated)` hands the pair to
a presenter thread (`present_gpu_wait`, `present_image`) that copies to swapchain and presents
generated then own half a smoothed interval apart (excluding pair wait; sleeps + 1 ms spin).
Resizes/stale/off drain the thread; copy-incapable swapchains stay refused until toggled off.
Vulkan uses private pool/semaphores/timeline + `queue_lock`; Metal presenter acquires drawables.
`present_stats` reports counts, interval sums and latency.

```odin
rhi.swapchain_set_paced(dev, true)
// Draw generated image to swapchain_generated_texture(dev), real to swapchain_texture(dev).
stats := rhi.present_stats(dev)
```

## Bindings and texture table

- **Slots.** Binding N -> Vulkan set 0 binding N (push descriptors) / Metal index N. Parameters use
  uniform buffers (no push constants); caps `MAX_*_BINDING_SLOTS`, one kind per slot per pipeline.
- **Texture table.** Set 1 unsized sampled array: Vulkan `runtimeDescriptorArray` +
  `descriptorBindingVariableDescriptorCount`; Metal Tier 2 arg buffer at
  `TEXTURE_TABLE_METAL_BUFFER`, member `TEXTURE_TABLE_SLOT` (`--msl-device-argument-buffer 1`,
  per-encoder `useResources`). Starts `TEXTURE_TABLE_FIRST`, doubles up to `texture_table_limit`
  (`TEXTURE_TABLE_MAX` or Vulkan cap), white-texel default; `TEXTURE_TABLE_COPIES` copies sync at
  list begin so `texture_table_set` never blocks.
- **Textures.** Uploads take full mips or block-aligned regions (`texture_region_resolve`,
  `Features.texture_bc` for BC1/5/6H/7); `texture_read` restores `Sampled`. `cmd_copy_texture`
  copies mip 0 raw bytes across matching/sRGB-pair formats (`texture_copy_problem`). Arrays/cubes
  (`layers`, `cube`, `max_texture_layers`, `texture_layers_problem`) stay outside the 2D-only table;
  3D textures (`depth > 1`) are `Storage` only.

## Synchronization and commands

- Automatic hazard tracking per resource (per-mip for textures, coalescing runs). Vulkan buffers
  render passes and emits barriers before start; targets are 1 mip/layer (sampling same mip or 2
  mips of target errors). Use `cmd_barrier_*` for host read, texture table or shared textures.
  Vulkan derives every barrier from the bindings of a dispatch or of a pass's draws, waiting in
  compute, or in the stages of the draw that bind the resource; an explicit barrier waits in every
  shader stage (texture-table reads have no binding). Metal tracks across encoders with one serial
  compute encoder at a time: concurrent dispatch measured no gain on frames that are mostly chains,
  and reads through the texture table would escape a tracker of bindings. Clip space is Y-up,
  depth `[0, 1]` (reversed Z in `render`). `cmd_fill_buffer` repeats one byte (copy
  `dispatch_start` for structured words).
- **Heaps (`Heap_Desc`, `Texture_Desc.heap`/`offset`, `texture_placement`, `texture_places`):**
  textures take ranges of one allocation (Vulkan) or placement heap (Metal, tracked as one
  resource). The first access to a texture after an overlapping one was accessed transitions from
  undefined and waits for the other's accesses (`vk_alias_take`); never access two at once. A
  placed texture has `texture_bytes` 0; the heap counts once in `device_memory_report`. Focal
  test: `rhi_textures_of_a_heap_share_its_memory_in_turn` (`rhi/tests`).

## Textures shared between processes

- `texture_create_shared` / `texture_open_shared` share 1-mip, 4 B/texel textures on the same GPU
  (`device_shares_textures`; size/format mismatch fails). Metal: global IOSurface (byte-order
  format). Vulkan: size+format checksum (Linux `pidfd_getfd`, Windows keeps creator handle). No
  shared semaphores: wait GPU and leave in shader-read layout before signaling.

```odin
if rhi.device_shares_textures(dev) {
    desc := rhi.Texture_Desc{
        width = 1280, height = 720, format = .BGRA8_Unorm,
        usage = {.Color_Target, .Sampled}, name = "shared frame",
    }
    tex, shared := rhi.texture_create_shared(dev, desc)
    // Peer process opens with rhi.texture_open_shared(peer_dev, desc, shared).
    _ = tex; _ = shared
}
```

## Hardware ray tracing

- Vulkan (`VK_KHR_acceleration_structure` + `VK_KHR_ray_query`): active after `render/selftest.odin`
  passes, else software BVH (`MIRAI_RT=software`). Metal (`MTLAccelerationStructure` user IDs):
  hardware-only (`MIRAI_RT` ignored; missing RT/failed self-test/missing `_hw` pipeline errors in
  `renderer_create`).
- `cmd_build_tlas` translates neutral `Tlas_Instance` buffers via `tlas_instances.comp.slang`
  (`tlas_translator_set` before self-test). BLAS/TLAS suballocate from `ACCEL_BLOCK_BYTES` blocks
  (`rhi/arena.odin`, `accel_memory`). Build failure sets `device_error`; renderer retries and sets
  `Stats.problem` (`engine.status` `renderer_problem`, `engine.diagnostics` `renderer`).
- Metal makes a bound TLAS's BLASes and instance buffer resident with one `useResources` per
  encoder (`Mtl_Accel.referenced`, `Command_List.resident_accel`), not a call per BLAS per bind.

```odin
inst := rhi.Tlas_Instance{
    transform = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}},
    custom_index = 0, blas = rhi.accel_id(dev, blas),
    mask_flags = 0xff | rhi.TLAS_ALPHA_GEOMETRY,
}
ok := rhi.cmd_build_tlas(cmd, tlas, instance_buf, 0, 1)
```

## Shader constants

- Up to `MAX_SHADER_CONSTANTS` boolean `Shader_Code.constants` per shader; pipelines set true bits
  via `Shader_Constants` (`Compute_Pipeline_Desc.constants`,
  `Graphics_Pipeline_Desc.vertex_constants`/`fragment_constants`), folded via Vulkan
  `VkSpecializationInfo` or Metal `[[function_constant(id)]]` (`MTLFunctionConstantValues`, shared
  library). Undeclared ids error; look up via `shader_constant(code, name)`.

```odin
pipe := rhi.pipeline_create_compute(dev, {
    shader = &shader_code, constants = {0}, name = "pass specialized",
})
```

## Pipeline cache

- Vulkan (`rhi/pipeline_store.odin`): per-pipeline `VkPipelineCache` content-chunked blobs at
  `Device_Desc.pipeline_cache_path` (or memory-only), keyed by code+constants+state, validated
  against device/driver/UUID, atomically renamed after `PIPELINE_STORE_SAVE_SHARE`x write cost and
  on destroy, merging concurrent writers and cleaning stale staging (`serial.file_remove_stale`).
  A write keeps the entries used last (by time, across processes) up to `PIPELINE_STORE_BYTES`; a
  larger file is read and cut, never discarded. The file starts with its index: a device reads
  the header and index alone (entries by key in a hash map) and each pipeline reads its chunks
  from the file when taken, through a handle that survives another process's rename. Chunk hashes
  are checked on first read, not at load (a mismatch drops only that pipeline). A save streams
  chunks from memory and files into the new file (`serial.file_atomic_*`), then reads them from it
  and frees memory; a merge takes another writer's file by its index. The store locks itself; no
  file I/O happens under the lock. `pipeline_kept` says whether the driver confirmed that a
  pipeline came from it (`VK_EXT_pipeline_creation_feedback`), and `pipeline_desc_kept` whether
  the store has the pipeline of a description before it is made (`pipeline_store_has`, the
  index alone), which is how the renderer tells a pipeline made in a millisecond from a
  compile; Metal confirms and keeps none. `device_forget_kept` makes it say no, for tests.
  `pipeline_bound` says when a list first bound a pipeline (`cmd_bind_pipeline` stamps it
  once): the first use the renderer's records report.
- One cache per pipeline is measured, not assumed. RTX 3070, NVIDIA on Windows, `demo` start
  scene, 147 pipelines, 300 frames; per-pipeline + this store (A), one device-wide
  `VkPipelineCache` blob merged with `vkMergePipelineCaches` (B), no application cache, only the
  driver's own disk cache (C):

  | | A | B | C |
  | --- | ---: | ---: | ---: |
  | Warm Startup phase, ms | 690 | 677 | 657-756 |
  | Warm driver time summed, ms | 86 | 94 | 81-104 |
  | Warm peak working set / commit, MiB | 604 / 2200 | 620 / 2214 | 600 / 2193 |
  | Application cache on disk, MiB | 14.7 | 16.2 | 0 |
  | Driver cache on disk, MiB (written in every mode) | 16.3 | 16.3 | 16.3 |
  | Load / save, ms | 0.7 / 13 | 7.0 / 8.2 | 0 / 0 |
  | Warm, exe renamed: hits, Startup ms | 147/147, 1354 | 147/147, 2489 | 0/147, 70616 |
  | Two cold processes at once: hits of the later | 136 | 2-4 | 0 |

  Cold starts cost the same (~248 s of driver time summed over threads) in all three. Warm, the
  three tie within noise, so the choice rests on the rest: the driver keys its cache by the name
  of the executable (a moved or touched one stays warm, a renamed one is cold), so with C the
  editor, players and a shipped game do not share and nothing bounds or checks it; B's blob is
  10% larger than A's chunks (the 2.2 MiB a driver puts in each blob dedups to ~105 KiB a
  pipeline), cannot age out a pipeline (it only grows across shader edits) and is shared between
  running processes only at a save. Blobs do not compress (`gzip -1` saves 1%), so the
  `store` package would not shrink them. The variants and their runner are on the branch
  `t3/pipeline-cache-3way-experiment` (`MIRAI_PIPELINE_CACHE_MODE=per|device|none`).
- Shader modules are shared per SPIR-V hash (`Device.modules`), held by the pipelines made from
  them and destroyed with the last one.
- Players run from an engine checkout (`engine_root` set) share the editor's
  `machine_folder(engine)/pipelines.bin`; a shipped game uses `user_folder(root)/pipelines.bin`.
  Metal shares library/function; free `Shader_Code` after.
- Metal compiles each code once even when threads ask for it together: the first claims an entry
  of `Device.shaders` and compiles outside the lock, the others wait on `shader_compiled` and share
  its result or its failure (`rhi/shader_share.odin`). A non-empty `Shader_Binary.metallib` (the
  generation's `<stage>.metallib` beside its `.msl`) loads with `newLibraryWithData`; empty or
  unloadable, the MSL compiles. Do not add `MTLBinaryArchive`: measured, it made warm startup 54x
  and cold 3x slower than the system's own shader cache.

## Pipelines from other threads

- `pipeline_create_compute` and `pipeline_create_graphics` run on worker threads while the frame
  thread records ([host loading](shaders.md#loading-in-host); Vulkan caches omit
  `EXTERNALLY_SYNCHRONIZED`). `Device.pipeline_lock` guards pipelines, `message_lock` guards
  messages, `pool_get` is slot-local. Destruction stays on the frame thread.
- How many compile at once (`create_pipelines`, `Pipeline_Thread`) is bounded by physical cores and
  by memory (`Pipeline_Memory`): one compile can take gigabytes in the driver (software tracer on
  Mesa/amdvlk), so each beyond the first waits until `base.memory_stats` leaves room for its
  charge: the bytes of its shaders times the memory per byte of shader learned in this run (until
  one is measured, the largest begun is charged a quarter of RAM and smaller ones by size).
- GPU tests share one store: `mirai test` sets `MIRAI_PIPELINES_PATH` to
  `<main>/.mirai/cache/tests/gpu-test-pipelines.bin`, read by `shared_device` and `host.app_create`.

## Limits

- Metal fast math can cancel NaN guards—eliminate NaN sources directly.
