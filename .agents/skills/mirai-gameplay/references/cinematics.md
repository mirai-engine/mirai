# Cinematics

The `cinematics` plugin stages for players a timeline
([timelines](../../mirai-animation/references/animation.md#timelines-and-field-tracks)): an
`Animation` clip whose tracks move cameras and actors and write fields
(`<camera>/@field/Camera.fov`). It is controlled with `anim.animation_command` and its markers
arrive in `anim.Animation_Events`.

## Components

- `Cinematic` goes on the entity of the timeline, beside its `Animation`, and says whose views it
  takes (`audience`: `Focused`, `All_Seats` or the `seat` of `Seat`) and which actions it blocks.
  `Cinematic_State` is derived.
- Actors and cameras outside its subtree carry `anim.Animation_Target` naming it.

## Playback

- It starts by itself with `Animation.playing`. It lasts until its last key or marker.
- `Play` starts from 0 and `Stop` returns to 0 and gives the camera back. `Seek` does not fire the
  markers it passes unless asked with `fire_events`, which a skipped cutscene needs.
- When the clip stops writing, the actors stay where they are and gameplay takes them again.

## Shots and actions

A marker whose target names an entity is a shot or an action; a missing target is
`cinematics.marker_target`.

- **Shot** (the target is a camera): the last one at or before the head wins. While it lasts the
  timeline holds a [camera override](control.md#cameras), blended over the duration of the marker,
  and the block of each seat of the audience. Both go at the end, on `Stop`, or without a shot, and
  those of a seat as it leaves the audience.
- **Action** (any other target): plays that action with
  [`anim.play_at`](../../mirai-animation/references/animation-actions.md#requests-and-lifecycle) at
  the time of the clip, so it pauses and scrubs with it. One that ended early does not start again
  unless sought.
- Loading a save asks again for camera and blocks, but does not resume actions.

A step that turns markers into sound or particles gives `core.Time` to their requests, so a replay
does not repeat them ([Time](../../mirai-core/references/core.md#core-storages)).

## Networking

`Animation` runs on every end. The owner publishes an anchor in `Cinematic_State` when tick, time or
rate change, and clients seek to it: silently, but for what they pass within `CATCH_UP` behind it,
also from the start of a clip the anchor just started.
Each end takes the seats of its own players. The timeline needs `Replicate`, a stable `Id` and the
same clip and actors on both ends.

## Editor and API

The Cinematics tool wraps the
[Tracks tool](../../mirai-animation/references/animation-authoring.md#tracks-tool), with shots,
actions, actors and a Shot view, which shows
[subsurface diffusion](../../mirai-rendering/references/materials.md#subsurface) as the game will.

- Keys and markers belong to the clip: edit them with `animation.key.*`, `animation.track.set` and
  `animation.marker.set`. `cinematics.control` moves the head, in Edit or in Play.
- Create one with the `cinematic` recipe of `scene.write`. Schemas:
  `mirai rpc describe cinematics.*`.
