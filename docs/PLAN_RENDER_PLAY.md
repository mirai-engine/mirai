# Sustained gameplay rendering

Active plan, reduced on 21 December 2026 to what is decided, open and required to accept it. The
measurements behind it are in the history of this file (`git log -p -- docs/PLAN_RENDER_PLAY.md`),
and raw captures under `bin/` of the machine that took them. PR #218 continues this work: it
replaces the material resolve and its G-buffer with one visibility shading pass in compute.

## Outcome and budget

Ship one renderer that sustains 60 real frames per second in Hadal at Medium on a fanless M4 Air,
keeps image quality and also improves Vulkan. Dreamscape is the second workload. Engine changes stay
generic.

- **Scale.** For 1440×900 output, at least 67% linear (965×603), TAA and hardware rays. Lower scales
  only diagnose cost, unless the source still covers a full 1080p image of a larger output. The
  dynamic resolution controller enforces this floor.
- **Budget.** 15 ms of GPU, which leaves headroom, and frame p95 and p99 within 16.67 ms.

Where it stood at 25d42157d, before PR #218:

| Workload | Result | Verdict |
| --- | --- | --- |
| M4, Hadal helm, 67%, last 600 s, no cap | 67.2 FPS, GPU 14.88 ms, p95 16.98, p99 18.92; 7.2% of frames late | Average met; p95 and p99 not |
| Same, 60 FPS cap | 58.34 FPS, GPU p95 20.40 ms; 1.16% of intervals over 25 ms | Not met |
| M4, Dreamscape, native Medium | GPU 42 to 45 ms | Far from budget |
| RTX 3070, Hadal helm, 67%, last 180 s | 304 FPS, slowest interval 5.64 ms | Met |

With the cap, every interval over 25 ms fell in a second with the GPU clock below 925 MHz. That is a
correlation: why the clock varies more with the cap is not established. PR #218 reports its own
numbers on another workload; they do not replace the sustained run.

## Decisions

- **Derive work from the view.** Visible materials, tile coverage and declared uses choose
  pipelines, targets and prewarming. An author never classifies a scene. Keep a specialized path
  only if its gain pays for dispatch, storage, compilation and maintenance.
- **Materials.** One material description and one evaluation. Classify occupied 8×8 tiles; being in
  the frustum does not prove a material is seen.
- **Frame graph.** Lifetimes and transient memory come from who writes and reads. A visible decal
  can need a target the base materials omit.
- **Lights.** Exact lists for cells that fit, shared with glass and probe hits, on a grid of the
  world, not of the camera: off-grid lighting cost more than the smaller grid saved.
- **Water and glass.** One layer holds the nearest glass; what overlaps behind it filters forward,
  and blends that let no light through are forward too. Water declared by its plugin takes a single
  layer of its own, whatever its waves, ordered with the glass at each pixel. Each pixel keeps its
  own surface response even where probe light is shared at 2×2. No SSR.
- **Shadows.** Cull by receiver tiles and by the finer sun rings. A cache of the moving sun atlas
  could skip only about 1% of raster triangles.
- **Reconstruction.** TAA is the default and the reference. MetalFX won its own pass and still did
  not give a faster frame. A technique that fails shows only completed output.
- **Metal** records serial encoders with tracked resources; Vulkan keeps explicit barriers.
- **Ray structures.** Refit the top level while its members stay the same, rebuild otherwise.
- **Startup.** Pipelines seen before are queued earlier. A shorter queue does not prove earlier
  complete images: measure those.

Tried and rejected, so do not repeat without new evidence:

- A shortcut for a single flat water sheet: no frame of the game qualified.
- Packing the vertices of the resolve to spill less: it changed colors and normals on Metal.
- Expanding the evaluation of the three corners, and unrolling the TAA filter: both changed values.
- Sharing decoded normals in contact: more shared memory and no gain on M4.
- Splitting plain rows, smaller triangle lists, and sparse texture feedback per tile, which missed
  small surfaces.
- Fusing the lighting and transmission dispatches of glass was slower than separate ones. PR #218
  joins them in another form; compare whole frames before keeping it.
- Drawing the tonemap and the UI straight into the image of the window. On M6 the copy it would save
  (`present_blit`) takes 0.020 ms at 1440x900, 0.030 at 1080p and 0.109 at 4K. It needs a second set
  of UI, debug and Post pipelines in BGRA8, and `renderer_capture` reads the image it leaves out.
