# Plugin `abilities`

`plugins/abilities/runtime/abilities.odin` documents every field; this page keeps what they mean
together. For authors: [abilities](../../../../docs/game/character/abilities.md) and
[weapons](../../../../docs/game/character/weapons.md).

## Sheets

An `Ability` is a row that reads as the sheet of a technique. The plugin declares the schemas and a
game writes its rows in tables of its own (`records.create` with `rows_of`).

- **Input:** `pressed`, `released` (after `hold` seconds), `held` (on reaching `hold`), `down`
  (every tick) or `none` (only by request, `next` or an effect). `input.after` ignores the input
  until that far into the running ability. `input.wait=running` keeps it until a cancel window of
  that ability, however far; `buffer` keeps it only the seconds of the kit.
- **To start:** `requires` (all) and `blocked_by` (any) are statuses, `modes` are locomotion modes,
  plus `costs`, `cooldown` and `conditions`. A bound of a condition at 0 is no bound.
  - `move_forward` is the share of the input toward where the body faces and is the gate of a sprint
    (`locomotion.SPRINT_FORWARD`); `forward_speed` is not, since it still holds going diagonal.
- **While it runs:** `per_second` costs, and `maintain`, which completes it on the tick its
  condition fails. `pause_modes` stops the costs and the conditions on movement (a sprint in the
  air), not those on an `attribute`. `end_modes` completes it after `end_grace` seconds in them;
  `cancel_modes` at once.
- **What the game decides about the world** (a ledge ahead, a target in sight) is not a condition: a
  step asks its query and calls `ability_use`, or gives a status the ability requires.
- **Length:** `duration` is the least time in seconds of the world. Consecutive sections give their
  `phase` and leave `from`, `to` and `span` empty: each begins where the previous one of its clock
  ended, and the ability waits for both clocks.
- **`action`** names an action of the `.character`, or a clip when the user plays a plain `.anim`.
- **`windows`** are `[from,to)` seconds, or a named span of the clip. On the `own` clock they follow
  the pace of the user, for a window tied to a clip in slow motion; one shorter than the pace of a
  tick can be passed over. A window can accept other abilities by tag (`cancel_into`), give
  statuses, modify an attribute, carry a hitbox, move the body along the axes it faces when it
  opens, hold a prop at a socket (`attach`), and fire cues.
- **`next`** is checked with the statuses of the last tick the ability ran, so a dash that requires
  the status of its own charge can follow it and still never start from idle.

An `Ability_Kit` lists the abilities a user starts by input, the seconds of its buffer and the tags
that `interrupt` anything (reactions, death). A weapon swap is `ability_kit_set`.

## Rays and weapons

- **Ray hitboxes** cast once, on the tick their window opens, from the aim of the seat (`input.aim`,
  never a camera), from the user, or along the aim from where it passes the user (`reach`: a swing
  in third person, whose range the distance of the camera does not change). The spread is seeded by
  tick, user and pellet, so every end and every replay casts the same. They stop at the world. A
  `Shot` event tells of each pellet and a `Hit` of what it reached.
- **Hit zones** (`anim.Hit_Zone_Set`) pick the effect by their tags through `target_effects`: a
  headshot is a row.
- **Self hitboxes** touch their user once (a reload that fills a magazine).
- **Kick** turns the look of the body that aims; a later window with the opposite brings it back.
- **A weapon is a user of its own** with `Ability_Wielded`: the seat of the wielder drives and aims
  it, the statuses of the wielder gate it, and its magazine, cooldowns and durability go with it
  from hand to hand. A change of wielder cancels what it runs.
- The recipe is `templates/game` (`assets/weapon`, `game_equip`). Reserve ammunition, fire modes and
  the HUD are of the game.

## Selection

Each tick, for the users this end decides:

1. The running ability advances its windows, and completes if it is over, released, unpaid or its
   maintained condition fails.
2. Inputs that fire and requests enter the buffer.
3. The candidates are checked on the statuses and values of this tick. While another ability runs it
   needs an open window whose `cancel_into` has one of their tags, or the kit's `interrupts`. The
   highest `priority` starts; on a tie, the one buffered first.
4. Starting interrupts the running one: its windows close and its moves and animation stop.
5. Open hitboxes touch each entity once per window. They sweep between the previous pose and this
   one, so a fast dash hits what it crossed; not on the tick the window opens, nor across a
   teleport.

`abilities.inspect` says why each candidate does not start.

## Attributes and effects

- An attribute has a base, a maximum, regeneration and a `regen_delay` after the last loss. The base
  is stored as a line from a tick, so regenerating or draining writes nothing per tick. Its value is
  `(base + add) * (1 + more)` over the modifiers of timers and open windows.
- An `Ability_Effect` adds `amount` (scaled by an attribute of the source with `scale_by`), at once
  or every `period`; gives statuses and a modifier for `seconds`; knocks back; and may ask the
  target to `use` a reaction, which enters through the kit's `interrupts`.
- What lasts is a timer of the target. The same `tags` stack up to `max_stacks` and restart the
  seconds; `remove` cleanses by tag. Immunity is a status in `blocked_by`.
- Effects apply at the start of the next tick. A base that falls to 0 emits `Depleted`: that event
  is death, or a broken weapon ([health and death](../../../../docs/game/character/abilities.md)).
- `Ability_User.speed`, `jump` and `acceleration` name attributes that scale locomotion. A sprint
  with an energy bar is data (`movement.records` of `templates/game`). It owns the sprint action
  while the `sprint_speed` of the `Walk` does not pass its `max_speed`.
- A cost on a change of mode (a jump or a slide that spends energy) is a step of the game that reads
  `locomotion.Locomotion_Events` and applies an effect: locomotion holds no economy.
- **Not expressible in a sheet:** an exponential ramp, a grace that counts only the descent of a
  jump, a slide refused by an attribute, a cap of speed on a ledge jump.

## What it asks of others

- `Ability_Events` is a log each reader sees once; the timer events come only at the end that
  decides the user.
- The ability owns the timing of its action: only the play it asked drives its spans, and stopping
  early stops that one. An action must allow cancelling.
- Moves go through `locomotion.add_move` and leave with their window
  ([layered moves](../../../../docs/game/character/layered-moves.md)).
- Hitboxes test the physics of the previous tick. Of static bodies they keep only `Ability_User`s,
  so the ground and walls do not fill the results: they do not stop at a wall, only rays do.
- An `Ability_Held` prop goes to the socket of the window with `attach` and comes back by itself,
  whatever event was missed.

## Network

- `Ability_Wielded` replicates, and a client predicts the weapon its connection owns.
- Other ends show the rays and hits of a user; only the one that decides it applies effects.
- **Lag compensation** is automatic with `abilities_multiplayer`: the server judges each pellet of a
  remote seat at the tick its player saw, against the hit zones and colliders then of the entities
  with `multiplayer.Rewind`, and against the rest of the world now. The game calls nothing.
  The [animation bridge](../../mirai-animation/references/animation.md#components-and-shared-data)
  owns the shared `Zone_History` and provides `hit_zones_ray_at` for games without abilities.

## API

Rows are written with `records.*`. `abilities.check` validates, `abilities.inspect` shows what runs
and what blocks, and `abilities.use` starts one: `mirai rpc describe abilities.*`. Hitboxes against
real colliders need Play with physics.
