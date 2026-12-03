# `std/simd`

The engine runs nvol's SIMD kernels (<https://github.com/mirai-engine/nvol>) through one door: this
package, the only one that imports `third_party/nvol`, which nvol generates
([UPSTREAM](../../../../third_party/nvol/UPSTREAM.md)). Callers hand it the engine's data (f32,
interleaved complex, grids) and the kind to run.

| Kind | Runs | Bits |
|---|---|---|
| `Scalar` | the engine's own loop (`std/math`, the caller's) | the reference |
| `Float` | nvol's f32 lanes | the scalar's, on every CPU |
| `Integer` | nvol's fixed point (Q15 products, i32 sums) | its own, the same on every CPU |

The kinds are a measured tradeoff (AGENTS.md, "No legacy"): Float costs nothing in bits and is
faster where the work fits the lanes; Integer is the fastest on the kernel and slower on short
FFTs, at an error the tests bound (Results).

## Kinds

`Kind :: enum u32 {Scalar, Float, Integer}`, a parameter of every algorithm, so one binary compares
them. Scalar is the engine's loop; Float nvol's f32 lanes, **the scalar's bits on every CPU**;
Integer nvol's fixed point, its own bits, the same on every CPU, near the scalar. What a world runs
is a field of its components (`Fluid_Waves.simd`), never the machine's choice: rollback compares
hashes across machines. `path()` names the vector path of this CPU, for logs.

## Same bits on every machine

Rollback compares the hashes of the worlds of different machines, so nothing a world computes may
depend on the CPU it runs on. A kind never does:

- **Float** gives the scalar's bits by construction. Each vector lane is one sequence (one
  transform, one output of the kernel) and runs the scalar's operations on it in the scalar's
  order, each one IEEE operation rounded once. Nothing is fused (no FMA: nvol's C forbids GCC's
  contraction, LLVM does not contract without asking), nothing reassociates, no subnormal is
  flushed. The vector width (4 in SSE2 and NEON, 8 in AVX2) is how many sequences go at once, never
  how one is computed. The tests check it on every path nvol can take (`nvol_test_set_avx2`).
- **Integer** rounds only where its primitives say, the same way everywhere: integers have no FMA,
  no denormals and no order of sums to keep. It is an approximation of the scalar, with an error
  the tests bound.
- NaN is the one value whose bits differ between ISAs; the world keeps it out of its data.

## Batched FFT (`Fft_Batch`)

- `fft_batch_init(b, m, most, allocator)` / `fft_batch_destroy`: up to `most` sequences of `m`
  complex f32 (rounded up to 16 and to a power of two).
- `fft_batch_use(b, count) -> n`: the next transform holds `count` sequences; `n` (count rounded up
  to 16, the extra ones zeros) is the stride of the planar layout: element `e` of sequence `t` is
  `b.planar[2*e*n + t]` (real) and `b.planar[(2*e+1)*n + t]` (imaginary), `planar_re`/`planar_im`.
- `fft_batch(kind, b, sign)`: every sequence as `math.fft_complex` would (sign -1 forward, 1
  inverse, unscaled). Integer converts each sequence to Q15 by its own largest part and back.

Gather what the scalar would transform, exactly that (a column of zeros transformed can come out
with zeros of the other sign: Float equals the scalar only on the same inputs), transform, scatter.

## 13 x 13 correlation (`Conv13`)

`conv13(kind, c, out, src, taps)`: `out[y][x]` the sum over dy, then dx of `taps[dy][dx] *
src[y+dy][x+dx]` from +0, src padded 6 cells each side; `conv13_init(c, w, h)` (w a multiple of 16)
holds Integer's scratch. Integer scales the data to +-32767 and the taps so that no i32 sum
overflows.

## Results

i5-7400 (AVX2), Odin dev-2026-12, `--release`, one thread unless said; the mean of two passes
(`mirai test plugins/physics/runtime/sim bench_spectrum bench_steps bench_waves --release
-define:PHYSICS_BENCH=true -define:ODIN_TEST_THREADS=1`; a step's best, the grid's mean, the passes
being noisy there). In ms; under each kind, the ratio to Scalar.

