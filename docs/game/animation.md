---
name: animation
description: Animate characters and objects from game code - locomotion by motion matching, play
  and stop actions, aim offsets and layer weights by name, look-at, one event loop, root motion,
  clips on props, IK, retarget, mirror.
---

# Game animation

Select `animation` and import `anim "plugins:animation/runtime"`. Add `locomotion` for characters.
It brings in physics and connects each `Character` to animation automatically. Queue animation
requests from a `fixed` step. Invalid requests and full queues appear in `engine.diagnostics`.

## Map

- [Locomotion](#locomotion), [chooser](animation/chooser.md) and
  [clip selection](animation/actions.md#inspect-locomotion).
- Vault, hit, death, reload, wave, aim, look, and reacting to them: [Four calls](#four-calls)
  and [One event loop](#one-event-loop). Sound and particles at a marker: [cues](audio/cues.md).
- The layers and actions of the set, sections and windows: [actions.md](animation/actions.md).
- A door, a lift or a light moved by a clip, a cutscene with cameras and shots, curves, root
  motion of a body that is not a `Character`: [props.md](animation/props.md).
- IK, feet on the ground, warp to a target, held objects, retarget, mirror:
  [rigs.md](animation/rigs.md). Many or distant characters: [crowds.md](animation/crowds.md).
  Importing clips: [assets](assets.md); AI: [ai](ai.md).

## Locomotion

Set `Animation.asset` to one `.character` built from the `.anim` clips and skeleton body by
`animation.character.setup`. With a skinned mesh and `Character`, physics supplies motion and
the set chooses clips. Use `Walk.max_speed` for pace and an optional [chooser](animation/chooser.md)
to play a clip, a space of clips or another library by speed, angle or your own parameters. A
scripted walker without a body supplies its own goal in a `fixed` step using world axes and m/s. The
model faces -Z.

```odin
anim.match_goal(requests,{rig=e,mode=u16(locomotion.MODE_WALKING), // ^anim.Animation_Requests
    velocity=w.velocity,desired=w.velocity,facing=w.facing})
```

## Four calls

Use `^anim.Animation_Requests` and the names of actions and layers in the set.

```odin
serial := anim.play(requests,e,"Vault")    // keep this serial to stop just this play
anim.stop(requests,e,"Reload")             // ends it early, as its cancel policy allows
anim.set(requests,e,"aim_yaw",yaw)         // an axis of an aim space, or the weight of a layer
anim.look(requests,e,anim.spatial_entity(target))   // the head fades to it; weight 0 lets go
```

- [Stop a specific play](animation/actions.md#stop-a-specific-play) with its nonzero serial.
- An action without a layer takes the whole body, in any mode; one in a layer, a part of it. It
  shows at once, blending from the pose it replaces over its `fade_in`; with `root_motion` and
  `body_move` it moves the `Character` (a lunge). Every client plays what the server plays.
- `set` stays until set again; past the range of an axis it is the end of the range.
- `look` needs a `Look` in the set (`animation.character.setup` writes one).

## One event loop

React to results, not to a state, in a `fixed` step:

```odin
for ev in events.items {                   // events:core.Ref(anim.Animation_Events)
    switch ev.kind {                       // ev.entity: whose
    case .Marker: if ev.name==base.name_hash("hit") {...}        // a marker of a clip
    case .Started,.Section,.Span_Begin,.Span_End:                // ev.action, ev.name
    case .Ended: if ev.action==base.name_hash("Death") {...}     // it played to its end
    case .Interrupted:                                           // stopped, or replaced
    }
}
```

## Pitfalls

- With a `Character`, never call `match_goal`: physics does.
- A `play` of lower priority than the action in its slot, or over one that does not allow it, is
  refused (`animation.action_busy`); wait for its `Ended`.
- Events live one tick; compare names by hash. A rejected request is a problem (`animation.*`).
- Edits made through the API are written to their files when their step ends.
