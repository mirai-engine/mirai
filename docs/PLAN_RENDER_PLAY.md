# Sustained gameplay rendering and iteration

Active plan. Base f527e5fb4, following the render and build investigation at 5a47c3c6d.
The December 19 study covered ten areas on a fanless M4 Air and an ASUS with an RTX 3070.
The checkpoints below distinguish short dev captures, sustained play and proposals.
The original audit, raw captures and derived tables are local under bin/render-diagnosis/opus60.

## Outcome and budget

The last renderer change in this comparison is 25d42157d. At the helm the M4 Air
exceeded 60 FPS over every 20 s segment of the last ten minutes without a cap.
With the 60 FPS cap the same test averaged 58.34 FPS. Both runs had long frames.
The display cadence and the sustained 60 Hz acceptance test remain open.
The cameras in Dreamscape cost more than the frame budget on this Mac at native size.
On the RTX 3070 the final three minutes of uncapped gameplay had no interval over
16.67 ms. The headless comparisons measure work on each device, with no display
or generated frames. They give no ranking against other engines.

See [matched gameplay](#matched-sustained-gameplay),
[Dreamscape](#dreamscape-and-reconstruction) and [the demo against main](#the-demo-against-main)
for the three different comparisons. The original estimates below predate these measurements.

Ship one renderer that sustains 60 real frames per second in Hadal at Medium on M4, preserves
image quality and also improves Vulkan. Measure Dreamscape as a second workload. Keep engine
changes generic. Leave game-specific content and the Unreal comparison in separate projects.

For 1440×900 output, require at least 67% linear scale (965×603), TAA and hardware rays.
The existing 40% and 50% runs diagnose cost only. They do not meet the quality requirement.
Evaluate lower percentages separately when upscaling a full 1080p image to a larger output
such as 4K. Record actual input and output dimensions. Keep the fixed-scale test separate
from dynamic resolution, display pacing and frame generation. This is an acceptance criterion.
The controller now enforces this floor across window views. Explicit smaller targets draw in full.

| Baseline | Mean GPU ms | Frame p95 ms | Late frames | Mean reduction to 15 ms |
|---|---:|---:|---:|---:|
| M4 cabin, 67% | 22.51 | 23.09 | 178/180 | 7.51 ms |
| M4 pilot, 67% | 25.58 | 26.61 | 178/180 | 10.58 ms |
| M4 pilot, 50% | 20.13 | 21.21 | 142/144 | 5.13 ms |
| M4 pilot, 40%, Fair | 17.56 | 18.27 | 137/144 | 2.56 ms |
| RTX pilot, 67%, first and repeat | 9.63 / 6.38 | 10.00 / 6.62 | 0/180 and 0/144 | Within budget |

The original pilot was 8.91 ms over 16.67 ms on the GPU. Its CPU mean was 5.71 ms.
Low at 360×225 still had two late frames in 180. A fixed camera, a pause, a cool average
or the reciprocal of GPU time cannot establish sustained performance.

| Native Medium Edit | Old M4 GPU ms | New M4 GPU ms | Old RTX GPU ms | New RTX GPU ms |
|---|---:|---:|---:|---:|
| Dive | 37.46 | 28.85 | 9.15 | 5.78 |
| Surface | 62.22 | 47.25 | 12.53 | 10.02 |

Different sessions and revisions. Surface on M4 was Fair. No original active Play pair exists.
Never add estimated savings across views or nested passes. A marker includes adjacent work.
Metal timestamps can split encoders. Use frame totals and compare against repeat noise.

## Decisions at integration

The original estimates in sections 0–8 describe hypotheses. The results below govern the branch.

| Area | Retained | Evidence or limit |
|---|---|---|
| Materials | Select targets per view and classify occupied 8×8 tiles by material. Keep one material evaluation. | A coat or directional finish can change part of the screen. Frustum visibility alone does not prove occlusion. See Material work at the pixel. |
| Frame graph | Derive attachment lifetimes, nested reserves, glass storage and decal work from writers and readers. | A visible decal with emission can require a target that the base materials omit. The graph owns transient placement. Pass implementations still issue draws and dispatches. |
| Lighting | Use the exact list for cells that fit. Share lists with glass and probe hits. Fuse compatible direct filtering and shading. | Most pilot receivers have few lights. With lamps off the short pilot still exceeded the GPU target. The stochastic proposal stays conditional. |
| Water | Keep front and overlapping layers, filtered sun maps, shared probe reads and per-pixel response. | A forced single sheet won in isolation. The shortcut had no eligible normal sample in the test. General lighting and transmission were faster as separate passes. |
| Shadows | Cull by receiver tiles and the finer sun rings. Bound wind and bending separately. | Skip depth and air marks when the boxes cover every square. The tested cache could reuse 1.08% of raster triangles in motion. |
| Reconstruction | Share inputs, treat failed plugin outputs as unusable and enforce the automatic floor. | TAA remains the reference. Compare the whole frame for MetalFX and FSR. |
| Startup | Queue observed pipelines earlier and reuse compiler artifacts. | A smaller compile queue alone does not prove earlier complete images. See Build and startup measurements. |
| Gameplay | Refit compatible TLAS builds and emit a changed interpolated transform once. | Rebuild if membership changes. The simulation, object count and input route are part of the measurement. |

## Matched sustained gameplay

Both builds run the same fixed-tick steering and thrust in the standalone dev player.
After approaching the dock, the pilot follows elapsed time at about 8 m/s. A private
measurement patch records elapsed intervals, simulation ticks and retired GPU frame IDs.
The base is 05d19a7e0 with the same whole-frame clock. Each build uses fresh project
outputs, hardware rays, TAA, Medium and fixed 965×603 into 1440×900. Neither enables
frame generation or waits for presentation. Setting MIRAI_GPU_INDEX to 35 selects Medium
on both machines. This overrides the quality class on the RTX. The player ignores local
preferences and fixes render scale. Each comparison uses equal time at the end
of the runs, so a faster build contributes more frames. Times are in milliseconds.

| Device, tail | Revision | Frames | FPS | GPU mean | Wall p95 | Wall p99 | Wall over 16.67 | Longest burst |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| M4, 600 s | 05d19a7e0 | 22,543 | 37.57 | 26.52 | 30.56 | 33.16 | 22,528 | 4,254 |
| M4, 600 s | f9323803a | 39,823 | 66.37 | 15.07 | 17.65 | 20.08 | 4,446 | 108 |
| M4, 600 s | 25d42157d | 40,323 | 67.20 | 14.88 | 16.98 | 18.92 | 2,904 | 95 |
| RTX 3070, 180 s | 05d19a7e0 | 38,036 | 211.31 | 4.72 | 5.28 | 5.46 | 0 | 0 |
| RTX 3070, 180 s | f9323803a | 54,598 | 303.32 | 3.28 | 3.62 | 3.76 | 0 | 0 |
| RTX 3070, 180 s | 25d42157d | 54,801 | 304.45 | 3.27 | 3.61 | 3.75 | 0 | 0 |

To reconstruct the timing base 05d19a7e0, apply the change in a537ef561 to
c19aa65cf. On Metal also apply the changes to rhi/metal_device.odin and
rhi/metal_timing_test.odin from 3b63777f8. Git patch IDs match the respective
measurement patches. This isolates the later optimizations and differs from
the main branch used for the native demo comparison.

At 25d42157d the M4 measured 73,800 draws over 1,091.69 s after warm-up. The
last 600 s ran at 60 simulation ticks per second. The slowest of the thirty
non-overlapping 20 s segments averaged 62.97 FPS. Checking every possible start
frame changes the picture at shorter timescales. The slowest 600 consecutive
draws took 9.79 s (61.26 FPS), but the slowest 60 took 1.36 s (44.17 FPS).
The longest run above the 16.67 ms interval was 95 draws over 2.01 s.
Of 40,323 wall intervals, 2,904 (7.20%) exceeded 16.67 ms and seven exceeded
25 ms. The slowest took 30.59 ms. The GPU exceeded 15 ms on 15,619 frames and
16.67 ms on 2,731.
GPU p95 was 16.93 ms and GPU p99 was 18.86 ms. The one-second samples averaged
1,071 MHz, 73.8 °C and 99.98% GPU activity. The RTX recorded 65,400 draws over
214.87 s. In the final 180 s its slowest interval took 5.64 ms.

At the default 60 FPS limit the same game measured 42,000 draws after warm-up.
In the last 600 s it advanced 60.000 simulation ticks per second but drew 35,003
frames (58.34 FPS). GPU mean was 14.15 ms and GPU p95 was 20.40 ms. Wall p95
was 20.32 ms and p99 was 25.36 ms. The wait is part of each interval. Count
intervals longer than 25 ms separately from small variations around 16.67 ms.
There were 406 (1.16%), including a run of 47 in 1.63 s. Every one of the 406
had a retired GPU span longer than 16.67 ms. GPU results arrived three frames late.

Across these 35,003 intervals the elapsed time exceeded one 60 Hz budget per draw
by a net 16.63 s. The 1,923 intervals longer than 20 ms accounted for 13.15 s of
that difference (79.1%). Of those intervals, 1,922 also reported GPU spans above
16.67 ms. The comparison uses the GPU work retired in each interval. Submission
and retirement are different events.

| M4, last 600 s | Uncapped | Capped |
|---|---:|---:|
| Wall intervals above 25 ms | 7 | 406 |
| Intervals above 25 ms in complete seconds below 800 MHz | 5 | 360 |
| Complete seconds below 800 MHz | 2 | 35 |
| Mean sampled GPU frequency, MHz | 1,071 | 1,148 |
| Standard deviation of GPU frequency in complete seconds, MHz | 65 | 189 |
| Mean sampled GPU activity | 99.98% | 88.84% |
| Mean sampled GPU temperature, °C | 73.8 | 74.1 |

The two recordings both reported Fair. Complete seconds cover 40,253 and 34,942
draws. All 406 long capped intervals occurred in samples below 925 MHz. In the
35 capped samples below 800 MHz, GPU activity averaged 99.8%. The one-second
samples show a correlation with clock variation. They cannot establish why the
frequency changed or measure a display interval.

The next measurements describe earlier builds. Clock variation can change the
result by more than the cost of the last code change. Use the alternating comparison
for the effect of the vertex work on its own.

At f9323803a the M4 ran 43,800 measured draws in 643.89 s. The last 600 s missed
the 15 ms GPU goal in 20,188 frames. One-second macmon samples on the two M4 runs
averaged 1,055 and 1,067 MHz, 73.4 and 75.1 °C and over 99.8% GPU activity. Two long
wall intervals in the M4 base coincide with gaps in the sampling log. All wall intervals
remain in the results. The headless test measures throughput. It cannot show display cadence.
At the faster checkpoint 11.16% of M4 draws still exceeded the 60 Hz interval, even though
the ten-minute average was above 60 FPS. The simulation ran at 60 Hz.

At 8199fad60 the last 600 s averaged 62.21 FPS, with 9,470 of 37,324 intervals
over budget. The GPU averaged 1,024 MHz. The shadow receiver change alone saved
about 0.15 ms in the independent alternating test below. Different clock speeds account
for part of the difference between the long runs. A matching thermal label alone does
not control for GPU speed. The scripted steering and the TAA scale stayed fixed.

At f9323803a after 120 s, 3,855 GPU frames exceeded 16.67 ms. Of those, 99.6% were
in seconds below the median GPU frequency of 1,078 MHz. Those seconds contained 47.9%
of all frames in the sample. Scaling per-frame GPU time by the frequency of its second
as in the earlier study gives a p95 of 16.06 ms at that median and 18.16 ms at the
tenth percentile of 953 MHz. The latter would need about 8.2% less work to fit 16.67 ms.
These are estimates. The runs did not alter any device frequency or thermal setting.

A second M4 run at f9323803a kept the 60 FPS player limit. In the last 600 s it
advanced 60.001 simulation ticks per second but drew 34,845 frames (58.08 FPS).
GPU mean was 14.35 ms. Wall p95 was 20.85 ms and p99 was 25.65 ms. At a paced limit,
small variations around 16.67 ms include the wait, so count intervals over 25 ms
separately. There were 448 (1.29%), compared with 30 (0.08%) without the limit.
All 448 had a retired GPU span over 16.67 ms. The longest burst lasted 28 frames.

The standard deviation of one-second GPU frequency rose from 91 to 200 MHz with the
limit. Of the 448 intervals over 25 ms, 446 fell within complete sampling periods.
All 446 occurred below 1,050 MHz, including 377 below 800 MHz at 99.88% mean GPU
activity for that band. This association does not isolate the cause. Both runs were
headless, so neither counts missed display refreshes.

A Vulkan check compared the 20 demo views to c19aa65cf at 67%. At 0ce735912 with
the serial Metal cleanup, cost, stability and luminance passed. Both HDR-FLIP limits
failed on raft_above, raft_under, raft_waterline, raft_dry_room, raft_swell and raft_storm.
The visual gate remains open in issue #190. The thresholds and references are unchanged.

Two Metal checks also failed on their controls during integration.
`rhi_halves_of_a_shader_are_half_or_float_as_the_device_runs_them` failed the
exact half-precision comparison. `the_surface_reflects_as_fresnel_says` measured
0.99986744 where total reflection gives 1. The 0.00013256 error exceeded its
0.0001 tolerance. Their tolerances remain unchanged.

At 2e2f9f369 the visible translucent entries supply the upper bound for indirect draws
and whether any layer needs diffuse back lighting. Draws get the current cursor as
their base while writing their rows. This removes three CPU walks of the visible list.
A two-layer visibility test changes which programs the camera sees. No isolated time
saving is claimed for that simplification. All 34 glass GPU tests passed on both
devices under validation. On Vulkan the nine Hadal scenarios and eight demo views
at 67% against 8199fad60 also passed.

## Isolated changes in the moving standalone player

The standalone cockpit activates three materials with emission maps. These moved the view
off the simple resolve even though the panels needed no normal or property textures. The
simple shader now accepts emission with its own coordinates. A GPU test verifies that the
renderer selected that pipeline and wrote the expected UV1 emission. No pipeline was added.

Two separate experiments alternate choices by frame number. One out of every 23 frames
has pass markers. Whole-frame GPU means omit those frames and their two neighbors on each
side. Each group visits both choices in both orders. The markers include synchronization.

| Work in the pilot | M4 ms | RTX 3070 ms | Groups favoring the change |
|---|---:|---:|---|
| Resolve with the panels, mean | 2.342 → 1.841 | 0.274 → 0.242 | 18/18 and 50/50 |
| Whole GPU frame, same test | 16.224 → 15.855 | 3.379 → 3.365 | 13/18 and 38/50 |
| Nearest glass points including the copy, median paired difference | −0.114 | −0.016 | 14/14 and 38/39 |

The first experiment uses 144 draws per choice before switching, with 3,888 ordinary GPU
frames per arm on M4 and 10,800 on RTX. A control without the panels changed sign with
order on M4. Its median paired difference was −0.016 ms over 32 complete groups.

In a medium, the deeper snapshot can cover the entire scene. Only rows within the nearest
glass bounds can then change. The nearer copy keeps all other rows, including at coarser
mip levels. It still copies the full input when it lacks that earlier snapshot. In a
four-way test with a separate contact change, the copy saved 0.12 ms on average across
M4 GPU frames and won 9/14 groups. Both GPUs matched every mip, coverage and final color
byte for byte at 96×64, 127×101 and 257×143 across five cases. Sharing decoded normals
in contact used 14,440 instead of 8,664 bytes per group and did not help on M4.

TAA converts one distance per shared slot and remembers the nearest slot in the original
tap order. This reduces depth conversions from 11.66 to 2.03 million at 1440×900 output.
Its marker went from 1.26 to 1.19 ms on M4 and 0.201 to 0.199 ms on RTX. On each device,
80 frames at 128×96 output matched all 4,915,200 half words of history and sample counts
at each of 67% and native. Unrolling the filter changed low bits and was left out.

In a separate Metal frame of bdca00791 at the helm, all 225 compiled stages matched
the sources from the packaged project. The command buffer used 108 stages. The sparse
resolve for simple paint with feedback off used 96 temporary registers, 704 spilled
bytes and 3,793 instructions. The corresponding earlier simple variant in 97a98efc3 had
96, 720 and 3,738. The new variant can also handle emission. TAA moved from 83 temporary
registers to 81 and from 1,215 to 1,206 instructions with zero spill in either version.
The two shade variants still used 96 temporary registers and spilled 96 and 192 bytes.
The trace establishes compiled resource use. It does not measure live occupancy.

At 25d42157d the resolve reads each corner's previous local position with its current
vertex. It retains the mesh attributes, world position, rest position and previous local
position until the barycentric weights are available. Previous transforms and wind still
apply per corner. Position-only draws need no previous pose. This changes neither the
material representation nor the shader variants.

| Active Metal variant at the helm | Temporary registers | Spilled bytes | Instructions |
|---|---:|---:|---:|
| Paint with emission, quiet | 96 → 96 | 704 → 656 | 3,793 → 3,637 |
| Terrain layers, quiet | 96 → 96 | 944 → 880 | 6,406 → 6,272 |

All 225 stages in the new trace matched the build. In the alternating pilot test, the
median paired resolve difference was −0.056 ms on M4 (13 of 23 groups faster) and
−0.008 ms on RTX (73 of 73). For the whole GPU frame it was +0.078 ms and −0.012 ms
(9 of 23 and 46 of 73 groups faster). These pairs do not establish a whole-frame gain.
Each GPU reproduced 224 target readbacks from separate builds, across two material layouts,
decals on and off, eight turns with object and camera motion and seven images per turn.
The test with simultaneous instance and vertex motion fails if the previous local
position is transformed by the current matrix. The shader and GPU checks passed with
the previous matrix, including 39 GPU tests on each device. All nine Hadal scenarios
passed. Eight Vulkan demo views at 67% passed against 2e2f9f369. The showcase view
required an isolated repeat for cost.

Another packing reduced Metal spills to 240 bytes and saved 0.338 ms on the resolve
marker. It changed color, normal, emission and motion values on Metal. The same inputs
on Vulkan matched. A control replay on Metal also matched. Keep the exact representation.

Eight demo views on Vulkan passed against ae2101496 at 67%, including main_vitral,
raft_under, raft_waterline, raft_dry_room and raft_swell. All nine Hadal scenarios
and the scene check passed. This comparison isolates the three changes since ae2101496.
It does not resolve the earlier differences against c19aa65cf.

### Where the time went during navigation

The alternating resolve experiment on f9323803a recorded a separate marker sample
every 23rd draw. The table uses 276 M4 and 876 RTX samples with the selected
vertex change active, outside the transitions. Each sample includes all invocations
of the named work. Sort samples by the sum of markers. The last column compares
each group's mean in the slowest and fastest quarters on M4.

| Marked work | M4 median ms | M4 p95 ms | RTX median ms | RTX p95 ms | M4 slow minus fast ms |
|---|---:|---:|---:|---:|---:|
| Glass and transparency | 2.345 | 2.748 | 0.501 | 0.549 | +0.259 |
| Fog | 1.819 | 2.238 | 0.467 | 0.509 | +0.280 |
| Indirect lighting | 1.766 | 2.142 | 0.368 | 0.677 | +0.338 |
| Material resolve | 1.647 | 2.245 | 0.231 | 0.271 | +0.527 |
| Shading | 1.543 | 2.055 | 0.254 | 0.307 | +0.446 |
| TAA | 1.194 | 1.445 | 0.202 | 0.205 | +0.170 |
| Contact | 1.129 | 1.410 | 0.219 | 0.234 | +0.292 |
| Shadow maps | 0.898 | 1.149 | 0.219 | 0.257 | +0.331 |
| Light lists and direct | 0.758 | 0.971 | 0.113 | 0.165 | +0.150 |
| Visibility | 0.602 | 0.768 | 0.260 | 0.280 | +0.235 |
| Water sheet, band and caustics | 0.250 | 0.308 | 0.076 | 0.095 | +0.042 |

The glass group includes every glass and translucent marker, including scene copies.
Water surfaces also contribute to this group. Fog over glass belongs to fog.
The direct group includes light lists, sun visibility and spreading. The indirect group
includes every DDGI pass. The resolve and shading markers grew the most on M4
between the two quarters. The largest increase on RTX was in DDGI (+0.229 ms).
These differences include scheduler effects. Profiling can serialize work and the
medians cannot be summed to reconstruct the unmarked frame.

## Matched fixed views in Hadal

Three pairs of 300 frames each use the same render settings as the pilot. The editor
runs headless at a fixed camera. Dive looks from (6, 20, −2) at (0, 17, −2). Surface looks
from (5, 29, −12) at (0, 24, −15). Both use 67.03606 degrees of vertical field of view.
The base is 05d19a7e0 with the whole-frame timer on Metal. The comparison uses 77d7d8954
on Metal and 0ce735912 with the serial Metal cleanup on Vulkan. Compare within a device.

| Device, view | Base GPU means (ms) | New GPU means (ms) | Median GPU | Glass markers | Fog markers | Caustics marker |
|---|---|---|---|---|---|---|
| M4, dive | 16.275, 19.031, 18.199 | 11.261, 12.586, 18.814 | 18.199 → 12.586 | 1.669 → 1.234 | 2.144 → 1.498 | 0.803 → 0.142 |
| M4, surface | 21.937, 25.851, 31.41 | 14.806, 16.683, 22.581 | 25.851 → 16.683 | 8.268 → 4.992 | 1.795 → 1.221 | 0.849 → 0.137 |
| RTX 3070, dive | 3.964, 3.964, 3.984 | 3.1, 3.062, 3.073 | 3.964 → 3.073 | 0.293 → 0.258 | 0.631 → 0.505 | 0.132 → 0.064 |
| RTX 3070, surface | 5.235, 5.228, 5.262 | 4.017, 3.922, 4.48 | 5.235 → 4.017 | 1.33 → 1.063 | 0.531 → 0.471 | 0.132 → 0.064 |

The last three columns are medians of independent per-pass captures, in ms. Glass includes
the passes named glass, including the scene copy, and fog includes all fog passes. Water
contributes to glass. Do not add the marker totals to the whole-frame timings. All M4
captures apart from the first base dive reported Fair. The third M4 dive was slower on
the newer build. The surface result on M4 still exceeds 16.67 ms in two of three runs.

## Ray geometry, sunlight and texture sampling on the moving route

The earlier bdca00791 run averaged 62.89 FPS and 15.90 ms of GPU time over the
last ten minutes. Its GPU averaged 1,033 MHz. Of 37,734 intervals, 8,871 were late.
The 8199fad60 result was close and slightly slower. The three focused tests below
do not establish a speedup for the group.

On 8199fad60 after 120 s, 8,831 GPU frames exceeded 16.67 ms. Multiplying a frame time
by the mean GPU frequency over the corresponding second gives a rough work estimate.
At a fixed 1,045 MHz, the median frequency in that period, that model gives 4,331 late
frames, p95 of 16.94 ms and p99 of 17.51 ms. At 928 MHz, the tenth percentile, p95 is
19.08 ms and p99 is 19.71 ms. That would require about 13% less work for p95 to meet
16.67 ms. These estimates cannot separate changes within a second or predict a paced
window with GPU idle time. No clock or thermal setting was changed.

With an unchanged native acceleration structure table, a mesh can switch between
two already built ray detail levels without changing the set of active instances.
The renderer passes the selected geometry to the GPU every time. It can now refit the
top-level structure for the same ordered members. A GPU test alternates between two
levels on a live instance and checks actual ray hits against a full rebuild.

| Device | Full builds before and after | Mean TLAS marker (ms) | Mean whole GPU (ms) | Whole GPU frames above 16.67 ms |
|---|---|---|---|---|
| M4 | 990 → 126 of 6,348 | 0.222 → 0.126 | 15.369 → 15.426 | 544 → 707 of 4,968 |
| RTX 3070 | 718 → 262 of 20,148 | 0.041 → 0.039 | 3.346 → 3.342 | 0 of 15,768 |

The pairs alternate in groups of four blocks, each block lasting 144 draws. Build counts
include marked frames. Whole-frame samples omit the markers and two neighbors on each side.
The TLAS marker improved in 20 of 23 groups on M4. There was no clear whole-frame win.

When the sun uses maps and no tile needs local shadow samples, the two spread passes
leave the local term in place. In a four-way test with a separate experiment on moving
vertices the median paired change in this marker was −0.022 ms on M4 (9 of 14 groups)
and −0.006 ms on RTX (38 of 38). The M4 frame improved in only 7 groups. The vertex
experiment showed no consistent benefit across the two devices and was omitted.

In the pilot, one of 161 textures asked for mip feedback. Its source had just one level.
A source with no finer or coarser level can use the quiet material shader every frame.
A single resident mip of a larger chain still needs feedback. The GPU fixture checks both
cases, removal with reads in flight, capture, and reuse of the same handle.

A separate 13-group Metal comparison on 8199fad60 switched between recording for all 161
slots and none. Mean resolve went from 1.434 to 1.304 ms and GPU time from 11.708 to
11.458 ms across 2,808 whole frames per arm. Nine groups favored skipping the work.
The GPU averaged 1,394 MHz during this short test. Use the long run for sustained speed.

At 8199fad60 the eight Vulkan views above passed against bdca00791 at 67%. The runner
repeated control after a cost outlier. The scene and all nine gameplay scenarios passed.
Both backends passed 15 tests of geometry and batches, the direct tile comparison,
seven texture feedback tests and eight host texture tests under validation.

## Measurements of work skipped in the pilot and the meadow

These are independent experiments on top of 0ce735912. The experiments with pass
markers and paired frame captures have different costs. Do not add their savings.

- Metal records a serial compute encoder and uses tracked resources. At 47860851b
  the same 33 encoders issued zero explicit barriers in place of 169. Vulkan keeps
  its explicit barriers. Three pairs of 300-frame pilot runs changed median GPU time
  from 16.78 to 16.33 ms and median CPU time from 5.29 to 4.92 ms. There was overlap
  between runs. A GPU test exercises indirect dispatch and overlapping heap images.
- The sun raster rejects triangles entirely within the filtered region of a finer map
  even when their cluster crosses both levels. At native Medium in Dreamscape the M4
  meadow shadow list and raster markers fell from 7.77 to 7.39 ms. In the tower they
  fell from 4.95 to 4.73 ms. On RTX the pairs were 1.29 to 1.24 and 0.70 to 0.68 ms.
  The M4 meadow GPU frame went from 47.93 to 47.18 ms and the tower from 44.07 to
  44.01 ms. At 67% in Hadal the pilot went from 18.13 to 17.95 ms. Each arm had
  four 300-frame samples. The GPU fixture puts two triangles in different rings
  of one cluster and checks the lists. The sun atlas is still redrawn each frame.
- With zero transmission at the maximum reflection distance, glass skips the probe
  lookup. Far fog skips sun evaluation with no transmitted sunlight. Four 300-frame
  captures for each combination gave 17.19 ms for neither, 16.83 for glass, 16.98
  for fog and 16.68 for both on M4. Median glass transmission time fell from 0.678
  to 0.206 ms and fog integration from 0.429 to 0.336 ms. The same GPU frame comparison
  on RTX went from 3.704 to 3.622 ms. These are warmed pilot measurements.
- Normalizing each ray length and squaring it once before the distance projection
  halves the shared ray values from 4 to 2 KiB. A fixture reads the projected atlas
  and checks the moment bounds before injecting controlled wall depths. Together with
  the glass and fog changes, all 40 saved texture readbacks matched byte for byte on
  each device. The far fog fixture also checks the sun behind a roof and in the open.

A separate diagnostic sampled pass markers every 23rd draw during real-time navigation.
After the first 600 draws the runs contained 365 samples on M4 and 1,357 on RTX. The marker
includes the barrier and indirect dispatch. It cannot isolate ray traversal inside a shader.
On M4, material resolve took a median 2.40 ms. It rose by 0.42 ms between the fastest and
slowest quarters of the GPU frames. Shading rose by 0.35 ms and contact by 0.22 ms.
Expanding the three corner evaluations cut the isolated resolve marker, but gave inconsistent
frame results and changed some color and normal values on Metal. The loop stays as it was.

A moving wall changes visibility for a lamp that casts shadows. A moving medium changes
transmission even for lamps without shadows. Keeping that distinction in the probe update
reduced mean DDGI trace from 0.666 to 0.564 ms on M4 and 0.231 to 0.181 ms on RTX. Mean
M4 frame intervals barely moved at 17.42 and 17.40 ms. The GPU ran at 1,033 and 1,014 MHz.
The RTX mean interval went from 3.54 to 3.49 ms. A separate upload partition for shadow
records left the RTX trace at 0.182 ms, so the chronological list stays intact.

## Paired gameplay checkpoint, December 20

Compare c19aa65cf plus the frame timer (05d19a7e0) with 036949ead. Both Metal
checkouts also use the non-overlapping frame clock of 3b63777f8. Each arm has three
360-frame captures at Medium, TAA, hardware rays and fixed 965×603 into 1440×900. The
headless dev editor advances Play at the same ticks, starting at 513 in the moored cabin
and 980 at the helm. M4 reported Fair throughout. The three pilot GPU means in the base
span 24.58 to 29.37 ms. Thermal state alone does not guarantee the same clock frequency.

GPU, CPU, elapsed and p95 are medians across runs in ms, from whole-frame profiling.
Late counts sum elapsed intervals over 16.667 ms out of 1,080. They describe throughput.
No display timing is available headless. Per-pass profiling changes scheduling on Metal.

| Scene | GPU | CPU | Elapsed | p95 | Late |
|---|---:|---:|---:|---:|---:|
| M4 cabin | 21.64 → 13.22 | 5.40 → 4.24 | 21.52 → 13.14 | 23.97 → 14.21 | 1074 → 21 |
| M4 helm | 28.93 → 16.24 | 6.45 → 5.11 | 28.77 → 16.15 | 31.86 → 16.86 | 1073 → 256 |
| M4 helm, lamps off | 26.83 → 16.75 | 7.13 → 5.83 | 26.56 → 16.66 | 30.51 → 17.83 | 1072 → 426 |
| RTX 3070 helm | 5.50 → 3.67 | 3.78 → 3.64 | 5.48 → 3.75 | 5.85 → 4.05 | 0 → 0 |

- The cabin and helm do different work. The pilot still misses the 15 ms GPU goal.
  Keep section 8 conditional. The sampled 62-lamp pilot had a longest list of 12, and
  lights off did not eliminate the shortfall. Exact short lists avoid stochastic artifacts.
- Frustum and layer tests now select material capabilities separately per view and batch.
  Off-camera rows can still be prewarmed. Occluded rows inside the frustum can still affect
  the choice. The mask of a nested view may need the wider parent attachment.
- The common visible paint case needs only base color and mask maps. The corresponding
  specialization reduced median resolve from 1.94 to 1.37 ms on M4 and 0.227 to 0.189 ms
  on RTX in a separate experiment. Opaque programs omit the standard fallback.
- Blended deformers with no ray consumers no longer maintain acceleration structures.
  Consecutive compatible hardware instance sets refit the TLAS. The M4 TLAS marker fell
  from 0.757 to 0.137 ms, the RTX marker from 0.180 to 0.039 ms. Incompatible sets rebuild.
- Controlled tests of one flat sheet saved 0.55 ms on M4. The predicate did not hold in
  any of the 30 normal samples. Keep the general peel for overlapping, moving surfaces.
  The combined light and transmission shader took longer than separate dispatches.
- The first pilot moved just 0.18 mm horizontally during 32 frames. None of 256 sun
  level pairs matched in full. In a still meadow 64 pairs matched on M4 and none on RTX.
  At 7.98 m/s on RTX, ten windows of 33 frames gave 615 unchanged transforms in 2,560
  pairs, all in the outer four levels. Checking cluster keys and dirty squares across
  those pairs would skip 0.97% of clusters and 1.08% of 44.43 million raster triangles.
  This only bounds a cache that requires the same transform and clean squares.
- Transparent boxes already marked all receiver squares on all eight levels in the 330
  frames. Skip the opaque and air dispatches in this case. Alternating 144-frame blocks
  in ABBA order cut the receiver marker by a median 0.148 ms on M4 (23/23 groups) and
  0.032 ms on RTX (73/73). GPU frames without markers were 0.200 and 0.031 ms faster
  by paired median, with improvements in 13/23 and 60/73 groups. A GPU test adds and
  removes the covering sheet and checks both the bits and the dispatch counts.
- Refracted light now lands at each receiver depth. In 120 consecutive water captures,
  frame-to-frame brightness RMS on the test field fell from 0.432 to 0.177 and the share
  changing by more than 0.5 fell from 21.64% to 2.05%. The RMS change on the rendered
  post fell from 5.76 to 3.18 code values. This measures temporal variation in one shot.

Measurements use separate samples for the frame, individual changes and images. Their
deltas cannot be added. Raw summaries are under bin/p3. Earlier baselines below describe
the revision and timing path in use at that point.

## Earlier sustained pilot checkpoint on Metal

At 99925ad9f a private dev build of Hadal flew a continuous turn near the dock at about
8 m/s. A fixed-tick input fixture starts the boat, dives, then applies the same steering
and thrust from tick 501. After the approach, the headless player follows real elapsed time
without presentation pacing. It records unsorted wall intervals and retired GPU frame IDs.
It discards the first 600 draws and allows two more submissions for the last GPU results.
Medium, TAA, hardware rays, 965×603 into 1440×900, no player overrides or dynamic scaling.

| Interval | Draws | Wall mean, ms | FPS | p95, ms | p99, ms | Over 16.67 ms | Longest burst |
|---|---:|---:|---:|---:|---:|---:|---:|
| 726.54 s | 43,800 | 16.588 | 60.29 | 19.47 | 21.39 | 23,372 | 593 |
| Last 180 s | 10,812 | 16.649 | 60.07 | 18.87 | 20.20 | 4,914 | 270 |

All 43,800 GPU samples retired. Mean, p95 and p99 were 16.58, 19.31 and 21.17 ms.
35,982 GPU frames exceeded 15 ms. The M4 went from Nominal to Fair by frame 3,000. It
averaged 83.15 FPS in the first measured 1,800 frames and 54.12 in the slowest such block.
The simulation ran at 60.001 Hz without dropped ticks or skipped draws. All 147 route
samples showed an active pilot, full hull and no pending loads.

The average crosses 60. The 15 ms GPU budget and the p95 and p99 goals remain unmet.
A headless run measures throughput. Actual display intervals require a presented run.
Raw samples and the harness diff are in bin/p3/motion02 and bin/p3/helm-motion.

## Material work at the pixel

The mixed-view experiment adds a directional finish on one strip of eight columns out of
64 across painted surfaces. The shader uses its existing coat response on tiles containing
only plain surfaces and coat, the general response when any pixel needs it, and the simple
response for tiles without layers. It shares the 8×8 classifier and its indirect buffer.
It adds no shader constant or user option. An entirely complex view showed no benefit.
The measured prototype tested mixed-layer coverage directly. In 97a98efc3 the third dispatch
also requires a potential coat-only writer. The synthetic shader varied a row across the screen
before this last guard existed. The GPU fixture uses separate real rows.

In four paired 300-frame captures on M4, the mixed test's median lighting marker fell from
2.645 to 2.040 ms and the median GPU frame from 19.448 to 18.631 ms. RTX lighting fell
from 0.359 to 0.297 ms in one sequence and regressed in another. This synthetic mixture
is independent of the unmodified pilot numbers. A GPU test compares the resulting image
and marks against the full evaluation and an explicit Direct reader.

Metal pipeline records match by shader source and constants. At 97a98efc3 all 219 stages
in the frame trace matched a file, 114 were used. These are compiler statistics for
specific variants. They do not measure lane occupancy or cycles lost to memory.

| M4 pilot kernel | Temporary registers | Spilled bytes, earlier → current | Instructions, earlier → current |
|---|---:|---:|---:|
| Lighting, coat | 96 | 304 → 192 | 15,244 → 6,469 |
| Lighting, simple | 96 | 144 → 96 | 12,064 → 5,684 |
| Standard paint resolve, quiet | 96 | 944 → 720 | 5,536 → 3,738 |
| Glass lighting points, hardware | 96 | 1,568 → 208 | 41,035 → 6,262 |
| Sun from maps on glass | 96 | 832 → 832 | 18,639 → 18,639 |

Earlier is ef2252ff9. The quiet pipeline omits texture feedback. That captured frame
ran the feedback version, with 720 bytes spilled and 3,823 instructions. Both quiet variants
were compiled. The TAA shader used 83 temporaries without spills. Caustics used 51 and
spilled none. No equivalent register count for Unreal on this M4 was established.

## Dreamscape and reconstruction

### Final native cameras

Use the same base and Metal timing change as the sustained route. Compare
05d19a7e0 with 25d42157d in the Dreamscape tower map. Use two cameras in headless
Edit mode at native 1440×900, Medium, hardware rays and a 58.72° field of view.
Start each camera with 960 steps, reapply the preset,
then run 480 steps, a 120-frame warm-up recording and another 180 steps.
Alternate the order over three pairs per device. The table gives medians of
three 300-frame captures per side. Late counts sum all three.

| Device and view | GPU ms | Frame p95 ms | Frame p99 ms | Main CPU ms | Resolve ms | Late / 900 |
|---|---:|---:|---:|---:|---:|---:|
| M4 meadow | 50.65 → 45.34 | 53.70 → 51.05 | 55.54 → 61.84 | 9.28 → 10.43 | 8.80 → 6.85 | 897 → 898 |
| M4 tower | 47.20 → 42.17 | 54.36 → 48.55 | 60.53 → 50.51 | 8.85 → 8.85 | 9.41 → 7.59 | 896 → 896 |
| RTX meadow | 8.96 → 7.97 | 9.46 → 8.44 | 9.69 → 8.64 | 2.54 → 2.88 | 1.39 → 1.10 | 1 → 0 |
| RTX tower | 8.41 → 7.84 | 9.78 → 9.02 | 10.14 → 9.29 | 2.18 → 2.49 | 1.88 → 1.57 | 0 → 0 |

All 12 pairs favored the new GPU time. The M4 still missed nearly every 60 Hz
interval. The meadow p99 rose in two of the three Metal pairs. Its longest
interval went from 63.55 to 96.50 ms and peak reported GPU memory from 3,404 to
3,550 MiB. The tower went from 67.27 to 59.87 ms and from 3,331 to 3,267 MiB.
The RTX peaks were 2,415 and 2,417 MiB across either camera.

All 48 captures matched the position and orientation of their assigned camera,
render size and quality. Each recorded 300 GPU frames. Resolve comes from
separate recordings with pass markers.
Streaming remained active. No recording reported pending assets, programs
or pipelines, but up to 25 texture requests were in flight at the start and two
at the end. Two Metal meadow captures on the branch began at 50,535 entities.
Every run ended at 50,550. All Metal whole-frame captures reported Fair. The
median of the three sampled mean GPU clocks went from 1,051 to 1,034 MHz in the meadow
and from 1,029 to 1,034 MHz at the tower. The clock windows use one-second samples
and approximate capture boundaries. The RTX reported no thermal state.

CPU time in `ray structures` increased in both cameras. Its main-thread
self time in the meadow and tower went from 0.068 to 2.715 ms and 0.073 to
2.535 ms on Metal. On Vulkan the two pairs were 0.043 to 0.410 ms and 0.041 to
0.399 ms. This zone includes compaction checks and pose processing. The GPU
limited 890 to 898 of 900 frames per case.

A separate probe timed the batch lookup in `pose_traced`. When all visible
individual users of a pose blend and the pose has no skin, the renderer scans
the batch rows to see if a batch also uses its vertices. Both cameras on both
devices recorded 118 such checks per frame. One 300-frame recording per camera
gave the following CPU costs. The outer zone includes the lookup.

| Device | Meadow lookup / outer ms | Tower lookup / outer ms |
|---|---:|---:|
| M4 | 3.171 / 3.697 | 2.928 / 3.416 |
| RTX | 0.369 / 0.398 | 0.356 / 0.385 |

The probe on Metal used a shorter, 600-step warm-up per view. Streaming was
still active and the meadow opened the sample with 50,499 entities. The extra zones
change the timing. They identify the work within the CPU zone but cannot predict a
frame saving. Both copies of the instrumentation were removed. The lookup remains.

### Earlier fixed cameras and flight

Dreamscape is a second workload. Its tower map has about 50,550 entities and a large
foliage population. These are medians of three 300-frame headless Edit captures per
view and revision at native 1440×900 Medium with hardware rays. The baseline is
05d19a7e0 with the same Metal frame clock. The candidates are d3aaa24df on Metal and
19bd7225a on Vulkan. These are paired comparisons within one machine. The resolve
marker comes from separate pass profiling. It cannot be subtracted from the frame.

| GPU and view | Whole GPU ms | Frame p95 ms | Frame p99 ms | Resolve ms | Late / 900 |
|---|---:|---:|---:|---:|---:|
| M4 meadow | 52.99 → 45.20 | 60.29 → 50.85 | 62.39 → 53.01 | 8.81 → 7.13 | 896 → 894 |
| M4 tower | 47.98 → 44.23 | 52.62 → 48.54 | 59.80 → 50.72 | 9.68 → 7.98 | 894 → 895 |
| RTX meadow | 8.92 → 8.06 | 9.54 → 8.53 | 9.78 → 8.68 | 1.39 → 1.10 | 0 → 0 |
| RTX tower | 8.43 → 7.86 | 9.93 → 9.06 | 10.23 → 9.34 | 1.88 → 1.54 | 1 → 0 |

All six M4 view pairs improved in GPU time. Power samples at one second intervals
show different frequencies despite the same Fair thermal state. Median GPU frequency
across captures was 988 → 1,054 MHz in the meadow and 1,006 → 1,004 MHz at the tower.
Attribute no exact fraction of the saving to any one change. The positions of the
sampling windows are approximate. The final texture feedback reports had zero to two
outstanding requests, with no pending assets, programs or pipelines. Both native views
remain well outside the frame budget on this Mac.

A separate 300-frame flight in each view advanced the camera at 60 Hz with fixed input.
The sampled camera poses matched across the six Vulkan sessions. Endpoints were 72.5 m
apart. At 97a98efc3 with visible decal selection, against 05d19a7e0, median GPU time
fell from 7.70 to 7.07 ms in the meadow and from 9.48 to 8.62 ms at the tower. The tower
frame p95 rose from 11.86 to 12.23 ms. Both sides missed three of 900 tower intervals.
The meadow missed none. Streaming remained active with up to eight texture requests.
The flight totals include one break between two batches of 150 input events.

For the Hadal helm at 67%, three 300-frame Play captures per method gave the following
medians. The first Metal TAA run was Nominal and the others were Fair. No clock samples
accompany these timings. The short test measures cost and checks that the paths ran.
It cannot establish temporal quality during motion.

| GPU and method | Temporal marker ms | Whole GPU ms | Frame p95 ms | Late / 900 |
|---|---:|---:|---:|---:|
| M4 TAA | 1.36 | 17.14 | 18.07 | 524 |
| M4 MetalFX | 0.58 | 18.82 | 20.40 | 588 |
| M4 FSR 3.1 | 2.86 | 18.69 | 19.69 | 611 |
| RTX TAA | 0.20 | 3.71 | 3.95 | 0 |
| RTX FSR 3.1 | 0.42 | 3.94 | 4.22 | 0 |

Keep TAA as the default. MetalFX won its marker. That alone did not predict a faster
frame. The raw summaries are in bin/p3/close-data.json and bin/p3/grove-power.json.

## The demo against main

The native water control runs the dev benchmark in headless editors. Use
`raft_oceanography/raft_swell.scene` with eye (9, 5, 14) aimed at the origin,
1440×900, 480 warm-up frames and three alternating pairs of 300. The two arms
share an output size and render at native scale. Main cannot request a fixed
67% from this tool. Its project settings differ from the Hadal player.

The branch here is e904846c5, which has the same renderer as 25d42157d.
The base is 5f7430a61. The ASUS reports no thermal state.
For the Mac, a67dba626 adds only the thermal sensor at the start and end of
capture to that base. Its renderer and profiler clocks are unchanged. Use wall
intervals for the comparison on Metal. The older build can overcount GPU work
where marker intervals overlap. All six M4 captures reported Fair. The Mac run
reported a single warning. Without nvidia-smi the benchmark could not check for
other programs using the GPU. Mirai's own GPU turns were free at the start.
The only local edit in that checkout was this document.

| Device | Frame p50 ms | Frame p95 ms | Frame p99 ms | GPU ms | GPU memory MiB |
|---|---:|---:|---:|---:|---:|
| RTX 3070 | 7.98 → 6.29 | 9.06 → 6.74 | 9.19 → 6.82 | 8.31 → 6.38 | 1357.9 → 1307.6 |
| M4 Air | 49.72 → 34.11 | 57.61 → 39.43 | 60.93 → 40.54 | 50.67 → 34.78 | 1236.0 → 920.7 |

Each time is the median of three captures per revision. Memory is sampled separately.
On the RTX, all three pairs favored the branch on frame p50 and mean GPU time.
One pair lost 1.80 ms at p95 and 1.83 ms at p99. The RTX reported zero wall
intervals above 16.67 ms in either arm. The median paired main-thread CPU
change was +0.08 ms.

On M4 the branch won all three pairs at p50, p95 and p99. The paired p50
differences ranged from −15.78 to −15.26 ms with a median of −15.34 ms.
The median paired main-thread CPU change was −2.20 ms. Both arms still missed
899 of 900 intervals. These figures apply to a native editor camera with pass profiling.
They measure a different workload from the helm with TAA at 67%.

Both devices use pass timestamps in this benchmark. It checks that every GPU
entry is a named pass and that any explicit timing mode agrees. A memory sample
may carry just its top pass. A missing list, a whole-frame interval or a conflicting mode fails
the comparison. The initial native attempt reported 64 passes per capture but
rejected a missing mode on main. The new test reproduced that failure. On Linux,
151 CLI and 179 build tests passed. The editor and game built. Repeating the game
build reused the executable and all 285 cooked assets. A three-frame run without
a GPU verified startup only.

## Build and startup measurements, December 20

On the ASUS, compare main 5f7430a61 with e904846c5. Use two clean archives
of each revision in alternating order and prebuilt dev CLIs. Run shader generation
with both backends, bindings and eight workers. Then measure the editor and the
project. The table gives ranges in seconds, with four gameplay edits per build
and two samples per build for each other row.

| Demo on Linux | Main | Branch |
|---|---:|---:|
| Engine shaders, cold | 20.448–20.647 | 11.343–11.410 |
| Engine shaders, no edits | 0.805–0.813 | 0.224–0.225 |
| Shader tools, summed cold CPU time | 43.2–45.8 | 45.9–46.1 |
| First editor and project build | 96.265–97.652 | 95.900–96.258 |
| No changes after the first build | 1.445–1.487 | 0.531–0.534 |
| Gameplay edit | 3.691–3.766 | 3.155–3.250 |
| First fog plugin edit | 6.255–6.265 | 12.064–12.106 |
| Second fog edit | 6.225–6.276 | 5.564–5.643 |
| No changes after splitting fog | 1.445–1.488 | 1.396–1.460 |

The cold runs reused no stages. The counts were 148 programs plus 10 tests in
main and 146 plus 13 in the branch. Both compiled 14 material programs.
The median cold wait fell 44.6% while the summed processor time rose 3.4%.
The five generic stages over the advisory instruction budget were both versions
of glass lighting, both versions of glass points and the software overlay.
The estimate expands calls. It cannot tell which variant a draw used or how
many registers its compiler allocated.

The first editor build changed little. A gameplay edit changed a constant in
the AI arena. Its median wait fell 13.8%. Grouping helps a project that leaves
its plugins alone. The first edit to the fog default splits a group and pays for
rebuilding it. The second measures a different state. Both edits only touched
the private archives.

### Hadal driver caches

Run the Linux dev player at 1109×693 on the RTX with one seat, 308 entities,
420 headless frames and a final image. Compare the navigation base 05d19a7e0
with e904846c5. Alternate base, branch, branch, base. At each turn, start with
an empty key list, then repeat with the recorded keys. Use fresh application and
driver caches in each cold run. Immediately run each case again with the resulting
caches and keys. Verify the key files before each launch.

These are the ranges of two runs per case. Startup is the app creation phase.
Residency starts at scene open. Total includes startup, loading, drawing and exit.
Driver seconds add pipeline creation calls on multiple threads. Late counts frames
drawn without a required pipeline. Equal rounded results occupy a single cell.

| Cache and keys | Startup s | Scene resident s | Total s | Summed driver s | Late |
|---|---:|---:|---:|---:|---:|
| Cold without keys | 19.16–19.19 → 17.44–17.60 | 21.91–22.01 → 10.41–10.47 | 43.63–43.77 → 29.81–30.01 | 169.87–170.23 → 144.57–146.00 | 0 |
| Cold with keys | 15.38–15.74 → 13.09–13.25 | 12.67–12.79 → 11.04–11.08 | 30.74–31.01 → 26.05–26.22 | 158.33–159.75 → 125.02–125.07 | 2 → 0 |
| Warm after first run | 0.24–0.26 → 0.23–0.24 | 0.26 | 2.80–2.82 → 2.20–2.21 | 0.080 → 0.070–0.071 | 0 |
| Warm after keyed run | 0.24 → 0.23–0.24 | 0.26–0.27 → 0.26 | 2.79 → 2.19–2.21 | 0.085–0.088 → 0.076 | 0 |

Without keys the branch created 189 pipelines instead of 190. With keys it created
169 instead of 171. In the cold keyed case, the longest individual driver call
still took 12.75–12.89 s. The branch spent less time in startup with keys than
without them. Its scene then took about 0.6 s longer to reach residency. All 169
pipelines hit the cache on every warm branch run. These checks establish pipeline
readiness and execution cost. They do not compare image quality.

### Earlier checkpoint

An earlier headless dev player test on the RTX used Hadal at 1109×693
and independent caches. Compare 05d19a7e0 with 036949ead. One run per condition, 420 frames
each. Residency starts at scene load. Driver time adds parallel pipeline creation calls.

| Startup condition | Scene resident, s | Summed driver time, s | Pipelines created |
|---|---:|---:|---:|
| Cold, no keys | 22.042 → 10.582 | 168.51 → 147.00 | 190 → 189 |
| Cold, recorded keys | 12.592 → 10.941 | 156.78 → 127.11 | 171 → 170 |
| Warm, recorded keys | 0.258 → 0.262 | 0.077 → 0.080 | 171 → 170 |

Every warm pipeline hit the cache. The longest cold keyed call still took 12.88 s in the
candidate. This is separate from scene residency, source compilation and steady gameplay.

## Original decisions and baselines

The integrated pilot at 21.092 ms needs 4.43 ms to fit a frame and 6.09 ms for the GPU
budget. Even removing all 5.719 ms of shade would leave 15.373 ms at unchanged other costs.
Optimize the whole route. Never sum savings from the pilot, the surface and the meadow.

1. Freeze a dev reference and the quality floor. Repeat the pilot pixel counts below in
   the cabin and the meadow. Isolate sun, local light, indirect light and composition costs.
2. Measure the deterministic light paths in section 2. Independently prototype one front
   sheet and one material evaluation in section 3. Time each on its own.
3. Re-rank the integrated frame. Use Dreamscape to decide on material bins, distant foliage
   and shadow reuse. Use moving Hadal to decide on fog, contact, probes and animated geometry.
4. Prune passes, targets and pipeline keys from those same decisions. Test a cold start and
   a gameplay edit. Then validate paced standalone play and a sustained thermal run.
5. Only after all of that, consider section 8 if a missed budget is attributable to dense
   lighting. Skip sampling entirely if deterministic work suffices or another pass dominates.

Derive work from the view, visible material features and tile coverage. Keep one material
description and one lighting implementation in Slang. The same facts should drive pipeline
selection, graph uses and prewarming. Never require an author to classify a scene. Keep a
specialized path only when the gain pays for dispatch, storage, compilation and maintenance.
Prefer deleting work or code at equal quality and speed. Dynamic lighting has no lightmap
contract here. It still pays for every moving light, shadow and probe update it requests.

## First batch status

Implemented on perf/render-play-60 through 29eb6627e. Detailed grid status, single traversal,
reuse of allocated list space and shared caustic samples are in the candidate. The larger
contact group is isolated on trial/play60-shaders. Its 29.4 kB shared memory requirement and
inconclusive Vulkan gain need separate evaluation. No preset or game setting changed.

In an initial pair of Nominal M4 pilot runs with lamps on, mean GPU went from 25.719 to
23.144 ms, grid from 4.724 to 2.602 and caustics from 1.171 to 0.700. Frame p95 fell from
26.558 to 23.871 ms. Both missed 118 of 120 frames. The first batch still needed 8.14 ms less
GPU work to hit the 15 ms target. With lamps off, using spare texture capacity reduced
overflow to zero at the sampled points on both machines. The placement counter still advances
every moving frame. Warm Mac runs were slower. These short tests do not prove sustained gains.

Four focused ASUS views passed against f527e5fb4, including underwater and swell. The
in-motion lamp test covered the pilot only at fixed 67%. Next compare bounded light selection
with the current grid and repeat the matched cabin, pilot, surface and Dreamscape matrix.

## Earlier checkpoint at aca1346ee

This section describes the first integration. The later decisions and measurements above
supersede its estimates. Glass still shares incoming probe light at 2×2 where compatible.
Each pixel applies its own surface response. The rejected fusion combined separate lighting
and transmission dispatches.

At aca1346ee the moving grid covers the world. For only shadowless lamps it is limited to
262,144 cells. The extra traversal for a lower bound across all possible normals is gone.
The smaller camera grid lost some of its benefit to more expensive off-grid lighting.
Keep the world grid. Static shots do not exercise this cost.

| M4 pilot, fixed TAA | State | GPU ms | Frame p95 | Frame p99 | Late |
|---|---|---:|---:|---:|---:|
| Original with counters, 67% | Nominal | 25.719 | 26.558 | 26.911 | 118/120 |
| First batch, 67% | Nominal | 23.144 | 23.871 | 24.185 | 118/120 |
| Integrated, 67% | Nominal | 21.092 | 21.637 | 21.993 | 118/120 |
| Integrated, 50% | Fair | 15.767 | 16.310 | 17.441 | 9/300 |
| Integrated, 40% | Nominal | 13.024 | 13.478 | 15.063 | 1/300 |

The 67% GPU reduction is 18.0% in these short runs. Grid fell from 4.724 to 0.381 ms and
caustics from 1.171 to 0.705. Shade rose from 5.570 to 5.719. Mean FLIP against the first
batch was 0.000131 in one pilot capture. The 15 ms goal still requires 6.09 ms at 67%.
The lower scales override Medium, draw 720x450 and 576x360 respectively and keep TAA.
At 40%, three successive blocks of 600 frames missed 0, 4 and 1 deadlines. The worst
block p99 was 15.447 ms. Over the replay there were no dropped simulation ticks.
A fixed small target has different allocation and dispatch costs from a subregion at the
dynamic floor. No paced window or thermally sustained result follows from these tests.

- Implemented shared light evaluation, glass probe reuse, glass heap lifetimes, fog work lists,
  clear-tile skipping and local shadows for particles. The glass trial reduced combined ASUS
  surface glass markers from 3.117 to 2.479 ms. The total frame was noisy. Attribute fog,
  particle, glass and memory costs again with the combined candidate.
- Kept the existing contact group, raster test, material resolve and texture feedback policy.
  In Dreamscape the smaller triangle lists did not reduce shadow time. Splitting plain rows
  saved under 0.01 ms on the ASUS. Sparse tile feedback missed small surfaces in the Metal
  test. These trials do not evaluate far forms, cached shadows or compute material bins.
- Recorded TAA, FSR and MetalFX on the M4 with a private copy of Hadal at both scales.
  The MetalFX temporal marker was 0.513 ms at 67% and 0.448 ms at 50%. All six warm runs
  missed budget. Measure real display intervals and compare motion quality before adoption.
- Started keyed compiles earlier. One ASUS cold pair reached residency at 41.551 and 26.408 s
  with the same 172 pipelines. CPU contention may have affected the control. Late material
  frames remain. Warm residency was 456 and 452 ms. The terrain plugin owns its debris.
- The static port uses a corrected procedural cook. Tangent splitting used to lose triangle
  slots in 37 meshes. Keep the game copy separate. The installed executable is UE 5.9.0.
  The first UE6 review used ce23224a14ff. It reorganizes light culling data, groups water
  mask reads and keeps front-layer lighting stable when no MegaLights remain visible.
  Both versions already classify materials. Comparing executable timings requires calibrated
  content, exposure, fog and equivalent shading. Neither version establishes a Bevy ranking.

## Provenance

These references guide experiments. Only the notices ledger tracks actual reused code.

- UE6 ue6-main d24b059802cb on the ASUS. See Renderer/Private/Substrate/Substrate.cpp for
  material tile classification and SingleLayerWaterRendering.cpp for water tile lists.
  RenderCore/Private/RenderGraphBuilder.cpp ties pass dependencies to resource collection.
  MegaLights/MegaLights.cpp supplies a comparison for section 8 only.
- Bevy 2dd36e64. See bevy_light/src/cluster for spatial light lists, bevy_pbr/src/meshlet
  for material shading with a depth test and bevy_pbr/src/transmission for conditional
  scene copies. Existing Bevy adaptations for sunlight and exposure are in the notices.
- Mirai. One owner for each table, incremental scene updates and a single material contract
  allow the renderer to derive work from actual data. The pilot measurements motivate
  moving shadowless selection into changed cells and keeping each receiver's own response.
  The world grid, moving-light workload, Slang bindings and fallback are specific to Mirai.

## Evidence and experiments by subsystem

Section 1 records the first trials. Start new renderer work in sections 2 and 3 on the same
base. Profile separately. Schedule build experiments outside GPU measurements.
After each batch, replace the cost ranking with measurements of the integrated revision.

### 0. Comparable evidence

- Keep a clean base, independent commit per hypothesis and one integration branch. Record hashes,
  asset versions, compiler, driver, preset overrides, camera, window, render size and thermal state.
  Match migrated copies of the project. Leave user settings, open editors and Kai history alone.
- Use detailed grid status for dimensions, placement and capacity. Keep delayed GPU list counts
  separate from CPU state and from the distribution of work over visible pixels.
- Keep compact status cheap. Inspect commands, peak memory, pending work, image and GPU counters.
  Attribute outliers across passes and CPU waits together. Capture a representative GPU trace
  in Xcode or RenderDoc where available before attributing stalls to bandwidth or occupancy.
- Check shader pressure, generated size, ray queries, occupancy and compiler duration together.
  Avoid shrinking one pass by moving its cost into another. Keep raw data in ignored bin outputs.

### 1. Moving lights, contact and caustics

| Candidate | Simplest implementation | Falsification or rollback |
|---|---|---|
| World light lists, original 2.2 | Retain rough and fine walks through allocation and write. Skip shadowed table fill when empty. | Moving, grouped, dense, mixed and shadowless scenes must preserve lighting. Watch register pressure and total frame. |
| Overflow | Let the shader use the capacity already reserved for list growth, bounded by the global word limit. | Hold placement and light count fixed. Reject if tree walks, shade or image get worse or memory grows. |
| Contact, 2.8 | Share the search halo over four points per thread with the same inputs and sample sequence. | Check odd dimensions, screen edges, hardware and software rays, GI, thin geometry, shared memory and time on both GPUs. |
| Caustics, 3.3 | Share half-step edge samples and the common central refraction across depths. | Check the five planes, seams, sharp and soft sun, animated waves and barriers. Reject slower synchronization even if fetches fall. |

At aca1346ee the M4 pilot at 67% spends 0.381 ms in grid work, 5.719 in shade, 1.807 in
resolve, 1.047 in contact and 0.944 in TAA. The five glass markers sum to 2.779 ms and
water caustics cost 0.705 ms. The four shadow atlas markers sum to 0.838 ms. These exclude
shadow sampling in other passes. The 15 ms GPU target requires savings across several passes.

Metal compiler events for the same workload at 3558b024c report up to 1,872 spilled bytes
in shade, 1,088 in resolve and 848 in glass light. Live register counts, occupancy and time
spent servicing spills remain unknown. The group size hint did not change spill sizes.
Keep shader variants and filtering fixed when attributing a cost to register pressure.

With Developer Mode enabled, a new 120-frame pilot control at 3558b024c with encoder labels
recorded 21.395 ms mean GPU, 21.948 ms frame p95 and 118 late frames at Nominal. Both Metal
System Trace profiles (1 and 0) repeated the spill maxima above. Both exposed only RT Unit
Active. Replay the GPU capture with performance limiters to measure occupancy if available.
Do not condition algorithm trials on access to those counters. The raw traces and the
two diagnostic patches below are under bin/render-diagnosis/xcode/dev-enabled locally.

### 2. Deterministic shadowless light lists

Two temporary M4 probes counted the front of opaque receivers on the moving pilot route at
67%. Each sampled four frames, 1,646,209 pixel observations. The two common histograms
matched on every frame. These are source-level counts in the instrumented shader.

| Per receiver | Mean | Interpretation |
|---|---:|---|
| List entries | 19.78 | Estimate and fine walks share a list of lights and groups. 98.62% needed a second walk. |
| Individual lights in the fine list | 6.24 | A group may still stand for other lights. |
| Calls to light_lobes_of | 12.04 | Includes groups and the immediate irradiance rejection. |
| Passed the irradiance check | 4.21 | 2.05 of these had zero final weight. |
| Positive weighted terms | 2.15 | 99.60% of receivers had at most four. A term can be a group. |

World averages hide the pilot's dense cells. List length alone also overstates useful work.
48.81% of terms past the irradiance check had zero weight. They can still carry information
about which children to visit. A positive group accounted for part of 11.14% of receivers.
The compiler may already skip some math. Count changes do not predict milliseconds. Omitting
the list at 2340e9d2d changed the shader and the image. Its 6.400 to 1.683 ms is diagnostic.

1. **Zero weight.** In light_lists.slang test skipping the lobe evaluation when the final
   scale is zero. Preserve the estimate, opening decision and child shares. Compare identical
   images, generated shader, spills, grid plus shade and frame time. Discard a redundant branch.
2. **Short lists.** Build a conservative flat list of actual light IDs for small overlaps.
   Sum once per pixel with the existing cone, range, channel, projector and material response.
   Avoid the estimate, parent stack and second walk. Generate from the tree at cell build.
   Dropping group entries from the old list would lose some lights. Compare against exact
   per-light reference and current grouping, including cell edges and all moving lights.
3. **Proof.** Extend render_many_lights_match_their_reference (1,024 lights) with moving
   projectors, sparse and dense neighbours, bright specular, thin transmission and overflow.
   Preserve existing bias, RMS and flicker limits without TAA. Check sequences with TAA for
   seams, trails and missing highlights. Keep the simplest path with equivalent quality and cost.

Keep the moving world grid while its measured cost is small. Check coverage in nested views,
off-screen GI, glass, fog and particles before sharing selection with secondary consumers.
Isolate DDGI trace, hit lighting, relocation and contact reads. Test RTX contact and TAA bursts
with repeated routes and a resource control. Compare event frequency and whole frames.

### 3. Surface materials, water and glass

- Count actual glass shadow rays by side and presence of sun maps. With maps the ordinary
  front uses the atlas. The transmitted side may trace. The g1 trial changed the sun filter
  from four taps to one, removed ray code and shortened the light stack together. Isolate
  a map-only front with identical filtering and the original stack before assigning a saving.
  Glass uses shared 2×2 probe light. See the paired checkpoint for the front sheet trial.
- Profile the heavy native cameras separately. M4 surface transparency alone costs 20.35 ms,
  10.21 at 67%. The pilot's 4.23 ms is a different budget. Split copies, mip generation,
  layer raster, decode, overflow, probes, through-light and specular before further fusion.
- The trial required one visible front sheet before skipping deeper layers.
  It decoded the surface once for lighting and transmission. Retain a copy where refraction
  reads neighbours. Reuse opaque lighting functions. Keep the general path for overlaps and
  medium crossings. Preserve per-pixel normals, sky, foam and specular, absorption, fog ordering,
  motion and composition masks. Check above, below, swell, storm and layered glass. No SSR.
- Resolve costs about 6 ms at native M4. Classify before evaluating expensive material code.
  Feed visible material IDs into compact tile or quad lists. Avoid another fullscreen draw.
  Preserve derivatives, thin coverage and texture requests. Keep existing feedback until an
  alternative passes the small-surface test. Measure cold compilation and pipeline count.
- Test minimal G-buffer storage with one material evaluation including terrain, blends, decals,
  skinning and motion. Derive optional layer writes and reads from the same classification.
  Compare traffic, time and peak memory across visibility, resolve and shade. Test selective
  FP16 on local intermediates with range checks, leaving geometry and depth precise.

### 4. Fog, particles, foliage and geometry

- Preserve the Medium fog win (native dive 10.24 to 3.07 ms). Measure active columns, history
  reset frequency and far-grid occupancy. Verify the integrated work lists against early exits.
  Split sun visibility history from fast-changing terms if it improves motion.
- Test one traversal for shadowed and open lamp contributions, then a shared lit volume for
  fog and particles. Check smoke behind walls, local shadow cost and moving lights.
- Metal already refits deformable BLAS between scheduled rebuilds. Count new, refitted and
  rebuilt poses before changing the policy. Compare build plus subsequent ray traversal and
  check deformed bounds. The time of the entire pose marker is not an available saving.
- Use Dreamscape meadow and tower at Medium. The earlier GPU changes were about -0.1% and -4%.
  Meadow p99 grew 1.895 ms across three pairs. Disabling grass kept 90.5% of its foliage shadow
  triangles. Attribute grass, swaying trees, terrain streaming, overdraw and alpha tests separately.
- Test far forms and cutoff distances for the 1,073 swaying trees. Check silhouette, fade, sway
  bounds and distant coverage. Compare distant opaque treatment only where coverage supports it.
  Test static/dynamic shadow reuse and staggered far levels with their own transforms, checking
  invalidation on wind, light, streaming and camera changes. Track invalidated tiles and triangles.
- Keep compact mesh pages. Revisit disk savings against the original 20–35% ambition with error
  bounds for normals and tangents. Only test hierarchical culling when measured cluster counts
  justify traversal. Include animated bounds and whole-mesh exceptions in geometry accounting.

### 5. Frame graph, temporal reconstruction and presentation

- Derive required targets, lifetimes and aliasing from actual view uses. Cull unused producers
  before allocation. Verify overflow, missing declarations, failure propagation,
  allocation-free warmed frames, multiple views and validation. The old transient pool change
  (50.6 to 18.75 MiB) is a memory result. Keep Metal serial until a trace supports concurrency.
  Glass layers now take the transient heap from their declared uses; CPU placement at 965×603
  estimated 9.0 MiB saved before adding the probe target. Device memory remains unmeasured.
- Check shared motion, depth, exposure, jitter, reset, reactive and composition inputs for TAA,
  FSR and MetalFX. On failure display only completed output. Cover cuts, glass, moving water,
  fine wires, vegetation, UI and disocclusion. Isolate each history/filter change independently.
- Enforce the floor in the controller as well as the benchmark. For automatic scaling, admit
  less than 67% only if the source still covers a full 1080p image on a larger output.
  Exercise resize and 900p, 1080p, 1440p and 4K. Log actual dimensions and present intervals.
- Compare TAA, FSR and MetalFX at 67% or higher with matched output and quality.
  Include post placement, DOF and optional lens effects. Measure reconstruction plus the savings
  it enables. Check saved 720-line player overrides, resize, dynamic bounds and pacing on real
  refresh rates. Keep generated frames separate. Do not reopen the existing HDR investigation.

### 6. Shaders, builds and the authoring surface

- Preserve the Slang CPU reduction (132 to about 92 seconds, elapsed 16.5 to 12.8). Repeat
  cold and warm driver pipeline runs on current code with and without startup keys. Measure
  elapsed time to complete images, missing variants, residency and first interaction. Record
  exact commit and isolate compile duration. Driver calls overlap. The historical 51.74 to
  14.43 seconds to residency does not prove 154 CPU seconds saved.
- Prioritize water, glass and fog variants. Test per-material usage pruning, stale key removal,
  shared shader modules and stage-cache hits across machines. Verify software rays, offline
  builds, compiler identity, cache integrity and empty builds. Evaluate prebuilt shader libraries
  only where first-launch data warrants the build dependency.
- Track cold, incremental, core, gameplay, shader include, plugin switch and first edit after
  splitting a group. Grouping helped builds but the first edit grew from 12.1 to 19.8 s on M4.
  Compare hot reload, link waits, per-library memory and cache misses on all desktop platforms.
- Review bridge plugins by actual owner and independent use. Collapse redundant boundaries when
  dependency direction and optional builds survive. Infer automatic dependencies, show explicit
  author choices by default and expose reasons on demand. Measure surface area across games too.
  Status: pickers hide automatic plugins; `project.get detail` and `describe` give reasons.
  `terrain_debris` folded into `terrain`. The other 11 bridges each add an edge if folded.
- Verify engine versus game packaging and install cost independently. Keep the rejected 0.09%
  dictionary experiment closed. Test streaming and CPU main-thread changes in a game build.

### 7. External comparison

Before each UE6 comparison on the ASUS, fast-forward ue6-main with
`git pull --ff-only origin ue6-main`. Verify HEAD against the remote branch and record the
hash. Report a blocked update before citing an older checkout. On December 19 the remote
was d24b059802cb. The earlier audit used ce23224a14ff. In that range MegaLights changed
inline dispatch group selection in 87c7549c0a. Its sampling and denoising were unchanged.
Use the updated source for world grids, Nanite material bins, Substrate classification,
Single Layer Water and MegaLights. Compare Bevy 2dd36e6
clusters and meshlets, Godot a7f39f7 clusters and volumes, meshoptimizer LOD and AMD variable
shading. Consult clustered shading, decoupled sampling, stochastic transparency and volumetric
lighting research for the matching experiment. Record provenance for any derived code.

The UE 5.9 import ran without rendering. The owner cancelled the graphical comparison.
There is no Unreal GPU result. The study disabled static lighting. UE6 can select a base
pass without lightmaps and omit static-lighting permutations. Compare equivalent lighting
policies and actual passes rather than counting the features an engine supports.

The original static comparison protocol follows for reference.
Export the 49 procedural meshes before quantization plus transforms, materials, terrain, PCG,
lights, water, exposure, fog and cameras from Odin. Calibrate scale and orientation with test
cards. Freeze wave phase and add a moving light rig. Use the same ASUS, matched build class,
camera, output and warm-up. Compare equal features and equal perceived quality separately.
The original 5–9 working day estimate covers a static slice after editor setup. A full game
port and relative engine performance are outside what a static slice can demonstrate.

### 8. Conditional last experiment, the MegaLights hybrid

Leave this out of the deterministic work. Require a measured shortfall after integration,
a dense-light workload on the critical path and room to recover meaningful frame time.
If triggered, require the same quality tests as section 2 and a win against the best
deterministic option including the cost of selecting lights.

1. **Dense hybrid.** Compare deterministic grouping against bounded sampling when a complete
   flat sum gets expensive. Reuse the shadowed path's selection math in direct_grid.slang.
   Keep dominant lights exact. Draw the remainder from disjoint IDs, with positive probability
   for every potential contributor and inverse-probability weighting. Never sample both a
   group and its children. Preserve the tree for overflow or incomplete coverage.
2. **Cost and stability.** Sweep four and eight samples. Try sharing candidate IDs over 2×2
   only for compatible receivers. Evaluate each pixel's own normal, material and attenuation.
   Add no shadow ray for a shadowless lamp, lighting history, denoiser or author setting.
   Measure the crossover including moving-grid build, memory and divergence on both GPUs.
   Switch automatically by local work. Test stable sample IDs across motion and boundaries.
   Reject unstable transitions or persistent grain.

## Verification and release decision

1. Use one GPU job per machine, no competing compiles during comparison, invisible Linux display,
   fixed game ticks, same camera, content, quality and warm-up. Reject pending work, dropped ticks,
   validation in timing, or unequal measured thermal states. Unknown is missing telemetry.
2. In Hadal replay moored cabin and the depth scenario through power, helm, 218 dive ticks and
   60 release ticks. Compare four ticks idle versus two holding L and two released. Step both
   arms identically and verify the game camera and ticks. Keep pause as a diagnostic control.
   Test dive (6,20,-2) toward (0,17,-2) and surface (5,29,-12) toward (0,24,-15) separately.
3. Run native Dreamscape tower and meadow plus motion, demo controls and dense lights. Start with
   focused tests. For decisions alternate base and candidate at least three pairs, 300 measured
   frames after settling, more for rare tails. Record GPU mean, CPU, p50/p95/p99, late count,
   longest burst, peak memory and quality. Compare matched images and temporal sequences.
4. Keep a repeatable whole-frame gain with no material regression elsewhere, or equivalent
   performance and quality with simpler total code. Record rejected hypotheses and remove
   experimental switches. Validate Metal and Vulkan. Run one batch integration suite, one fast
   render check and the dev bench against main at close. Separate inherited failures by base.
5. Before claiming sustained 60, verify paced standalone gameplay with GPU headroom (15 ms),
   frame p95 and p99 within 16.67 ms, actual present intervals and late bursts. Check thermal
   stability over at least ten minutes, including the final minutes separately. Count
   missed refreshes and report the actual scale. Short captures qualify candidates only.
