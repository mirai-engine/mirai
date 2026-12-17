# Layered moves

Ask for a dash in a fixed step with `requests:^locomotion.Locomotion_Requests`.

```odin
locomotion.add_move(requests,e,{velocity={0,0,-12},ticks=12,mix=.Override,
    priority=5,finish_velocity=.Clamp,finish_speed=3,id=7})
```

The dash drives at 12 m/s along world -Z for 12 ticks of the character's own time. Its next
drive starts at up to 3 m/s. Use `.Zero` to stop or the default `.Preserve` to leave the velocity
alone. Set `world_ticks=true` to count fixed world ticks even when the character changes pace.
`locomotion.remove_moves(requests,e,7)` ends moves with that id early.

The four slots apply in ascending `priority`, oldest first on ties. An `.Override` replaces
earlier velocity and turn contributions. Later `.Additive` moves add to it. Masked moves still
count down. When several contributing moves end together, the highest priority among explicit
finishes wins. On a tie, `.Zero` wins, then the lowest `.Clamp` speed. `.Preserve` has no vote.
The finish applies to the velocity left after removing the last tick's additive contribution.
If an override drives the next tick, it takes over without any finish from the previous move.
Saving during a move keeps its place in that order and its remaining ticks.

Set `no_collide=true` to move through obstacles. Only unmasked layers can ghost the capsule.
Finish in clear space. The next solid drive uses the same finish policy as an ordinary dash.

To carry a character yourself, call `locomotion.suspend_tick(requests,e)` each fixed tick and
use `core.place` to position it. Drive and collision resume when you stop asking. During the
hold, own-time moves pause and world ticks still count.
