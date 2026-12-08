# Plugin `abilities`

`plugins/abilities/runtime`: `abilities.odin` (names, rows, component, queues), `check.odin`
(what makes a sheet valid and how to fix it) and `step.odin` (`abilities_step`).
`plugins/abilities/editor/api.odin`: the `abilities.*` methods.

## Sheets

An `Ability` is a row of game data; its fields read top to bottom as the sheet of a technique. The
plugin declares `Ability` and `Ability_Kit` in its `assets/` (`ability.records`,
`ability_kit.records`, without rows), whose columns hold the types of `abilities.odin`; a game
writes its rows in tables of its own (`records.create` with `rows_of`).

- `input`: the input action of the seat that drives the user and when it fires: `pressed`,
  `released` (after being held at least `hold` seconds), `held` (the tick it reaches `hold`
  seconds) or `down` (every tick). `none` starts only by request, by `next` or by an effect.
  - `input.after`: while another ability runs, the input counts only from this many seconds into
    it; earlier it is ignored (Mantis `InputWindowDelay`). The release of the press that started
    the running ability does not fire the follow-up.
  - `input.wait`: `buffer` keeps a fired input the kit's buffer seconds; `running` also keeps it
    while the ability that ran when it fired goes on, so it starts on the first tick of a cancel
    window of that one however far it is (a combo's next technique pressed before the branch).
    It leaves with that run: an interruption or a cancel drops it after the kit's buffer.
- `requires` (all of them) and `blocked_by` (any) are status masks; `modes` are locomotion modes
  of the user's `Character` it starts in (none: any); `costs` take `amount` from attribute bases
  when it starts (it cannot start with less) and `per_second` while it runs after that, as the
  rate of the base, completing on the tick the attribute is spent; `cooldown` is per ability row.
- `conditions` hold while what their `kind` measures is within `at_least`..`at_most`, a bound at 0
  being none: `attribute` (its current value), `speed` (m/s across up relative to the ground),
  `forward_speed` (that speed along where the `Character` faces, negative going back: `at_most`
  -1 is going back at 1 m/s or more) and `move_forward` (the share of the move input toward where
  it faces: 1 ahead, `locomotion.SPRINT_FORWARD` 0.5 at the edge of the 60 degree cone a `Walk`
  sprints in, 0 sideways or without a move, -1 back). Where it faces is the yaw of its
  `Locomotion_State` once taken, else its `World_Transform`; with neither a condition on facing
  does not hold. `move_forward` is the input gate of a sprint (as Fortnite and UE check the
  input): `forward_speed` 1.5 at 5 m/s still holds 70 degrees off. `ability_check` refuses bounds
  no value meets (crossed, an attribute or a speed under 0, a share past -1..1).
- `maintain` re-measures a condition every tick the ability runs, on the statuses and values of
  that tick (its windows included), and completes it on the tick it stops holding. In
  `pause_modes` the conditions on movement (every kind but `attribute`) are not measured; an
  `attribute` one is (energy lost in the air ends a sprint).
- `pause_modes`: while the `Character` is in one of them its `per_second` costs take nothing and
  its maintained conditions on movement wait (a sprint in the air); it needs one of them to pause.
  `end_modes` with `end_grace`: it completes once the `Character` has been `end_grace` seconds in a
  row in one of them (a sprint that runs off a cliff); leaving them starts the grace again.
  `cancel_modes`: it completes the tick the `Character` is in one of them (a sprint that a slide
  ends), with no grace; a mode in it and in `modes`, `pause_modes` or `end_modes` is refused.
- What the game decides about the world (a ledge ahead, a target in sight) is not a condition: a
  step of the game asks its query (`locomotion.ledge_ahead`) and uses the ability
  (`ability_use`), or gives the user a status the ability `requires` with an effect.
- `duration` in seconds; `hold` ends it when its input is let go.
- `action` names an action of the user's `.character` (of its wielder's, for a weapon without an
  `Animation`): in its layer over locomotion, or over the whole body when it names no layer; on a
  user whose `Animation` plays a plain `.anim` (a weapon's reload), its clip of that name, once.
  Empty plays nothing.
- `windows`: spans `[from, to)` in seconds from the start inside the duration, or bound by clip
  span name (`span`, mutually exclusive with `from`/`to`) opened/closed by `Animation_Events`
  `.Span_Begin`/`.Span_End` of the ability's action (unnamed clips match only when `action` is
  empty). `clock` says what the seconds count: `world`
  (the fixed step) or `own`, the user's own time (`core.Own_Pace`) as its animation counts it, for
  a window that follows a clip played slower or faster (the branch of a charge clip in slow
  motion). An `own` window may close after the duration; the end of the ability closes it. A window
  can at the same time accept abilities by tag (`cancel_into`), put the user in statuses, modify
  one of its attributes (with optional `ramp_in`/`ramp_out` durations), carry a hitbox with its
  effect (and per-target-class `target_effects` matched against `scene.Tags`), move its `Character`
  with a layered move along the axes it faces when the window opens, hold the user's `Ability_Held`
  at its socket (`attach`), carry a cue id (`cue`) for the game, and play `on_begin`
  (`audio.Cue`) at the user when it opens: a window from 0 plays at the start. A window with
  empty `span` and `to` at 0 is unused.
