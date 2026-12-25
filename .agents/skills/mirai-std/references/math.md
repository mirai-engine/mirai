# std/math

Package `mirai_math`. The types are those of Odin, so `core:math/linalg` works on them.
Right-handed, `+Y` up, `-Z` forward, meters, seconds, radians, column vectors. Write forward as
`FORWARD`, `quat_forward` and `yaw_of_direction`.

## Transform and TRS composition (`transform.odin`, `types.odin`)

- A zeroed `Transform` does not work: start from `TRANSFORM_IDENTITY`.
- `transform_compose` multiplies scales axis by axis, so a turned child under an uneven scale keeps
  its right angles. It is not associative: compose from the root, and never with matrices.
- `transform_relative` is its inverse, and fails with a scale of almost zero.
  `transform_from_matrix` fails with shear.

### Euler

Only to show and to write: X, then Y, then Z. A rotation has two triples; `euler_closest` gives the
one nearest to what is shown.

## Cameras (`camera.odin`)

Depth goes from 1 (near) to 0 (far). Screen points are pixels from the top left. In a frustum the
plane of depth 0 is `Far`.

## Shapes and queries (`shapes.odin`, `ray.odin`, `overlap.odin`, `closest.odin`, `cull.odin`)

- `Plane` is `dot(normal,p)+d=0`, the opposite sign of `std/geom`.
- `t` is in lengths of the direction, which need not be 1. A ray that starts inside a solid hits
  where it leaves. Touching is overlapping.
- `float_min` and its family give the second value with a NaN.

## Scalars (`scalar.odin`)

`damp`, `spring_critical` and `smooth_damp` give the same however the time is divided.

## Deterministic functions (`deterministic.odin`)

`exp_det`, `ln_det`, `pow_det`, `tanh_det`, `sincos_det`, `sin_det` and `cos_det` give the same
bits on every platform. State of the fixed tick is computed with them: `sin`, `cos`, `tan`, `pow`
and `exp` of `core:math` call the C library, whose last bit differs between systems, and two peers
of a rollback would part. `sqrt`, `ln`, `atan2` and `sincos` of `core:math` are the same
everywhere. What only affects the image (color, noise, elastic easings, cameras) may call any.

For many phases, `sincos_turns_det` takes the angle in turns, from 0 to 1.

## Easing and curves (`ease.odin`, `curve.odin`)

`Ease` is the only enum of easings and its values are stored. A value keyed over time is a track of
[std/anim](anim.md#tracks-keys-and-clips-trackodin-clipodin).

A path of `Path_Point` is one cubic Hermite per segment (`path_segment`); anything that reads the
curve starts there. The `tangent` of a point (`Path_Tangent`) says whose tangents it has: `Auto`,
the default, those of the curve through the points; `Aligned` and `Broken`, its `arrive` and
`leave`, kept in one line or each on its own. The curve reads the last two alike: what edits a point
keeps the line. A given one of zero length is a cusp, never an automatic one; `path_at` has no
derivative there, so take where the curve heads from `path_direction`.

`path_split` keeps the curve, `path_segment_box` is exact, `hermite_nearest` finds the nearest place
of a segment in two or three axes, and `arc_tangent` rounds one, with 0 for an arc it cannot.

## Random and noise (`random.odin`, `noise.odin`)

Distributions over `base.Rng`, the same on every platform. Noise goes from about -1 to 1.

## Color and quantization (`color.odin`, `quantize.odin`)

Colors are linear; hexadecimal and bytes are sRGB. An almost null normal is packed as `+Z`.

## Fourier transforms (`fft.odin`)

Sizes in powers of two. `Fft_Complex` does not scale (there and back multiplies by the size); the
real `Fft` does.
