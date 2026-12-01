# Light

The lights, the sun and the sky reach the renderer as always and the surfaces are drawn unlit until
the phases of light of the [plan](../../../../docs/PLAN_RENDER_REWRITE.md): `light_around`
(`scene.slang`) is the one light of `shade.comp` and of lit particles, what the sky gives from
everywhere.

## What the scene holds

- `Light_Desc`: spheres, capsules and spots in candelas, rectangles in nits
  ([units](display.md#units)); `texture` it projects, `indirect` and `scattering` shares,
  `shadowless`. `Gpu_Light` keeps them (`render/lights.odin`).
- **Dynamic lights** (`frame_dynamic_lights`, `pass_dynamic_lights_copy`): up to
  `DYNAMIC_LIGHTS_MAX` shadowless point lights an extension writes on the GPU each frame, in the
  tail of `SLOT_LIGHTS`.
- **Worlds.** `scene_world(r, world, fresh)` names the world the next frames show: another one
  starts with a light scale of its own (`scene_lights_settle`, before the frame), cuts the histories
  and sets its exposure at once.

## Sky and sun

`shaders/include/scene.slang` reads enabled
[`Sky`](../../mirai-gameplay/references/libraries.md#render) (`sky_environment`; disabled = black):

- `Sky.luminance` (nits): gradient or multiplier for equirectangular BC6H `Sky.image` (sun painted
  out; rotated by `Gpu_Frame.sky_orientation`, mip by `spread` up to `SKY_GATHER_LEVELS` before
  last). Transitions blend `sky_from`/`sky_from_map`.
- **Sky programs** (`render/sky_program.odin`, `//! mirai sky Name`): `Sky.material` names a `.mat`
  whose Sky program gives the sky's color per direction in image values (`Sky.luminance`
  multiplies it, exposure and light scale unchanged). `sky_bake__<Name>.comp` (`//! per sky
  program`, no stage without a program) draws a mipped `SKY_BAKE_WIDTH` x half RGBA16F
  equirect in a texture-table slot, which `view_begin` reads in place of `sky_texture`, so every
  consumer above is unchanged. Drawn at frame start when program or params change,
  or the sun (in sky space) turns more than `SKY_SUN_TURN` (a finest texel) under a program whose
  `sky_probe` found it reads the sun (`abi.Program.sun`);
  turning the sky draws
  nothing. Two slots (on and `sky_from`) blend program changes. Memory: 22.4 MB per slot image; the
  22.4 MB staging lives only from a frame that bakes to the next that does not. Until a slot's
  stage is made it shows the gradient; an edited program keeps its last image until redrawn. Lit
  `atmosphere` still wins (`render.sky_material`). Not per pixel: sharpness is the bake's; no
  `time` (animated skies are the next form).
- **Functions.** `sky_radiance(dir, spread)`, `sky_seen(dir)` (adds sun
  disc `Settings.sun_radius`, capped at `SUN_DISC_MAX`, + halo when `Sun.disc`),
  `sun_light(position)`.
- **Background.** `use_background` shows `background`/`background_image` in `sky_shown` and
  `sky_reflected` (lerped to `sky_radiance` by roughness) while `Sky` keeps lighting; suppressed
  under lit atmosphere; not blended in transitions. `background_image` without `use_background`
  reports `render.sky_background`. `background_behind` and `renderer_set_backdrop` show behind the
  scene only, not in reflections.

### Atmosphere

`air.slang`, `render/air.odin`: Hillaire 2020 physical air (`Sky.atmosphere`, `Sky.air` Rayleigh,
Mie, ozone tent, `AIR_EARTH`; `Air.altitude` = y=0 over ground). Needs an enabled `Sun` for light.

- **Tables (`AIR_*_TEXTURE` after DFG).** Created lazily, unit-sun normalized: transmittance +
  multi-scatter (`air_frame`, on air change); per-window-view sky row (`air_view`, texture views
  share row 0; rebuilds on sun height, air or eye altitude > `AIR_SKY_ALTITUDE_TOLERANCE`).
- **Sun & aerial.** `Sun.illuminance` is ground-overhead; above-air multiplies by `air_overhead`;
  `sun_light` applies altitude transmittance + horizon disc cut. `Targets.aerial`
  (`air_aerial.comp`, to `AIR_AERIAL_DISTANCE`) updates on camera/sun/air change, applies in
  composite (additive with `fog` plugin in `Lit`), skipped by glass/blends. Fixed integration steps.

```odin
render.scene_world(r, world_id, fresh = false)
render.scene_set_indirect(r, 1.0)
sun := render.Sun_Desc{
    direction = {0.4, 0.7, 0.5}, color = {1, 1, 1}, illuminance = 100_000,
    enabled = true, disc = true, indirect = 1, scattering = 1,
}
render.scene_set_environment(r, sun, {sky_atmosphere = true, air = render.AIR_EARTH})
```
