# Units, exposure and display

## Units

Each light source has the photometric unit of its type, as in `KHR_lights_punctual`:

- **Sun**: illuminance in lux on a surface facing it (`Sun.illuminance`).
- **Point and spot**: luminous intensity in candelas, what it gives far away on its axis, whatever
  its size (`intensity`).
- **Rectangle**: luminance of its face in nits (`Rect_Light.luminance`): a larger one gives more
  light. With `material`, the material emission tints it across its width; the brightness is that
  of the light.
- **Sky, background and emission**: luminance in nits; with an image, `Sky.luminance` is that of
  its white. The emission of materials, `Material_Values`, decals, unlit particles and
  `Screen.brightness` of
  `monitors` are also nits, except the [exposure-relative one](#exposure-relative-emission).

Render units:

- A luminance in nits times the **light scale** of the scene (`Scene.light_scale`). The
  irradiance of a light is stored as the luminance of the Lambert white it illuminates
  (lux / π): a diffuse of albedo `a` returns `a · D` and the specular lobe is multiplied by π
  ([BRDF](materials.md#brdf)).
- **A single place** converts: `scene_light_update` the local lights, `view_begin` the sun, the sky
  and the background, and the shaders the emission with `render_units` (`frame.sky_color.w` is the
  scale).
- The scale is a power of two that brings the strongest light close to one (`light_scale_of`),
  with hysteresis; without lights it is one. This way the half floats of the targets store a noon
  and a night equally well.
- A new scale is a change of units: the next frame carries the histories and the probe volume to
  it, without starting over ([light of each world](gi.md#light-of-each-world)). A world shown
  anew takes a scale of its own in its first frame from the lights, sun and sky the scene has
  then, whether or not they are given again (Play copies a world with the same sun).
- The absolute thresholds of the shaders are in render units: they hold the
  same by day and by night. The light that is not worth its shadow ray (`light_cutoff`) is
  measured exposed like the view: in render units, a distant light thousands of times stronger
  lowered the scale and cut the lamp of the room.
- Without GI, the light that arrives around is that of the sky (`indirect_irradiance`,
  `indirect_radiance`) with the occlusion of the material: there is no constant ambient floor.
- The previews and thumbnails studio has its own scale (`STUDIO_UNITS_PER_NIT` of
  `studio.slang`).

## Exposure

`Camera.exposure` (`render.Exposure`; in the world, the `Exposure` component of the camera)
decides how much the light of the view is worth on the display. With an EV100 exposure, the
luminance that a reflected-light meter calls average gives the mid gray, 0.18, raised by the
exposure bias (`exposure_of_ev100`).

- **Bias.** Every view is exposed `EXPOSURE_BIAS` EV above what its meter or its camera gives:
  the one with which PBR Neutral, less its offset (`DISPLAY_NEUTRAL_OFFSET`), shows the meter's
  card as `DISPLAY_GRAY`, the gray the brightness of scenes is calibrated to. `ev100` and
  `compensation` do not include it; shaders read it as the generated `EXPOSURE_BIAS`.

- **Manual.** `ev100` of the camera; the component computes it from `aperture`, `shutter` and
  `iso` (`ev100_of`). Importers can recover that value from a known scene-linear gain with
  `engine/render.ev100_for_gain`, including the display bias.
- **Auto.** It measures the light, not what the surfaces reflect, like an incident-light meter: a
  white room does not drop to mid gray nor does a dark one rise to it.
  - `exposure_histogram.comp` counts, before TAA, the luminance that a mid-gray card would show
    at each pixel: what it shows minus its emission, over the reflectance given by
    `gbuffer_read`, times 0.18. An unlit does not reflect.
  - Physical emission counts as light; the relative one is subtracted beforehand and does not
    count.
  - The sky counts by the light it gives: each sky pixel, wherever it looks, is worth what a
    horizontal gray card shows under the sky and the sun with nothing in between (`sky_card` of
    `exposure_adapt.comp`). Looking up, down or from afar at the same place measures the same
    light. In a parallel projection (`frame.eye.w` 0) it does not count: all its pixels show a
    single direction. With the eye of the frame's camera in a medium (under water,
    `frame_eye_medium`), that light first crosses the medium in the views drawn from it.
  - The background (`use_background`), the pixels without light and the almost black surfaces do
    not count. A view that sees nothing that counts keeps what it metered; until it meters
    something in its generation it is exposed for a mid gray card under the sun and the sky
    (`exposure_estimate`; without them, under the strongest light), and the first frame that
    meters takes its value at once: a view adapts only from a metered value
    (`Exposure_State.source`).
  - Shade counts like any other light: a pixel in shadow meters what it receives, so a large
    shadow in view pulls the exposure up (the trimmed extremes of the histogram limit it).
  - `exposure_adapt.comp` brings to mid gray the geometric mean without the extremes of the
    histogram, limits it to `range` (`AUTO_EXPOSURE_RANGE`) and approaches according to
    `adaptation_mode`: `Time` (default) exponential in EV, 95 % of any change in `adaptation`
    seconds when the light drops and faster when it rises; `Speed` at fixed speed, like Unreal and
    Bevy. 0 in `adaptation`: at once. The model and its constants are in the shader.
  - **Discontinuities.** The first image of a view and the first after a discontinuity take the
    target at once: camera cut, another world or another scene in the same one (`scene_world`),
    another number of views, a shader reload that changes the scene image. `view_camera_cut`
    counts them (`exposure_generation`). Adaptation is left for light changes within a shot.
  - **Captures.** An automatic capture draws on while the main view's exposure is more than
    `EXPOSURE_SETTLED` from what it meters (`renderer_exposure_settling`), within
    `host.CAPTURE_LIGHT_MAX` frames, as it does for the probes.
- `compensation` adds EV in both modes: +1 doubles the light of the image.
- **Who decides.** A single rule, from highest to lowest:
  1. The camera with its own exposure (the `Exposure` component; `Exposure.own` in `render`): it
     uses it entirely.
  2. The [`View_Volume`](../../mirai-gameplay/references/libraries.md#render) where the view is:
     a complete `Exposure` and a tint. The game cameras and those of each seat take it at their
     position; the free editor one, those of shared prefabs, captures and texture views, that of
     the main view (`scene_set_exposure`). With none, `EXPOSURE_DEFAULT`.
- **Tint.** `View_Exposure.tint` multiplies the image in the tonemap (`Gpu_Frame.tint`), after
  exposing it: it does not change what the meter measures.
- **Agreed tolerance.** The calibration of the bias is not touched: the brightness of a scene is
  decided by its exposure. A view of the demo or the template stays within half a step of the mean
  luminance its art direction gives it; if the meter moves it further away, it is corrected with
  the compensation of its scene (its `View_Volume` without bounds), never in its camera: the
  `Exposure` of a camera is for a view that exposes differently
  from its scene (a monitor, a cinematic), and the viewport does not use it except when looking
  through it.
- **Pools of light in the dark.** The meter brings to mid gray the light it sees, and in a night
  scene that light depends on how many lamps enter the view: in `night` it goes from EV100 −0.4
  looking at the stage to 4.2 under a streetlamp. A fixed compensation leaves the dark view right
  and turns off what is lit when looking at it. Such a scene carries fixed exposure (`Manual`), or
  a narrow range (`min_ev100` and `max_ev100`) if it must adapt a little. `engine.status` gives
  the `ev100` of the viewport.
- **A game without auto exposure.** In the `View_Volume` of each scene, `exposure.mode = Manual`
  with `aperture`, `shutter` and `iso` (f/16, 1/125 s and ISO 100 are EV 15, a sunny day): the
  editor, captures and the game expose the same. A camera that needs another exposure carries its
  own `Exposure`.
- The zero value of `Exposure` is Auto without adaptation and without its own exposure.
- The free editor view exposes like the scene. When it looks through a camera (`camera.set` with
  `entity`) it takes its `Exposure`, if it has one, until it moves or the scene changes; its menu
  also sets a manual EV100
  ([viewport](../../mirai-editor/references/panels.md#viewport-exposure)).

GPU flow:

- Each view has its `exposure` (`Gpu_Exposure`) and its histogram. The `exposure` pass, at the
  start of `Output`, measures and adapts; the tonemap of the same frame reads the buffer.
- `Gpu_Frame.exposure` is the one the GPU left the view in its previous frame
  (`frame_exposure_copy`), which the relative emission uses: while the exposure adapts, it stays
  one frame behind the tonemap. The CPU writes its own when there is no copy (manual exposure,
  after a discontinuity, when the compensation or the light scale changes): the last one it read
  from that generation or `exposure_first`.
- PostProcess before the tonemap sees the exposed image (the meter's mid gray at 0.18 raised by
  the bias). The debug views are not exposed.

### Exposure-relative emission

`Material_Info.emission_mode`: `Physical` (nits) or `Relative`, the value the exposed image shows
whatever the exposure: 1 is a white surface under the light the meter takes, before
the bias, and each doubling is one more EV. It is the one of unlits and the one that comes from
glTF.

- In render units it is worth `emission / frame.exposure` (`emission_render_units`); that of
  an entity's `Material_Values` takes the mode of its material. The G-buffer marks the pixel
  (`GBUFFER_EMISSION_RELATIVE`).
- **It does not illuminate:** the rays that gather light see it as zero (`hit_emission`);
  reflections and what the glass shows behind do (`MIRAI_HITS_SHOW_RELATIVE_EMISSION`).
- **It is not measured:** `exposure_histogram.comp` subtracts it, so that it does not feed back
  with the exposure.

Tests: `render/units_test.odin`. Those that read images use `UNIT_EXPOSURE` (one render unit is
`2^(EXPOSURE_BIAS - 1)` scene-linear units) or `TUNED_EXPOSURE`, with which the light limits were
set.

## Display transform

The tonemap takes the exposed image (scene-linear Rec.709) to the display with `display_encode`
and then the dither. The debug views show sRGB in [0, 1].

- **Choice.** `View_Volume.display` (`render.Display_Transform`, `scene_set_display`) of where
  the view of the game is, for every view of the scene; it travels in `Gpu_Frame.tint.w` to the
  tonemap (`display_encode_as`). Each pass that encodes computes it: a curve that bends over the
  gray axis shows a LUT in rings. Both show the meter's card as `DISPLAY_GRAY` (within 0.008), so
  a scene keeps its brightness when it changes transform; they differ in color:

  | Exposed scene-linear | PBR Neutral | AgX |
  | --- | --- | --- |
  | Card (0.249, 0.249, 0.249) | 0.209 | 0.209 |
  | Authored (0.5, 0.3, 0.2) | (0.46, 0.26, 0.16): as authored less 0.04 | (0.35, 0.24, 0.18) |
  | Bright red (5, 0.2, 0.1) | (0.99, 0.39, 0.38): G/R 0.39 | (0.96, 0.28, 0.23): G/R 0.29 |
  | Bright blue (0, 0, 10) | (0.57, 0.57, 0.99) | (0.41, 0.41, 1.0) |

  (linear display values). **PBR Neutral** (`pbr_neutral`, default) buys colors of materials as
  authored up to 0.76 and highlights that roll off toward white; it bleaches bright saturated
  light. **AgX** (`agx`: Sobotka's inset primaries, 16.5 stops of log2 from 10 below the card,
  Wrensch's fit of its default contrast, outset as the inverse) buys bright saturated light
  (fire, neon, magic, sunsets) that keeps its hue and more chroma on its way to white (table),
  at the cost of midtones up to 0.15 darker and less saturated than authored. Same cost: a few
  ALU in one fullscreen pass. A grade over either is `ColorGrade`.
- **Grading.** The built-in PostProcess program `ColorGrade` (`shaders/materials/color_grade.slang`)
  in a layer of a `View_Volume`: tint, saturation, contrast around middle gray and gamma, for the
  image and for its shadows, midtones and highlights. Without the layer nothing runs.
- **HDR.** The swapchain is SDR sRGB; PQ or scRGB are pending (issue #53).
- **Previews.** Thumbnails, document previews, their background and the UI studio encode with PBR
  Neutral whatever the scene chooses. The studio exposes by its main light (`STUDIO_EXPOSURE`); a
  preview with sun and sky, like its frame
  ([previews](materials.md#material-previews-and-thumbnails)).

- **Manual is exact.** `Manual` takes `ev100` as given in `exposure_adapt.comp` (no histogram
  nor adaptation): the same image frame after frame, under a light scale that changes too.

Tests: `render/display_test.odin` (both transforms, a manual exposure over frames) and
`render/display_calibration_test.odin`.
