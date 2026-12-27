# Animation authoring by code and API

## Intent first

1. `skeleton.body.detect`, and `skeleton.body.set` for what it got wrong.
2. `animation.character.setup` writes the `.character`.
3. `animation.analyze` measures the clips and suggests `animation.clip.edit` verbs.
4. `animation.request` drives it in Play (`locomote`, `look`, `reach`, `gesture`).
5. Look at a clip with `animation.capture`; at locomotion and physics with a `capture` of Play with
   `debug`, `animation.inspect` and `animation.history`.

## Files and history

- Everything that writes accepts `dry_run:true`. `create` refuses an existing file; `set` replaces
  it and keeps its id. A failed call writes nothing.
- Each call is one step of undo of the turn of the agent. Play sees edits not yet flushed; what is
  asked in Play is lost with it.

## Skeleton body

`skeleton.body.detect` stores in the `.skeleton` which bones are limbs, pelvis and head. Imports
detect it alone. What `skeleton.body.set` marks survives detection and reimport. Rigs face `-Z`;
turn an import with `asset.import {front}`.

## Clips: verbs and metrics

`animation.analyze` measures travel, contacts, sliding, penetration, seam and joint limits and
returns ready verbs ([metrics](../../mirai-std/references/anim-body.md#metrics-metricsodin)).
`animation.clip.edit` applies them in order, resampling and keeping curves, root and markers.

## Character

Without `library` and with nothing playing, setup takes the only `.anim` that moves the skeleton.
`animation.character.setup` sorts the clips by the words in their names (`walk`, `run`, `jump`,
`land`, `fall`, `swim`...), leaves the rest as gestures, and measures their speed from the feet:
pass `speeds` for walks that slide.

- It never drops clips in silence: too many is `Capacity`, and `clips` narrows them. It says for
  each capability (locomotion, look, hands, feet, gestures) if it is ready and what it lacks.
- A `.character` is one file, which the API shows by sections; it is not split on disk.
- An existing set needs `replace:true`. Without a stored body it writes raw bone names, which do not
  work on another skeleton.
- Modes are those of locomotion, so it needs the physics. Code uses `anim.character_calibrate`.

## Clips and timeline

`animation.key.set` writes one key, `track.set` a whole track, and `key.capture` keys the pose or
field an entity has now. A marker with `duration` is a span; with `target`, a shot or action of a
cinematic. Rotations are XYZW quaternions.

### Tracks tool

The timeline of the editor (`tracks`) only holds the view: each gesture calls an `animation.*`
method. Moving a keyed entity with the gizmo keys it in the same step of undo. Cinematics embeds it.

## Inspection

- `animation.inspect` answers for `Rig`, `Match`, `Modifiers`, `Actions`, `Motion`, `Morphs` and
  `Pose`. Pass the handle of an entity spawned in Play.
- In `Match`, `requested` is what the body asks and `clip` the base, which a full body action can
  cover (`forced`). `outcome` says why it changed or stayed, and `search.candidates` the cost of
  each.
- `animation.history` replays the history of Play without touching it.

## Skeletons, sockets and profiles

- `skeleton.*` edits hierarchy, sockets and body, not weights, which are of the mesh.
  `skeleton.bone.add` keeps the indices of the mesh; removing or moving a bone needs another
  skeleton.
- `animation.modifier.set` edits the operations of a [rig](animation-rigs.md#operations);
  `modifier.poses` takes the facial poses out of a clip.

## Per-instance control and preview

- `animation.play` assigns a clip to an entity. In Edit, of `animation.request` only `stop` and
  `seek` work.
- A goal says where an operation goes and a control how much it weighs, independently.
- `animation.preview` runs ticks on a copy of the world
  ([previews](../../mirai-plugins/references/previews.md#animation-capture)); `animation.pose.bake`
  writes a stretch of it to a clip.
