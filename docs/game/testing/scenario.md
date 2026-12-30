# Scenarios: gameplay tests as files

Save a scenario in `tests/scenarios/<name>.mirai`. It starts a scene at tick zero. Only the
steps advance the game, in order, until the first failure or the end of the file.

## Write one
```json
{"scene": "arena/main.scene", "start": {"players": 1}, "steps": [
  {"name": "the game opens", "method": "play.step", "params": {"for": 30}},
  {"name": "walk forward", "method": "play.step", "params": {"for": "1s", "keys": ["W"]}},
  {"name": "the player walked", "method": "play.check", "params": {"conditions": [
    {"entity": "Player", "field": "world_position.2", "compare": "Below", "value": 4.5}]}}
]}
```

- `scene` names the scene it plays; without it, the one open. `start` takes the params of
  `play.start`. For [Network Play](scenario-network.md), use `network` in place of `start`.
- A step's `method` is any `play.*` method but `play.start`, `play.stop` and scenarios: the game
  starts before the first step and stops after the last. Params are checked against the method's
  schema before the game starts; a wrong key is refused with the keys it takes.
- One step per intention, with a `name` that says it: a failure prints that name. Begin with a
  step of about 30 ticks so the world and seats exist.
- [Verify audio cues](scenario-audio.md) with `play.audio` immediately after the trigger.

## Conditions

`play.check` asserts conditions at the current tick. See the
[assertion reference](scenario-assertions.md#scenario-assertion-reference) for matching multiple
entities, counting matches, comparing fields, and checking problems and events.

## Wait

Use the same conditions with `play.step` and `until`. It evaluates them before the first
tick and after each tick. `for` limits the wait. A scenario fails at the deadline if a
condition still fails, reporting the step, tick, expected condition, and last reading.

```json
{"name": "the door opens", "method": "play.step", "params": {"for": 90, "until": [
  {"entity": "Door", "field": "Door.open", "compare": "Equal", "value": true}]}}
```

## Input

- The params of `play.step` (`describe play.step`) hold devices on every tick of the step or tap
  them inside its first tick; `mouse_position` is in window points from the top left and stays.
- `segments` change the input along the step, each for its `for`:

```json
{"method": "play.step", "params": {"segments": [{"for": 2, "keys": ["Escape"]}, {"for": 10}]}}
```

- Ten quiet ticks after a key let a menu change page before the next check.
- Click a button of the screen on top by its name: `{"press": "start", "for": 10}`; it holds
  the pointer and the button as a click takes, and `for` runs after it.
- A key named in consecutive steps stays held, with no release between them; a step that omits it
  releases it: a jump held over several steps is not cut.
- Hold a game action by name for some ticks: `play.input`. Teleport or change an entity, spawn a
  prefab or take one away: `scene.write` with `"world": "Game"` and the document of
  [a scene](../assets/text-sources.md#a-scene): `"entities": [{"name": "Crate", "delete": true}]`.

## Drive

`drive` in `play.step` walks the focused player to a target by the game's own move action, re-aimed
every tick: an `entity`, followed where it goes, or a `position`. It takes off at the edge of a gap
and when blocked, holding the jump as long as it still rises, then tries each side; it stops within
`within` meters across the ground, at the `for` of the step, when `until` holds, or when it gets
no closer (`describe play.step` gives the defaults):
`{"drive": {"entity": "Checkpoint 2", "within": 1.5}, "for": "20s"}`.

- An `entity` with a solid top raised off the floor, or out of reach above or below its feet
  (about the height of the player's body), arrives only standing on it; it climbs by itself and
  jumps again from farther if it fell short.
- For a `position`, give ground `y`. Its tolerance is `within` plus about the player's height.
- The answer says `drive.stopped`, where it ended (`drive.position`, `drive.distance`,
  `drive.height` of its feet over the target) and `ran`. In a scenario a drive that does not arrive
  (or end at `until`) fails.
- A moving platform is not predicted: wait for it with `until` on its `world_position`, then drive.
- `look_at` (`entity` or `position`) turns free orbits or sends Look for `Eyes`, aiming orbits
  and cameras mounted on the focused body. `play.view` reports `follow.yaw_deg` for rigs.

## Run

```bash
mirai play test . shell --timeout 60  # one scenario by name; no name: all of tests/scenarios
mirai play audit . --preset Medium --ticks 60 --timeout 60
```

`--timeout S` limits opening the session, each RPC and waiting for the GPU (180 s). `play test` uses
no GPU unless a step draws, records or reads audio. `--gpu` forces one (`play.audit` then checks the
frame). `--no-gpu` skips what needs one and refuses a session that has it. Use `mirai play test .
--rollback` or `rollback:true` in `play.scenario.run`. Each standalone tick replays from history
with `time.resimulating` set. A mismatch reports the first tick, table or storage and both hashes.
The check includes allocation and row order, not transient fields or host state.

A `play.step` with `"draw": true` draws the game after each tick, including hidden runs,
without reading back pixels. Set it on the step to draw all segments or on individual segments.

`mirai play test` prints `PASS` or `FAIL` per file and exits with 0 only if all pass.
`play.scenario.run` takes a file or folder in `path`. The compact default
(`include_step_results:false`) keeps each step's tick, capture paths and full failing results.
Set `include_step_results:true` for passing results too. Run long traces or filmstrips separately
to fit the response buffer.

A failed step returns `evidence`: step index, name, method, tick, seconds, entity count, player
and camera positions, up to 16 active `problems` and 16 `recent_events` of the last 60 ticks. Set
`capture_on_fail:true` to save a game image and get `evidence.capture_path`.

The run fails if a game is already playing for the caller or the build fails. Outside a turn
the editor opens the scenario scene as needed. In a turn that scene must already be open.

## Monitors

Use `play.qa.start` to arm [monitors](explore-qa.md#qa) and `play.qa.report` to fail on violations.

## Pitfalls that fail silently

- A duration is `for`: a number is ticks, exact, and a text ending in `s` is seconds (`"1.5s"`),
  rounded to whole ticks, at least 1.
- A `name` two entities share fails with their paths: give test entities distinct names.
- A scenario file in `tests/scenarios` that is a left-over `bug_*.mirai` runs with the rest.