- Declaring that a Blend node draws only in front of the water. `water over` never asks for the wet
  copies: particles that read `Water_Depth` do, and those of the raft are under the water. They say
  where they are (`Node_Desc.box`) and ask only while that lies behind the water.

## Open items

1. **Sustained acceptance.** Repeat the ten-minute paced run on M4 with PR #218 and with real
   present intervals. Everything so far was headless and says nothing about display cadence.
2. **The capped run.** Find why the GPU clock varies more with the cap, or get enough headroom to
   survive it.
3. **Visual gate.** Six water views of the demo failed both HDR-FLIP limits on Vulkan against
   c19aa65cf (`raft_above`, `raft_under`, `raft_waterline`, `raft_dry_room`, `raft_swell`,
   `raft_storm`). Issue #190 tracks the gate; thresholds and references are unchanged.
4. **Dreamscape on M4.** Foliage shadows, swaying trees, overdraw and alpha tests, each on its own.
   Try far forms and cutoff distances for the trees, and shadow reuse with its invalidation counted.
5. **CPU in `ray structures`.** `pose_traced` walks the batch rows on every check, about 3 ms a
   frame on M4 in Dreamscape. The lookup needs an index or a cached answer.
6. **Heavy native glass and water.** The surface camera spends most of its frame there on M4. Split
   copies, layers, probes and transmission before changing more.
7. **Fog and particles.** Try a single traversal for shadowed and open lamps, then a lit volume
   shared by fog and particles. Check smoke behind walls.
8. **Presentation.** Compare TAA, FSR and MetalFX at equal output and quality, in motion, on real
   refresh rates, and exercise resizes from 900p to 4K. Keep generated frames apart.
9. **Startup and builds.** The longest cold driver call still takes about 13 s. The first edit of a
   plugin costs about twice what it did, because it splits a group of libraries.
10. **Two Metal tests that failed on their controls:**
    `rhi_halves_of_a_shader_are_half_or_float_as_the_device_runs_them` (exact comparison of halves)
    and `the_surface_reflects_as_fresnel_says` (0.00013 off, tolerance 0.0001). Tolerances are
    unchanged.

**Conditional: sampled lights.** Only if a dense cluster of lights is what misses the budget after
all the above. Keep the dominant lights exact, draw the rest from disjoint ids with positive
probability, never sample a group and its children, and add no denoiser, shadow ray or author
setting. It must beat the best deterministic option, selection included, without grain or seams
between both paths.

**External comparison.** The owner cancelled the graphical comparison with Unreal, so there is no
result against other engines and none may be claimed. Update the reference sources and record their
commit before citing them. Reused code goes in the notices.

## Verification protocol

1. **Conditions.** One GPU job per machine and no compiling meanwhile. Same content, camera,
   quality, scale, ticks and warm-up. Reject pending work, dropped ticks, validation while timing
   and different thermal states. The same thermal label does not mean the same GPU clock: sample it.
2. **Hadal.** Moored cabin, then power, helm, 218 dive ticks and 60 of release, stepped alike in
   both arms. Apart, the fixed cameras *dive*, (6,20,−2) toward (0,17,−2), and *surface*, (5,29,−12)
   toward (0,24,−15), with a vertical field of view of 67.036 degrees.
3. **Dreamscape** tower and meadow, still and in motion, then demo controls and dense lights.
4. **Deciding.** Alternate base and candidate in at least three pairs of 300 frames after settling.
   Report GPU, CPU, p50, p95, p99, late frames, longest burst, peak memory and matched images. Use
   whole-frame timing for totals and pass markers only to locate cost: markers serialize work on
   Metal. Never add savings of different views, passes or experiments.
5. **Keeping.** A repeatable gain in the whole frame without loss elsewhere, or equal results with
   less code. Remove experimental switches and record what was rejected. Validate Metal and Vulkan.
6. **Claiming sustained 60.** Paced standalone play for at least ten minutes on M4, with the last
   minutes apart: GPU within 15 ms, frame p95 and p99 within 16.67 ms, and actual present intervals,
   missed refreshes and bursts, at a reported scale. Short captures only qualify candidates.
