# Many characters

Far from the players a rig costs less by itself, alike on the server and on every client: the
project settings `Animation_Budget_Config` leave out its grounding, bone dynamics, twists and
correctives past `cosmetic_distance` (25 m) from every simulation source (the bodies the seats drive
and each `Streaming_Source`), and past twice `cadence_near` (20 m) pose it and search its matching
once every `distance / cadence_near` ticks, at most every `cadence_slowest` (0.25 s). Its clock,
markers, events and root motion run in every tick, and between two poses it holds the last one. A
rig that follows another (`Pose_Source`, an attached rig) is posed on the ticks of that one.
Gameplay that reads a pose gets it in full at any distance: a rig with a `Bone_Attachment`, a
field its curves write, one another rig warps to or aims at, or a rig with `Pose_Read` (a `Ragdoll`
adds it). Add it yourself only where your own step reads or edits bones. A dedicated server poses
only what gameplay reads. `cadence_near` and `cosmetic_distance` at 0 pose every rig in full.

## Schools and herds

A school or a herd costs little by itself too. Once more rigs than `crowd_phases` (32) of one
skeleton loop the same clip at the same speed, each shows the pose of the nearest of that many
phases of the clip, and those of one phase share its sampling and its palette. A rig keeps its
phase, so it moves as smoothly as alone, at most 3/4 of a phase (0.05 s) off its clock. Clips over
2 s have more phases, one every 1/15 s, and need as many more rigs. Clocks, markers, events, curves
and root motion stay exact.

- Give the rigs of a species an `.anim`, one `speed`, and a start of their own; a speed of its own
  for each keeps them apart.
- A `.character`, a layer, a fade, `mirror`, a modifier, `Own_Pace` that others do not have, and
  every rig gameplay reads (`Pose_Read`) or a step edits keep a pose of their own.
- `crowd_phases` at 0 shares none.

`Animation_Budget` (`period`, `significance`) on a rig presents its palette at most every
`period` frames. Use a larger period for distant or minor characters.
