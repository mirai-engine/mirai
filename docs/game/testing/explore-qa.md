# Explore and QA monitors

The game template enables the `playtest` plugin. Its `play.explore` bot uses no model or tokens
and repeats the same ticks for a given game and seed. QA monitors watch every tick of a step,
scenario, exploration or filmstrip and report violations you can replay.

## Audit gate

```bash
mirai play audit . --ticks 60 --copy                 # headless Play + play.audit (+ --explore)
mirai rpc --project . scene.audit '{"world":"Auto"}' # static scene flags & fixes
mirai rpc --project . play.audit '{"ticks":60,"frame_ms_budget":16.7}'
```

Both audits return `passed:false` on any error. `total_errors`, `total_warnings` and `total_info`
count all findings. `flags` holds up to 64, prioritizing errors over warnings, then info.
`truncated` counts omitted findings. Each flag gives severity, area, code, entity, message and fix.
`summary.camera_player_distance` gives meters from active camera to focused body when both exist.

- `material.program_missing`, `render.particle_program` and `render.post_process_program` mean
  a missing shader program prevents drawing.
- `render.scale_far` flags uniform enlargement over 30x. `render.scale_odd` flags a scale over
  10x above or below the median for that mesh.
- `render.vram_spilled` warns at 90% of the GPU budget and errors on spill to system RAM.
- `render.placeholder_mesh` flags likely placeholder art using the default untextured cube.
- `render.shadow_lights_many` warns above 16 shadow-casting point and spot lights.
- `animation.attachment_far` flags a box over a quarter of its size away from its bone.
- `animation.character_binding` flags missing clips or bone tracks incompatible with the skeleton.
- `interaction.invalid_reach` warns about nonpositive reach. Valid cone pickups need no collider.

`play.audit` also checks cursor capture, keyboard focus, NaNs, stuck players and CPU/GPU budgets.
With a GPU it measures the frame. During stepped playback it checks animation.

- `render.frame_dark` flags 90% below 0.02 linear. `render.frame_blown` flags half the frame
  clipped with a near-white median. `render.exposure_adapting` means the window starts clipped
  white while the same view metered immediately looks normal.
- `render.effect_unseen` means an effect covers at least 64 projected pixels but removing it
  changes fewer than 16 pixels above threshold in a 256-wide frame. Check color and distortion
  separately, testing refraction against an edge.
- `animation.static_clip_playing` identifies playback of a single pose: an idle of one, or the hold
  of a clip in the ticks watched, which `play.qa` allows. `animation.rig_frozen` flags a rig that
  stays still while its clip moves. Compare `animation.bone_snap` with one tick of source motion
  relative to the carrier or free rig. Resolve errors even when scenarios pass.

## Explore

```bash
mirai rpc --project . play.start '{}'            # builds first when Odin changed
mirai rpc --project . play.explore '{"mode":"Ui","for":"20s"}' \
  --select stopped,pages,activated,never,exits,passed
mirai rpc --project . play.explore '{"mode":"World","seed":7,"for":"60s"}' \
  --select stopped,cells,passed,violations,repros
mirai rpc --project . play.stop
```

- `mirai rpc --project . describe play.explore` lists its params and the results.
- `World` uses [drive](scenario.md#drive) to visit the least explored cells, navigating gaps
  and obstacles. `Ui` clicks visible buttons and follows pages, using Escape to go back.
  Change `seed` to vary the walk.
- `World` detects movement (`Axis2` on keys or left stick) and jump (Space or south button).
  If detection fails, set `move` and `jump` to action names from `input.get`.
- It arms the monitors itself when none are armed (stuck, falling, non-finite, problems).

## Read the result

- `stopped` gives the reason. For `Ticks`, raise `for`. `Ui_Covered` means every reachable
  button was pressed. For `No_Body`, check the seat's `Spawn_Point` and prefab. For
  `Blocked_By_Ui`, check how to dismiss the modal screen.
- Compare visited `cells` across seeds to find areas the player cannot reach.
- `activated` and `never`: buttons pressed, and buttons seen or laid out and never pressed
  (disabled, hidden or behind a page it could not reach). Each is `screen|node`.
- `exits`: each time a button asked the game to quit. The bot holds the request and goes on, so
  an Exit button is expected to appear here, with its tick; if it does not, it is broken.
- `passed` is false when a monitor saw a violation; `violations` lists them and `repros` are
  scenario files written for the first kinds of them.

## QA

Arm it from any tick. A repro plays the run from tick 0, so every tick from the first must come
from the API or the violation cannot write one:

```bash
mirai rpc --project . play.qa.start '{"frame_ms":50}'
mirai rpc --project . play.step '{"for":"10s","keys":["W"]}'
mirai rpc --project . play.qa.report '{}' --select passed,violations
```

- `describe play.qa.start` lists the monitors with their defaults and `describe play.qa.report`
  the fields of a violation. Stuck means the body asks to move and does not; non-finite, a NaN or
  infinite `Transform`; a problem, one that `core.report` stored. Stuck, non-finite and problems
  are on unless turned off; the frame time and memory limits are off until given. Without
  `fall_below` the fall height is a little under the lowest of the scene.
- A violation has its `kind`, the `tick` it first happened and the `position` of the body.

## Repro and filmstrip

```bash
mirai rpc --project . play.qa.report '{"violation":0,"repro":true}' --select repro
mirai play test . bug_412
mirai rpc --project . play.qa.report '{"violation":0,"filmstrip":"C:/work/bug.png"}'
```

- `repro` writes `tests/scenarios/bug_<tick>.mirai`: the inputs from tick 0 up to the violation,
  ending in a `play.qa.report` that says whether its kind happened. It fails while the bug
  exists and passes once fixed; keep it as a regression test, renamed.
- `filmstrip` writes one PNG of the ticks around the violation, from the run's past; the game
  stays where it is. Open the image only if the position and tick are not enough.
- `violation` is the `index` in the report; `-1` or absent writes neither.
- A repro plays the inputs from tick 0 (holds, devices and the changes of `scene.write` with
  `"world": "Game"` and of `play.push`), starts only the monitor of its kind where the run
  did, and clicks replay at the same window size. `Frame_Time` and `Memory` measure the machine
  (`Memory` is growth since the start): their repros do not fail reliably.

## Pitfalls that fail silently

- The monitors count only the ticks the API runs: what an unpaused Play runs is not seen, and a
  run that advanced or went back outside the API cannot write a repro (the answer says why).
- `play.explore` in `World` mode on a game with no `Axis2` action fails with a message that says
  to name the action with `move`; `Ui` mode needs a screen with buttons on top (`No_Ui` if none).
- An exit button never ends the run: look in `exits`, not at `stopped`.
- `play.stop` discards the run: copy `repros` paths and read violations first.
