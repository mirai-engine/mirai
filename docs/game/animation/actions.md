# Layers and actions

What plays over the base of an entity, its locomotion or its clip, is part of its `.character`: a
stack of **layers**, in order, and the **actions** `anim.play` asks for by name.
`animation.character.setup` writes gestures; `animation.action.set` writes the layers and actions
of any set (its `layers` and `actions` rows say every field), and `animation.inspect` part
`Actions` shows what plays.

- A layer plays by itself a clip, or a `space` of the set (aim offsets, additive poses),
  over up to four branches (`over`: each a `bone`, `@upper_body` or `@arm_l`, with a `depth`
  that fades it in over that many bones, so an upper-body layer does not break at the waist) or
  the whole pose, replacing (`Override`) or adding (`Additive`) over the layers before it. An aim
  offset is an `Additive` layer with `mesh_space`: it turns about the axes of the rig, so it
  aims where it says over a base that leans or twists.
- `anim.set(requests,e,"<layer name>",w)` is its weight; `anim.set(requests,e,"<axis name>",v)`
  moves the place its space is sampled at. Two clips mixed by a value are a layer whose weight
  is that value.
- An action plays its clip once in its `layer`, or over the whole body when it names none. It
  shows its pose at once: the difference from the pose shown decays over its `fade_in`, and
  when it ends, from its pose to what the layer plays over its `fade_out` (0 cuts). It ends at
  `exit` (a share of its clip), at `exit_marker`, or with its last section; `entry` says where
  it starts. Its `wrap` says what it does there: `Once` ends it, `Loop` plays that span again
  from its start (the clip from 0 without sections) and `Hold` keeps its last pose, until a
  `stop` or another action takes its slot.

```odin
anim.play(requests,e,"Combo")              // from its first section
anim.play(requests,e,"Combo","Second")     // moves a running action to that section
anim.play(requests,e,"Grab",next_clip="pull")  // plays pull in the same slot after Grab ends
t,section,ok:=anim.action_playing(runtime,e,"Combo")  // runtime:core.Ref(anim.Action_Runtime)
```

Sections chain parts of the clip (`next`), each the span of its name on the clip: a marker with
a duration, written once on the clip, so retiming the clip moves them. The other spans of the
clip of an action are its windows, which arrive as `Span_Begin` and `Span_End` events, `name`
the span ([events](../animation.md#one-event-loop)).

Use `play_clip` to layer an ad-hoc clip without an action definition. A named layer supplies
its mask. For an additive clip, its first frame supplies the reference unless the layer defines
one. Add `asset` to play a clip from a specific .anim and `next_clip` to follow it on natural end.

```odin
anim.play_clip(requests,e,"lean",layer="Torso",additive=true,weight=.5,fade=.15,loop=true)
```

## Pitfalls

- A parameter that names no layer and no axis of the set is a problem of the entity
  (`animation.parameter`).
- An action with `root_motion` takes the whole body, or an `Override` layer without `over`, and
  moves the root bone of the clip under it: one whose clip moves another is stopped
  (`animation.action_clip`).
- Many actions with many windows in one tick overflow the event queue
  (`animation.events_lost`): play fewer or use fewer windows.

## Inspect locomotion

Pause Play, select the rig and expand **Animation** in Details. **Requested** and **Target m/s**
show what the body asked for this tick. **Base clip** shows the locomotion clip. **Last search**
says whether a new pose won or why the clip kept playing. A full-body action can cover that clip.
On a moving platform or in a current the character matches its speed relative to the surface or
water. A passenger standing still on a moving deck should show the idle pose.

For the same decision and the reasons for rejected clips in the animation gallery, run

```sh
mirai rpc --project demo animation.inspect '{"entity":"Mirai","parts":["Match","Actions"]}'
```

If the mode has no clips, add a clip for it to the set. If all candidates were excluded, check
`match.search.candidates` for the reason before changing the set. The best candidate can lose to
staying in the current clip. Read `match.clip` to see which one is playing.