- `next`: a candidate when it completes (a charge that ends in its dash). It is checked in the
  statuses the windows gave on the last tick the ability ran, so a dash that `requires` the
  charging status of its charge (and so never starts while idle) still starts as its `next`.

## Rays and weapons

- **Ray hitboxes** (`Hitbox_Shape.Ray`, `rays.odin`): cast once, the tick their window opens, as
  `ray` says: `range` (0: `RAY_RANGE`), `radius` (a sphere swept along it), `spread` (half angle
  of a cone) and `pellets` (up to `RAY_PELLETS`), `from` the aim of the seat that drives the user
  (`input.aim`, never a camera) or from the user at `center` along its -Z. The spread is seeded
  by the tick, the user's `core.Id`, the run's start tick and the pellet: every end and every
  resimulation cast the same rays. `abilities_step` only writes the pellets in `Ability_Shots`
  (`SHOTS` a tick); `abilities_shots`, after it, resolves each through the physics query and then
  the hit zones of what it reaches (`anim.Hit_Zone_Set`), passing through a collider beside every
  zone of its entity, and applies the effect the target's `scene.Tags` and the zone's tags pick
  (`target_effects`): a headshot is a row. Each pellet is a `Shot` event (origin, point, normal,
  distance, target or none, zone) and a `Hit` when it reached something; only the end that decides
  the user applies effects, the others show them. Lag compensation fills `resolved` before:
  [network](#network).
- **Self hitboxes** touch their own user once when their window opens: a reload that refills a
  magazine. One without an effect only kicks.
- **Kick** (a hitbox field): yaw and pitch the look of the body that aims turns by over the window
  that holds it (`input.look_kick`, evenly by tick, at once on a span or the own clock); a later
  window with the opposite brings it back. It moves the aim through the `Move_Input` look that a
  camera looking with the body follows.
- **Muzzle**: `on_begin` of a window with a hitbox plays at its `socket` (a socket or bone of the
  user's skeleton, of the rig its `Bone_Attachment` is on, or of its wielder), or at a ray's
  `center` in the user's axes; a body ray starts at the socket too.
- **A weapon is a user of its own** with `Ability_Wielded` (`ability_wield`, or authored in a
  prefab): the wielder's seat drives and aims it, the wielder's statuses gate it, its moves move
  the wielder and its actions play on it unless the weapon has an `Animation`. Its attributes (a
  magazine), cooldowns, timers and durability are its own replicated rows, so they go with it from
  hand to hand and roll back, and it fires beside whatever the wielder's own user runs. A change
  of wielder cancels the ability the weapon runs.
- The recipe: `templates/game` (`assets/weapon`, `game_equip`). Ammunition apart from the
  magazine, fire modes beyond the triggers, and the HUD are the game's.

An `Ability_Kit` lists the abilities a user starts by input, the seconds an input waits in the
buffer and the tags that may `interrupt` any running ability (reactions, death). A weapon swap is
`ability_kit_set`.

Times are seconds in the sheet and ticks of the fixed step at run time (rounded; a window lasts at
least one tick). The duration, `input.after` and `world` windows count ticks of the world; `own`
windows count `Ability_Local.own`, the ticks of the user's own time since the start (each tick adds
`core.pace_of`). An `own` window shorter than the user's pace per tick can be passed over.

## Selection

Each tick, for a user its end decides:

1. The running ability advances to `local = tick - start`: windows that open or close at `local`
   emit their events, a window with a move asks for it on opening; at the duration it completes
   and `next` becomes a candidate; a `hold` ability whose input is up, one in its `cancel_modes`
   or past its `end_grace`, and one whose `per_second` costs cannot pay complete. Then statuses and
   values are derived (below) with its windows of this tick, and one whose maintained condition no
   longer holds completes and they are derived again without it.
2. Each kit ability whose input fires enters the buffer with its tick, unless another ability runs
   and is not yet `input.after` seconds in; requests enter it the same way (`ability_use` waits as
   the sheet's `input.wait` says; an effect's `use`, the kit's buffer). An entry leaves after the
   kit's buffer seconds (with `wait` `running`, once the
   run it came in is also over) or when its ability starts.
3. Every candidate is checked, on the statuses and values of this tick: requirements, modes,
   conditions, costs, cooldown and, while another ability runs, an open window of that one whose
   `cancel_into` has one of its tags, or the kit's `interrupts`. Of the valid ones the highest
   `priority` starts; on a tie, the one buffered first.
4. Starting interrupts the running one (its open windows close and their moves are removed, its
   animation stops unless the new one plays one of the same kind), takes the costs, starts the
   cooldown, fires the animation and opens the windows at 0.
5. Open hitboxes touch each entity once per window of that use. A hitbox open on the tick before
   is also tested at up to `HITBOX_STEPS` poses between the user's `World_Transform.previous` and
   its place, spaced at most its smallest half extent apart along what its farthest point moves
   and turns: a dash at 80 m/s or a fast swing hits what it crossed between two ticks. The tick a
   window opens it is tested only where the user is, and a teleport (`core.place`) moves the
   previous pose with it (`core.Jumps`), so neither sweeps across where the user was.

Why a candidate does not start is `start_block` (`Ability_Block`), which `abilities.inspect`
reports for each ability of the kit.

## Attributes and effects
- `Ability_User.speed`, `jump` and `acceleration` name the attributes whose current values scale
  the locomotion of its `Character` (`locomotion.set_speed_scale`, `set_jump_scale`,
  `set_acceleration_scale`, asked when the value changes). A sprint with an energy bar is then
  data: a `hold` ability on the sprint action, `modes` walking, a condition on the energy left, a
  cost `per_second`, `pause_modes` and `end_modes` falling with an `end_grace`, windows whose
  `modify` raises speed, jump (with `ramp_in`) and acceleration attributes, and energy `regen` with
  `regen_delay`. A jump off a ledge with a boost is an ability with a `speed` condition and a
  window whose additive `move` adds to the jump of the walk, which a step of the game uses when
  jump is pressed with `locomotion.ledge_ahead` true. The recipe is `templates/game`
  (`movement.records`, `game_ledge_jump`); `movement_test.odin` tests the same sheets.
- A sprint that holds only while moving forward is a maintained `move_forward` condition at least
  `locomotion.SPRINT_FORWARD` (and `pause_modes` falling, so the air does not end it); one that a
  slide ends names `MODE_SLIDING` in `cancel_modes`. A sprint ability owns the `sprint` action
  while the `Walk`'s `sprint_speed` is at most its `max_speed` (`WALK_DEFAULT`: 0): the walk then
  never sprints on it, and the speed attribute is the one scale.
- A cost or a gate on a change of mode while the sprint runs (a jump or a slide that spends
  energy) is a step of the game that reads `locomotion.Locomotion_Events` (`entity`, `from`,
  `to`, one per change) and applies an `ability_effect` that takes it; a jump blocked by an
  attribute is a `jump` attribute at 0, which `set_jump_scale` makes refuse the jump. Locomotion
  stays below abilities and holds no economy.
- What those sheets cannot say: an exponential ramp (ramps are linear), a grace that counts only
  the descent of a jump (`end_grace` counts the whole time in the air), a slide refused by an
  attribute (only the jump has a scale that stops it), and, of the ledge jump, an upward push, a
  cap on the speed and a least time at speed before it (the boost is a layered move of a few ticks
  that air control then brakes).

- `Ability_User.attributes` are entries of an attribute, the base it starts at, its max (0: none),
  its regeneration per second and its `regen_delay` (seconds to wait after the last cost, negative
  effect or drain before positive regeneration resumes, which also waits while a drain runs). The
  bases live in `Ability_State` as a line from `since` (`bases` plus `rates` per second, kept in
  0..max, `ability_base`); `rates` are regeneration less the drains of the running ability, and
  change only when one starts, pauses, stops or resumes. `Ability_Local.values` are
  `(base + add) * (1 + more)` over the modifiers of the timers and of the open windows (each
  weighted by optional `ramp_in`/`ramp_out`); `Ability_Local.statuses` join the statuses of the
  timers and of the open windows.
- An `Ability_Effect` adds `amount` (times the current value of the source's `scale_by`
  attribute, if named) to the base of an attribute of its target, at once or every `period` while
  it lasts; grants statuses and a modifier for `seconds`; gives a `knockback` velocity along the
  axes of its source as an override layered move of the target's `Character`; may filter by target
  `scene.Tags` (`target_tags`); and may ask the target to `use` an ability (a hit reaction, which
  reaches a running ability through the kit's `interrupts`). An `Ability_Hitbox` may declare up to
  four `target_effects` matched in order against the target's `scene.Tags` before falling back to
  its default `effect` (`hitbox_effect_for`). The `on_hit` cue of the effect it picks plays at
  the target on the hit tick.
- What lasts is a timer of the target. Its `tags` say what it is: an effect with the same tags
  applied again stacks up to `max_stacks` (its modifier and periodic amount count once per stack)
  and lasts `seconds` from then, keeping the phase of its period. `remove` ends the timers with
  any of its tags (a cleanse). A target in any status of `blocked_by` takes nothing from the
  effect: immunity is a status, granted by a window (a dodge) or by another effect. A timer that
  starts or ends emits `Effect_Begin` / `Effect_End` with its cue.
- A hitbox's effect and `ability_effect` go through `Ability_Requests` and apply at the start of
  the next tick. A base that falls to 0 emits `Depleted`.

## What it asks of others

- `Ability_Events` (a log: each reader gets what is new to it): `Started`, `Completed`,
  `Interrupted`,
  `Canceled`, `Window_Begin` and `Window_End` with the window and its cue, `Hit` with the target,
  `Depleted` with the attribute, `Effect_Begin` and `Effect_End` with the cue of a timer (at the
  end that decides the user). VFX, sound and camera shake are the game's answer to cues.
- Animation: `anim.play` / `anim.stop` of the action of the user's `.character` that `action`
  names. The animation action should allow
  cancellation: the ability decides the timing and the animation follows. An ability interrupted
  or cancelled stops its action unless the one that follows plays the same action: in another
  layer nothing else would end it, and a looping section would play on.
- Movement: `locomotion.add_move` with the window's velocity and length, `remove_moves` when the
  ability ends before the window closes; knockback is a move of the target. The dash is a layered
  move, not a teleport.
- Hitboxes: `phys.overlap_box`, `overlap_sphere` and `overlap_capsule` at the user's
  `World_Transform` (and between it and its `previous`, above), against the physics of the tick
  before. They keep what moves and, of static bodies, only `Ability_User`s (a training dummy):
  ground and walls never fill `HITBOX_RESULTS` or `USER_HITS`. Tests pass their own overlap to
  `abilities_tick`. Rays: `phys.raycast` or `phys.sweep`,
  then `anim.hit_zones_ray` against the zones the animation placed on the pose of the tick before.
- Held props: an `Ability_Held` on the user names an entity with a `Bone_Attachment` on it (a
  weapon), the `socket` the windows with `attach` hold it at and the `blend` (0 to 0.2 s). Each
  tick, on the owner and on replicas, the socket is derived from the running ability and asked with
  `anim.attach`, which does nothing while it is already there: an ability that ends or is
  interrupted leaves it at the socket of its `Bone_Attachment`, whatever events were missed.

## Network

- Replicated: `Ability_User` (authored), `Ability_State` (the run and the line of the bases) and
  `Ability_Tracking` (cooldowns, timers, regeneration deadlines), all written only when they
  change: a steady sprint sends nothing. `Ability_Local` is never sent: each end works it out from
  those rows, its input and its animation, and its run fields start again when another run arrives
  (a replica takes `own` as its pace times the ticks since the start). A rollback copies the rows
  and the queues with the world and repeats the ticks; the sheets are the same rows in every world.
- Only the end that decides a user (`core.owned`) applies requests to it, starts, ends and hits:
  a client predicts its own character, the server decides the rest. A replica derives its
  statuses and the window events from the ability and start tick the network gives it, and casts
  the rays of its windows only to show them.
- `Ability_Wielded` is replicated: a weapon's rows go with it, and a client predicts the weapon
  its connection owns as it predicts its character.
- Lag compensation (`abilities_multiplayer`, an automatic bridge): on a server it keeps the hit
  zones of every entity with `multiplayer.Rewind` per tick (464 bytes an entity, a ring as deep as
  `Rewind_History`) and, between `abilities_step` and `abilities_shots`, judges each pellet a remote
  seat aimed at the tick its player saw (`multiplayer.rewind_tick`): against those zones then
  (interpolated), the colliders then without zones, and the rest of the world now. The game calls
  nothing.

## API

- Authoring is `records.*` on the `Ability` and `Ability_Kit` tables, by row and field names.
- `abilities.check`: every row checked as the game runs it, with table, row and how to fix it;
  also references to rows that no table has (`next`, an effect's `use`, a kit's abilities).
- `abilities.inspect {entity}`: kit, running ability, seconds (`own_seconds` of the user's own time)
  and open windows, statuses, attributes with base and value, buffer (`waits_for_running` on an
  entry kept by its run), cooldowns, timers and what blocks each ability of the kit.
- `abilities.use {entity, ability, table?}`: in Play, asks a user to start an ability by row name.

## Verification

`plugins/abilities/runtime/abilities_test.odin`:

- `a_blade_combo_hits_once_per_window_and_branches_only_inside_cancel_windows`
- `a_charged_dash_spends_charges_and_is_blocked_without_them`
- `a_copy_of_the_state_halfway_runs_the_same_future_and_a_cancel_leaves_nothing`
- `invalid_sheets_and_requests_are_problems_and_never_run`
- `lasting_effects_stack_by_tags_end_by_cleanse_and_skip_blocked_targets`
- `a_stable_tick_allocates_nothing`
- `an_input_counts_from_its_delay_and_waits_for_the_branch_of_the_running_ability`
- `a_window_on_the_own_clock_follows_the_pace_of_the_user`
- `an_open_hitbox_sweeps_between_ticks_but_not_when_it_opens_or_across_a_teleport`
- `a_window_attaches_the_held_entity_while_it_is_open`
- `costs_pause_and_abilities_end_by_the_mode_of_the_character`
- `a_steady_drain_writes_no_replicated_row_per_tick`
- `a_replica_derives_the_local_row_and_a_rollback_runs_to_the_same_state`

The methods need a build with the plugin (the demo enables it) and a session on a copy; hitboxes
against real colliders need Play with physics.
