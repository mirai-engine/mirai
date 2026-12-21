# Units, exposure and display

## Units

Photometric units matching `KHR_lights_punctual`:

- **Sun:** illuminance in lux (`Sun.illuminance`).
- **Point / Spot:** luminous intensity in candelas (`intensity`).
- **Rectangle:** face luminance in nits (`Rect_Light.luminance`).
- **Sky, background, emission:** luminance in nits (except
  [exposure-relative emission](#exposure-relative-emission)).

**Render units:** luminance in nits x scene `light_scale` (power of 2 bringing peak light near 1
with hysteresis so fp16 targets preserve day and night equally; irradiance stored as lux/pi,
[BRDF](materials.md#brdf)). Conversion happens in one place: `scene_light_update` (local lights),
`view_begin` (sun/sky/background), and `render_units` in shaders (emission). Light-scale changes
rescale histories/probes via `history_scale.comp` without resetting. `light_cutoff` measures in
exposed units so a bright distant sun never cuts a dim indoor lamp. Without GI, ambient is sky
only (zero constant floor).

## Exposure

`Camera.exposure` / `Exposure` component (`render.Exposure`): every view exposes `EXPOSURE_BIAS` EV
above its meter/camera so PBR Neutral (less `DISPLAY_NEUTRAL_OFFSET`) maps a mid-gray 0.18 card to
`DISPLAY_GRAY`. Never alter `EXPOSURE_BIAS`; adjust scene brightness via `View_Volume`
`compensation` (not camera `Exposure`, which is for views differing from their scene).

- **Manual:** Fixed `ev100` (from `aperture`/`shutter`/`iso` via `ev100_of`, or
  `engine/render.ev100_for_gain`), exact frame-to-frame even across light-scale changes (no
  histogram/adaptation). Recommended (or narrow `min_ev100`/`max_ev100`) for night scenes with
  isolated lamp pools.
- **Auto:** Incident-light metering (`exposure_histogram.comp` pre-TAA) divides non-emissive pixel
  light by reflectance (so white/dark rooms do not pull to mid-gray). Physical emission counts;
  relative emission is subtracted. Sky pixels meter a horizontal gray card under sky+sun
  (`sky_card`, crossing `frame_eye_medium` underwater; skipped in ortho). `exposure_adapt.comp`
  converges geometric mean (trimmed extremes) clamped to `range` via `Time` (exponential) or
  `Speed` (`adaptation == 0` is instant).
- **Discontinuities & captures:** Cuts, `scene_world`, view-count changes, and scene shader reloads
  snap exposure immediately (`exposure_generation`). Captures wait while
  `renderer_exposure_settling` exceeds `EXPOSURE_SETTLED` (within `CAPTURE_LIGHT_MAX`).
- **Precedence:** (1) camera `Exposure.own`, (2) enclosing
  [`View_Volume`](../../mirai-gameplay/references/libraries.md#render) (editor/captures use main
  view), (3) `EXPOSURE_DEFAULT`. `View_Exposure.tint` multiplies post-exposure in tonemap.
- **GPU flow:** `exposure` pass runs at start of `Output`; `Gpu_Frame.exposure` lags 1 frame for
  relative emission while adapting (CPU-written on manual/discontinuity). HDR PostProcess sees
  exposed mid-gray (0.18 + bias); debug views are unexposed.

### Exposure-relative emission

`Material_Info.emission_mode = Relative` (default for unlit and glTF): `emission / frame.exposure`
in render units (`GBUFFER_EMISSION_RELATIVE`). Value `1` matches a white card before bias; does not
illuminate GI (`hit_emission` = 0) and is excluded from auto-exposure.

## Display transform

Computed analytically in every encoding pass (no LUT) via `display_encode_as` (`View_Volume.display`
in `Gpu_Frame.tint.w`). The final pass adds triangular dither of up to one 8-bit step using a fixed
screen pattern and the inverse triangular CDF. Black and white stay exact. Both curves match
`DISPLAY_GRAY` on the gray card.

- **PBR Neutral** (`pbr_neutral`, default): preserves authored material colors up to 0.76 and rolls
  highlights toward white (bleaches bright saturated emitters). Always used by previews, thumbnails,
  and UI studio (`display_encode`).
- **AgX** (`agx`): Blender's default AgX in Godot's SDR form (Rec.2020 inset, allenwp curve with
  contrast 1.25 and white 6.5 stops over gray, outset with its purity restored). Highlights roll
  off over more stops and bright saturated lights (fire, neon, magic, sunsets) keep their hue
  toward white, with slightly darker/desaturated midtones. The card enters the curve as
  `AGX_CARD`.
- **Grading & HDR:** Built-in PostProcess `ColorGrade` grades shadows/midtones/highlights over
  either transform. Swapchain is SDR sRGB (HDR PQ/scRGB pending, issue #53).
