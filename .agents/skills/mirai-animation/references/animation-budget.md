# Level of detail, presentation rate and numeric jobs

## Level of detail by distance

Each rig decides what it can skip from its distance to `scene.Simulation_Sources`, never from a
view, so every end and every replay decide the same
([settings](../../../../docs/game/animation/crowds.md)).

- Far rigs pose and search matching only some ticks, and drop grounding, dynamics, twists and
  correctives. Clocks, markers, events, root motion and warping run every tick.
- Rigs joined by `Pose_Source` or attachments decide together.
- Always whole: rigs whose pose gameplay reads (`Bone_Attachment`, `Hit_Zone_Set`, `Pose_Read`,
  fields, cameras, the bone or socket of another rig's motion target). A dedicated server poses
  only those. The rig a modifier aims at is posed on the ticks of the rig that aims.

## Crowds

`crowds_form` (`crowd.odin`) shares poses among the rigs that loop one clip alone, once they are
more than `Animation_Budget_Config.crowd_phases`
([what joins](../../../../docs/game/animation/crowds.md#schools-and-herds)).

- Phases are offsets from the first rig of the crowd, not places of the clip: they run with it, so
  nothing steps. `Playing.phase` holds the phase of a rig between ticks.
- `Playing.posed` identifies the poses of this tick and the one before. Palettes with equal
  identities share FK and matrices (`palette_same_pose`), at any uniform scale.
- What edits a local pose outside the sampler must clear `posed[0]`, as `rig_local_pose` and
  `rig_world_set` do, or the rig is drawn with the pose of its crowd.
- `animation.inspect` gives the phase of a rig in `lod.phase`.

## Animation_Budget

`Animation_Budget` spaces out the frames that present a new pose, by the motion it has on screen or
by a fixed `period`. It is only presentation: it does not change the simulation, and the entity
still moves. With a cap in `Animation_Budget_Config`, the ones that waited longest go first, so none
starves.

## Parallel execution

The main thread advances clocks and events; independent poses go to
[jobs](../../mirai-std/references/jobs.md), which write only their entity. The result does not
depend on the number of workers. `Animation_Budget_Config.job_grain` at 0 sizes each range by the
bones to pose and the workers (`job_grain`). The palettes of the skin do the same, and a job never
touches the world or the GPU.

## Profiling

`profile.zone` in Play: `animation.clocks`, `animation.poses` and `animation.root` inside
`animation_sample`, and `animation.mesh.*` inside `animation_skin`. The zones of workers overlap the
wall time.
