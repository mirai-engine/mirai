# Waiting: cooldowns, countdowns and requests for later

A wait is a named field of your component that holds ticks: `core.Cooldown` for what is ready
again after a while, `core.Countdown` for what runs from a start to an end. Start one with the
`core.Time` of the fixed step and ask it what it is at that tick. It lasts the same seconds at any
tick rate, the row is written when it starts and when it is stopped, never while it runs, and a
world copy, a save and a rollback keep it as they keep the rest of the row. This is the one way to
wait: there is no `await`, no coroutine, no timer object and no numbered slot.

```odin
@(component)
Gun :: struct {
    reload:f32,         // seconds between shots
    shot:core.Cooldown, // ready by its zero value
}

@(component)
Mine :: struct {
    fuse_seconds:f32,
    fuse:core.Countdown, // not running by its zero value
}

@(step="fixed",server)
game_fire :: proc(guns:^core.Table(Gun),actions:inp.Input_Of(Action),time:core.Time) {
    it:=core.rows(guns)
    for e,gun in core.each(&it) {
        if !core.cooldown_ready(gun.shot,time) || !inp.pressed(actions,e,.Fire) {continue}
        core.cooldown_start(&core.edit_at(guns,it.row).shot,time,gun.reload)
    }
}

@(step="fixed",server)
game_mines :: proc(mines:^core.Table(Mine,.Read),commands:core.Commands,time:core.Time) {
    it:=core.rows(mines)
    for e,mine in core.each(&it) {
        if core.countdown_due(mine.fuse,time) {core.destroy(commands,e)}
    }
}
```

- **Cooldown:** `cooldown_start(&c,time,seconds)`, `cooldown_ready(c,time)`, and
  `cooldown_remaining(c,time)` for a HUD.
- **Countdown:** `countdown_start(&c,time,seconds)` and `countdown_stop(&c)`;
  `countdown_running` until its end, `countdown_due` on the one tick it ends (seen once by a step
  that runs every tick, with no write), `countdown_ended` from then on until it is started again
  or stopped; `countdown_elapsed`, `countdown_remaining` and `countdown_progress` (0 to 1) for a
  bar or a blend.
- **A rate that changes during the wait** (a machine that speeds up, a cast that slows down): a
  `core.Anchored_Clock`, below.
- **Several waits:** one named field each (`shot`, `grenade`, `dash`), never an array of slots.
- **A raw tick:** `core.deadline(time,seconds)` gives the tick a wait ends at and
  `core.due(time,at)` whether it came (0 has, `core.NEVER` never does); `core.elapsed`,
  `core.seconds_of` and `core.ticks_of` convert. The typed waits are made of them.
- **A request for later:** `core.later(&requests.queue,time,2,Hit{target,5})` carries its due tick;
  the owner takes with `core.take_due(&requests.queue,time)` what was pushed and what is due. A
  library may push to its own queue: a spawner that sends a wave pushes the entity of the wave
  for the tick of its next enemy, and takes it then.
- **Bullet time:** an entity with `core.Own_Pace` waits on `core.own_time(time,clock,paces,e)`
  instead of `time`, at the pace it has when it is asked.
- **Steps in a row** (open, hold, close): an enum of the step it is in and a `Countdown` started
  as it entered it; each tick the function looks at `countdown_ended` and moves on.
- **An agent of `behavior`:** `ai.after(a,seconds)` inside its action, `ai.mind_ready` between
  actions ([ai](../ai.md)). An ability's cooldown is the `cooldown` of its row
  (plugin `abilities`).

## A clock whose rate changes

`core.Anchored_Clock` counts its own seconds at a `rate` that may change while something waits on
it. The row is written when the rate changes, never while it holds. What waits keeps the second of
the clock it ends at, an `f64`, instead of a tick:

```odin
@(component)
Brew :: struct {
    clock:core.Anchored_Clock, // its zero value stands still at 0
    ends:f64,                  // s of clock
}

brew_start :: proc(brew:^Brew,time:core.Time,seconds:f64) {
    brew.clock={anchor_tick=time.tick,rate=1}
    brew.ends=core.clock_deadline(brew.clock,time,seconds)
}

brew_tick :: proc(brews:^core.Table(Brew),e:core.Entity,time:core.Time,heat:f32) -> (done:bool) {
    brew:=core.get(brews,e) or_return
    if brew.clock.rate!=heat {
        core.clock_set_rate(&core.edit(brews,e).clock,time,heat)
        brew=core.get(brews,e) or_return
    }
    return core.clock_due(brew.clock,time,brew.ends)
}
```

- `clock_set_rate` rules from the time that ends at this tick on, and the clock never jumps nor goes
  back. A rate that is not above 0 pauses it. Set the rate in one step, before those that read the
  clock in the tick: a reader that ran before it could see an end twice or not at all.
- `clock_due` is true on the one tick that reaches the end, however fast the clock runs: to skip
  time, give it a high rate for one tick. An end it already read is never due.
- `clock_at` gives what it reads and `clock_remaining` its own seconds left, 0 from the end on.

## Pitfalls that fail silently

- Counting ticks (`ticks-=1`, `time.tick%60`) lasts half as long at 120 Hz: give seconds.
- `left-=time.dt` writes the row every tick, so it is copied and sent every tick: keep a
  `Countdown`.
- Asking through `core.edit` (`core.countdown_due(core.edit(t,e).fuse,time)`) stamps the row
  every tick: read with `core.at` or `core.get`, edit only to start or stop.
- An owner that takes with `core.take` refuses what was pushed with `core.later`.
- A queue is not saved: a wait a save must keep is a field of a component, not `core.later`.
- While the clock does not advance (`time.dt` 0) a wait ends on the next tick.