| Case | Scalar | Float | Integer |
|---|---|---|---|
| Spectrum fields of a time (4 cascades x 4 transforms of 128^2) | 4.40 | 3.82 (0.87x) | 7.29 (1.66x) |
| Ripples Exact, the grid alone (deep water) | 0.54 | 0.34 (0.63x) | 0.81 (1.50x) |
| Ripples Exact, the grid alone (TMA 20 m) | 0.52 | 0.39 (0.75x) | 0.80 (1.54x) |
| Ripples Appendix, the grid alone | 0.70 | 0.14 (0.20x) | 0.08 (0.11x) |
| Waves step, Fourier JONSWAP + Exact ripples (best) | 4.87 | 4.34 (0.89x) | 8.45 (1.73x) |
| Waves step, Fourier JONSWAP, 4 threads (best) | 1.26 | 1.13 (0.89x) | 2.04 (1.62x) |

Fidelity of the fields the physics feels against the drawn sea (`bench_spectrum_fidelity`, share of
the rms): height 0.070 and slope 0.164 for every kind; against the same modes exactly, slope 0.098
(Scalar, Float) and 0.099 (Integer).

- **Float** is the scalar's bits, 11-37 % faster where the FFTs run, 5x on the Appendix kernel. The
  FFTs' gain is capped by the gather into nvol's batch layout (nvol's PENDING O5).
- **Integer** wins the kernel (9x) but loses the FFTs: each sequence is scaled to Q15 and back in
  scalar code around a short transform, which costs more than it saves. Its error does not show in
  the fidelity.
- **Exact against Appendix.** Exact (accurate: [T] eq. 31 within 3 %) caches its depth factor, so
  in Scalar it is the cheaper at every depth; Appendix with Float is 2.4-2.8x cheaper than Exact
  with Float, and with Integer the cheapest of all: a speed-for-accuracy choice of the world.
- **The sea's default is Float** (`FLUID_WAVES_DEFAULT`): it gives up nothing against Scalar (the
  same bits, so rollback hashes agree with a Scalar world) and is faster in every case measured.
  Scalar stays as the reference the tests compare against; Integer is a choice of the world.

## Adopting a kernel

1. In nvol: the kernel, its oracle (the scalar loop it must equal), its tests on every path, its
   benchmark against the scalar loop (nvol's `docs/DESIGN.md`).
2. Regenerate `third_party/nvol` with the kernel in `--kernels` (UPSTREAM).
3. Here: a procedure that takes `Kind` and the engine's data, Scalar the engine's loop; a case of
   each shared test in `std/simd/simd_test.odin` (Float the scalar's bits on every path, Integer the
   same on every path and near the exact result).
4. The caller takes the kind from the component that asks, makes the scratch with what it belongs
   to (never in a step), and runs its determinism tests with each kind.

## Candidates

Measured where they stand; none is migrated yet.

| Where | What | Now |
|---|---|---|
| `audio/hrtf.odin`, `audio/binaural.odin` | the real FFT of the HRTF convolution, voice by voice | scalar `std/math`; a batch across voices fits `Fft_Batch` |
| `std/pcg/field_eval.odin` | evaluation of the generators' fields | `core:simd` already, 4 or 8 points at once |
| `std/blake3` | the hash of the assets and the store | `core:simd` already; nvol's BLAKE3 would share its tests across languages |
| physics contact solver | the rows of the contacts | scalar; a batch of contacts across lanes, the FFT's shape |
| `std/anim` | pose blending, skinning on the CPU | scalar per bone |

## Verification

`mirai test std/simd --no-gpu`: Float the scalar's bits and Integer one result on every path nvol
can take (its test hook; the tests that force it take turns), Integer near the exact result. A new
algorithm adds a case of each.
