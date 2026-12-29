# Clips on props, curves and root motion

For entities that no `.character` drives: a door, a lift, a pickup, a light, a cutscene, a scripted
creature. `Animation.asset` may be a `.anim` (a library of clips); the field `clip` picks one. A
clip is the one way to move a value over time: there is no other keyed component.

## What a clip moves

The target of each track says what it drives, by text:

| Target | Drives |
| --- | --- |
| empty | the entity with the `Animation` |
| `Leaf` | the entity below it named `Leaf` |
| `Guard` | an entity anywhere with `Animation_Target{path="Guard", animation=<the animated one>}` |
| `Lamp/@field/Point_Light.intensity` | that field of that component of `Lamp` (`@field/...` alone: of the animated entity) |

- Position, Rotation and Scale tracks are local to the parent of what they move: put the
  `Animation` on a parent placed in the world and move its children by name, and one clip serves
  every door of the game.
- A Float track writes a number, a `bool` or a member of a bit set (from 0.5 up); a Vector track a
  vector or a color. A track that names something the game lacks is a problem of the entity.
- A clip writes only while it moves. Paused, stopped or ended it leaves what it drove where it is,
  free for the game to move.
- Make the clip with the editor API: `animation.clip.create` (`path`, `name`), then one
  `animation.track.set` per track (`target`, `property`, `keys` with `time`, `value`, `ease`,
  `interpolation`), and assign it with `animation.play`. A hold is two keys with the same value.

## Play and seek

```odin
// requests:^anim.Animation_Requests
anim.animation_command(requests,door,.Play)              // opens: from its start, in the next tick
anim.animation_command(requests,door,.Resume,speed=-1)   // closes from where it is
anim.animation_command(requests,door,.Pause)             // .Stop rewinds and waits
anim.animation_command(requests,door,.Seek,time=0.5)      // skips earlier markers
anim.animation_command(requests,intro,.Seek,time=end,fire_events=true) // skips, tells them
```

- The component supplies the initial clip and playback settings. In Play, the clip commands
  change those settings, and `anim.animation_playing(playback.ptr,door)` reads the current clock.
- `anim.play_clip(requests,door,"close",fade=.2,restart=true)` cross-fades into another clip.
- `Animation_Events` reports when the clip starts, reaches its end or is interrupted.
- `play_clip` can also play over the base pose. See [actions.md](actions.md) for layered play.

## Read progress, curves and markers

```odin
// playback:core.Ref(anim.Playback)
t,duration,ended,ok:=anim.animation_progress(playback.ptr,e)
glow:=anim.animation_curve(playback.ptr,e,"pulse")       // Float curve of the clip, by name
```

- `animation_vector` reads a Vector curve; `anim.bone_world(poses,rig,bone)`
  (`poses:core.Ref(anim.Rig_Poses)`) gives a finished bone pose in the world.
- A marker the clip crosses arrives in `Animation_Events.items` as a `Marker` event (`entity`,
  `name` as `base.name_hash`, `fraction` of the tick), one with a duration as `Span_Begin` and
  `Span_End`. Of clips that blend, the one with the most weight fires its markers.

## A cutscene

A cinematic is a clip (plugin `cinematics`, which needs `animation`) of an entity that also has a
`Cinematic`; each camera or actor out of it has an `Animation_Target` that names it. A marker of
the clip on a camera is a shot: from its time on the audience sees through it, blended in over the
marker's duration as `cam.camera_override` blends, with the actions of `Cinematic.block_mask`
blocked. `Cinematic.audience`: `Focused` (the player with the keyboard), `All_Seats` (all of this
machine) or `Seat` (`Cinematic.seat`). A marker on another actor plays the action of its name there
until a span ends, or the clip for a moment, driven by the clip: paused, sought or scrubbed, the
actor shows the pose of that time.

Only shots and Shot view use screen-space diffusion (`Graphics_Settings.subsurface` High, Low
at half the samples, or Off). Otherwise subsurface materials wrap direct light by channel.

"The camera moves from A to B, then cuts to C while the character waves" is a timeline entity
(`Animation` + `Cinematic`), the cameras `Cam` and `C` and the character `Hero` as actors, and one
clip: Position and Rotation keys of `Cam` from A at 0 to B at 3, a marker `Shot` on `Cam` at 0, a
marker `Shot` on `C` at 3 and a marker `Wave` on `Hero` at 3 lasting 2. The editor API builds it:
`scene.write` (the timeline is `preset` `cinematic` with the clip as `Animation.asset`; an actor
is an entity with an `Animation_Target` whose `animation` is the id of the timeline),
`animation.key.set` and `animation.marker.set`.

```odin
anim.animation_command(requests,intro,.Play)             // as any clip
// cinematics:^core.Table(cine.Cinematic,.Read), events:core.Ref(anim.Animation_Events)
if c,ok:=core.get(cinematics,intro);ok && c.status==.Completed {start_the_level()}
for event in events.items {
    if event.entity==intro && event.name==base.name_hash("door_slam") {slam()}  // a .Marker
}
```

- In a network game the server commands the clip and plays the actions; every client follows it.
- What the clip moved is the game's again when the clip ends.

## Root motion

`Animation.root_motion` is `Extract` (the clip's root movement is reported per tick) or `In_Place`
(reported too, and the root bone is held at its reference so the pose stays on the entity). A
`Character` that plays an action with `body_move` is moved by the engine and the game does not
convert root motion. Any other body moves itself:

```odin
if d,ok:=anim.animation_root_delta(playback.ptr,e);ok {
    if root:=core.free(transforms,e);root!=nil {
        root.position+=mm.quat_rotate(root.rotation,d.translation*root.scale)
        root.rotation=linalg.normalize(root.rotation*d.rotation)
    }
}
```

- Run it in a `fixed` step of the stage of `animation_sample`, `@(step="fixed",stage="simulate")`:
  reading `anim.Playback` puts it after the sampling.
- A body owned by physics is never written directly: ask physics, or use `body_move`.
- A seek gives no displacement, and every source blended must share the root bone or the
  evaluation is rejected (a problem of the entity).

## Pitfalls

- Pass `loop=false` for a one-shot and use its Ended event or check `animation_progress`.
- A clip name the asset lacks is a problem of the entity, not an error at the call.
- Changing `Animation.library` restarts the locomotion of the set; it replaces clips by name.
