# Layers, actions and warping

The layers, actions and warp windows of a `.character` compose in one stack over the base
(locomotion or `Animation.clip`). Gameplay queues requests in `Animation_Requests` and reads
`Animation_Events`.

## The layer stack

`Action_Profile.layers` evaluate in order over the base (`Stack_Playing.asked` records what each
slot plays; `layers_advance`, `pose_layers` and curves read only that):

- Each layer plays a clip (optionally from another `.anim`), an
  [additive space](animation.md#additive-spaces), or stays empty until an action plays in it.
- `over` restricts a layer to <= 4 branches (bone, `@part`, or `@region`; none = whole body) with
  optional `depth` feathering (`1/depth` per bone; max wins on overlap; computed on bind). `mode`
  is `Override` or `Additive` (delta from `reference` s of `reference_clip`, or own clip for
  unanimated bones). `mesh_space` evaluates rotations in rig space (so Override keeps orientation
  independent of parent lean and Additive aim offsets turn around rig axes). `sync` phase-locks to
  base via markers.
- **Parameters:** layer names act as `0..1` weights (fading over `fade`), and space axis names
  drive sample coordinates (clamped). [Chooser filters](animation.md#locomotion-by-motion-matching)
  read the same parameters before clamping. Values from `set` persist in world state even when a
  different row wins. They are copied with the world and omitted from saves. Unknown names emit
  `animation.parameter`.
- Slot 0 is whole-body actions (under all layers, over matched/clip base); slot `n` is layer
  `n - 1`. Invalid layer refs emit `animation.layer_{clip,bone,reference,space}`.

## Profile and authoring

- Each action names its clip, `layer` (empty = whole body), root policy, weight, positive speed,
  fades, priority, cancellation, `entry` (start, base time, or marker phase), `exit` (fraction,
  `exit_marker`, or final section), `wrap` (`Once`, `Loop`, `Hold`; `Finish_Section` lets loops
  finish their current section), and `clock` (`Own` obeys `core.Own_Pace`; `World` runs in world
  time while entity time is dilated).
- Layer and action names are unique; section names are unique per action. **Spans live on the
  clip:** sections and windows are duration markers (`animation.marker.set`) referenced by name so
  retiming keeps them aligned (missing -> `animation.action_section`). `next` links sections on
  the same clip (empty ends action); jumping sections pose-to-pose avoids crossfades.

### Suppression and overlay slots

- `suppress_layers` fades with action weight to attenuate `Locomotion`, `Layers`, `Aim`, `Look`,
  `Grounding` and `IK` (other actions and command clips keep full weight; concurrent suppressions
  multiply).
- `span_suppressions` (authored in `animation.action.set`) add suppression flags only while a
  named section/window span is open, releasing on close (or over `fade_out` if the action ends;
  removed open spans on reload emit `Span_End` once).
- `play_overlay(requests, entity, slot, clip)` uses slots `0..3` above the authored stack
  (optional `mask`, `additive`), with `blend_overlay` (changes weight without restarting clock)
  and `stop_overlay`.

## Requests and lifecycle

`play`, `play_at`, `stop`, `set` and `look` queue in `Animation_Requests` and serve in
`animation_sample`. On a plain `.anim` prop/weapon, `play` runs the named clip once and `stop`
(by name or nonzero serial) stops it same tick.

- `serial := play(...)` returns a nonzero serial (0 on failure). Pass nonzero serials to `stop`
  (with optional matching name; stale serials are ignored). `Action_Progress` preserves active
  serials across saves (`action_serial` / `action_playing` query live state).
- **One priority rule:** `play` takes its slot if empty or if `priority >=` active action and its
  cancel policy permits (`Allow` immediate, `Finish_Section` deferred, `Deny` refused); `stop`
  follows the same policy. Slots are independent. Re-playing an active action with a section jumps
  there keeping the same serial; `next_clip` chains on the tick after natural completion.
- **Driven (`play_at`):** sets elapsed seconds from a driver (e.g. cinematics), always starting
  at clip start regardless of `entry` so playback and scrubbing match; advancing forward fires
  crossed markers, seeking backwards/jumping does not; never recorded in `Animation_Played`.
- **Inertial blends:** slot changes (action start/end/interrupt, layer clip change) switch
  immediately to the new clip and blend via
  [std/anim inertialization](../../mirai-std/references/anim-motion.md#inertialization)
  (`stack_inertia_apply`). Each bone blends over the shortest time among slots affecting it
  (cuts zero those bones' offsets; unposed/rebound rigs snap). Whole-body root velocity deltas
  decay inertially (`stack_root_inertia`) unless cut or driven purely by physics.
- **Networking:** owning end (`core.owned`) logs accepted `play`/`stop`/sections per slot in
  `Animation_Played`; replicas (`core.Remote`) force-play unseen records at elapsed tick offset.
- **Events (`Animation_Events`):** ordered log of `Marker`, `Started`, `Ended`, `Interrupted`,
  `Section`, `Span_Begin`, `Span_End` (hash ids; overflow -> `animation.events_lost`; rejected
  requests -> `animation.action_*`). Changing or reloading the set interrupts active actions and
  blends layers back over `fade_out`.
- **Memory:** discovered via `core.changes` of `Animation`; copies hold no host-cache pointers;
  OOM on plan prepare keeps previous plan/state and retains queued requests.

## Root and movement

- `Extract` and `In_Place` require slot 0 or an unmasked `Override` layer and a clip whose root
  bone matches the base root bone (else `animation.action_clip`). Sampled-stage `Pose_Source`
  entities delegate actions to their source rig.
- **One channel:** `stack_root` blends each root-policy layer's delta over base by pose weight
  (`In_Place` blends reference root so partial weight keeps underlying motion).
- **Action `body_move`:** `animation_body_motion` extracts the combined share of `body_move`
  layers (mirrored and warped) and `animation_physics` submits it as a 1-tick layered move on the
  `Character`. Velocity uses own time and drops the vertical unless `body_vertical` is set.
  Set `no_collide=true` with `body_move` to move the ghosted capsule through obstacles. The
  largest contributing action determines the mix, vertical and collision policy. Each sample
  expires after one world tick, even in slow motion. A continuous final interval still warps.
  A pause, held endpoint, seek or cancellation fade supplies no further body movement.
- **Whole-clip `Root_Motion_Body`:** `animation_physics.Root_Motion_Body` converts full
  `animation_root_delta` into a layered move + yaw `turn` (above `ROOT_TURN_MIN`). The bridge picks
  one source per tick, first an action with `body_move`, then the vertical override of a mantle,
  then the whole clip with `Root_Motion_Body`.
- `action_clock` supplies the `Motion_Clock` of any action carrying >= 50% of root weight to
  warping; discontinuous section jumps or fading cancellations suspend warping for that step.

## Warping

Root-motion warp windows (`Motion_Profile`) and pose adaptation (`Pose_Warp_Profile`) live on the
`.character` set (`Motion_Runtime` copies for Play/rollback, discovered via `core.changes`). Math:
[std/anim](../../mirai-std/references/anim-motion.md).

- **Warp windows (`Motion_Window`):** correct root delta toward a
  [spatial target](animation-rigs.md#spatial-targets) over a named duration marker on the leading
  root clip (axes in rig space; translation/rotation intersected with root channels). Moving
  targets track continuously unless `freeze_target=true` (snapshots first resolved sample per
  window; pause keeps snapshot, seek clears). `Root_Warp.max_scale` caps translation stretch (0 =
  unclamped).
- **Pose warping (`Pose_Warp_Profile`):** rotates pelvis (counter-rotating spine) and scales leg
  stride from each hip before grounding/constraints, flipping travel past 90 deg so backward walks
  never invert pelvis. Fades out below `MOTION_WARP_FADE_SPEED` and springs turn/stride changes so
  starts/stops stay smooth.
- **Requests & order:** `animation_physics` supplies the `mantle` window target automatically from
  `Mantle_State.to` for one sample at a time while climbing. Any action can use a named
  `motion_target` in any mode. Pass `one_tick=true` to renew it per sample. Otherwise it and
  `motion_locomotion` persist until replaced or disabled. Bone and socket targets read the
  previous tick's pose. A missing target stops warping.
  `motion_apply_root` skews the delta for the next drive in proportion to remaining movement on
  warped axes (falling back to time when stationary) across multiple windows in time order,
  weighted by leading `Motion_Clock` contribution.
- **Limits:** windows advance forward only (seek, pause, zero dt leave delta unwarped; reverse or
  `> 1` duration step publishes `Unsupported_Clock`). Physics collisions may still block arrival.
- **API:** author via `animation.motion.set`, supply runtime targets/locomotion via
  `animation.request` in Play/Simulate, and inspect active window/residuals via `animation.inspect`
  (`Motion`).
