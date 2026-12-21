# The vfx plugin in the editor

`plugins/vfx/editor` (`vfx_editor`) supplies all editor support for `.particle` through generic
[extension points](../../mirai-editor/references/extensions.md) (projects without `vfx` build and
run with zero particle code):

- Manifest registers `.particle` (**Particle** family, field-by-field Kai merge, `Asset_Id` fields
  containing `particle`).
- Providers: `Vfx_Clicks` (click assigns to selected emitters; drop assigns; double-click opens),
  `Vfx_Documents` (`between` hook for preview), `Vfx_Thumbnails`, `Vfx_Cards` (Logic > Particles ->
  `recipes/particles.prefab`, `scene.write` preset `particles`), `Vfx_Inspector` (`Particle_Emitter`
  section with `Particle_Override` folded `within`), and `Vfx_Api` (`particle.*` RPCs; run
  `mirai rpc describe particle` for schemas).
- `Particle_File` (`effect_file.odin`) is the editor value representation shared across document,
  inspector, and API, written through `particle_write` -> `editor.file_write` for undo history
  ([edits and undo](../../mirai-editor/references/document.md#edits-and-undo)).
- Layer bar shows automatic mode (`Stateless`/`Stateful`) and first static reason. Document merges,
  instance overrides, API updates, and preview share one type-walked path model.

## Particle_Emitter section

Code: `instance.odin`.

- Shows component fields plus an `editor.asset_box` with preview and picker (Default = built-in
  default; drop assigns). Unfolding **effect values** exposes non-`hidden` `Particle_Info` fields
  using `editor.held_field_row` (drag/picker = 1 undo step).
- Value edits write `Particle_Override` on the entity; asset/program edits write the `.particle`
  file in the same undo step. Revert returns overrides to the effect; Apply writes them into the
  effect file (disabled on Default).

## Effect preview

Code: `preview.odin`. Runs the real GPU simulation (including Vfx programs, collisions, events, and
sub-effects) — never a CPU fallback.

- `Effect_Preview` creates an isolated `host.app_world_create` world (one looping emitter + sun)
  drawn **between frames** into a texture view via `host.app_world_draw`
  ([texture views](../../mirai-rendering/references/views.md#texture-views)).
- Stateless-only effects seek in one step (rebuilding births from seed); mixed/stateful effects
  advance in frames up to `FRAME_MAX` (capped by `PREVIEW_FRAMES`) and call `vfx.restart` on
  backward seek or signature change (cutting temporal history).
- Camera frames `effect_reach` (noise/attractors/programs may exceed it). Pool capacity is
  `max(PREVIEW_CAPACITY, sum of layers)`.
- Document frames are `ui_only` (edited GPU scene stays untouched). Idle worlds free when the
  document closes, or after `PREVIEW_IDLE` frames for thumbnails.

## Particle document

Code: `document.odin`. State lives in `Vfx_Editor.document` (Preview left, Effect rows right):

- Preview renders at `PARTICLE_SIDE` px only when UI signature (time, pending `preview_values`,
  parameters, asset revision) changes. Playback uses `editor.asset_playback_strip` over
  `particle_span`.
- Rows reflect `Particle_Info` `group` tags (skipping fields where `effect.particle_field_applies`
  is false); per-field eye toggles `hidden`. Program parameters come from the renderer catalog
  (undeclared stored parameters show a remove button).
- Pending edits commit via `particle_write` on widget release (validated by `particle_program_check`
  and `particle_validate`; rejections toast and revert rows). External reloads/undo update
  untouched fields and replace parameters/hidden whole.

## Debugging

- `particle.inspect` reports per-layer static `mode` and `mode_reason`;
  `particle.instance.inspect` and `particle.pool.inspect` report effective runtime mode (including
  [promotions](vfx.md#automatic-layer-mode)). Stateless layers sample up to `WATCH_MAX` (1024)
  analytical instances without GPU readback.
- `render.particle_zombie_layer` checks active/preview layers with a live in-frustum center ahead
  of scene depth covering zero pixels across all views (`audit_layer` skips hidden/culled/inactive/
  lights/non-silent channels/program births/grid inputs/manual-only layers).
- Stateful inspection (`watch.odin`, `inspect.odin`) watches one world at a time (`Particle_Watch`,
  expiring after `WATCH_FRAMES` idle frames or world end), reading back `vfx.emitter_ranges` rows
  and reflected `Program.attribute_fields` from `Simulate`. The GPU counters cover every slot.
  `gpu.sample_slots` gives the first slot and count of the last `WATCH_MAX` slots read at most.
  Samples retain their slot in the emitter. Non-finite fields in this sample report `vfx.nan`
  (NaN lifetimes count as alive).
- `particle.instance.inspect` waits `WATCH_WAIT` frames on first watch to answer in one call and
  reports `why` (`instance_why`: `unresolved`, `invalid_program`, `hidden`, `culled`, `pool_full`,
  `missing_resource` / `vfx.resource_missing`, `zero_alive`, or draw pass `gbuffer`/`blend`).

## Thumbnails

Code: `preview.odin`. Uses a separate `Vfx_Editor.thumbnail` preview world rendered between frames
at half-lifetime (`PREVIEW_THUMBNAIL` px), keyed by `Effect_Shown` in `Thumbnail_Subject.data` and
cached in `.mirai/thumbs` ([previews](../../mirai-editor/references/panels.md#previews)).
