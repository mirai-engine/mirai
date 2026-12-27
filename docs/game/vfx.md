---
name: vfx
description: Particles and visual effects from game code with the `vfx` plugin - emitters,
  one-shot effects, bursts, impacts, sparks, dust, smoke, per-instance values, layers, channels,
  distance culling.
---

# Game VFX

An effect is a `.particle` asset shown by a `vfx.Particle_Emitter`. Game code spawns emitters and
sends requests. Imports: `plugins:vfx/runtime` as `vfx`,
`plugins:vfx/runtime/effect`, `mirai:engine/scene`, `mirai:core`.

## Map

- An effect once, at a point: [one-shot](#one-shot-effect).
- Start, stop or burst an existing emitter: [requests](#control-an-emitter).
- Other color or rate for one entity: [values](#values-of-one-instance).
- Many hits per tick, each with its place and velocity: [channels](vfx/channels.md); at a marker
  or an ability, with a sound: [cues](audio/cues.md). Far apart: [culling](vfx/culling.md).
- A trail behind each spark: [trails](#trails); a sword trail or slash: [weapons](vfx/weapons.md).
- [Author an effect](#author-an-effect) or check its [modules and mode](vfx/layers.md).

## One-shot effect

The prefab is one entity with `Particle_Emitter{particle=id, active=true, destroy_when_done=true}`
and `loop` off; it deletes itself once its particles are dead. Spawn it as in [spawn and
forget](core/prefabs.md#spawn-and-forget), with `transient=true`, which keeps it out of saves.

## Control an emitter

The next fixed step applies `vfx.Particle_Requests` in order. Rollback draws each birth once.
`vfx.start(requests, e)` begins the cycle of an emitter that waited inactive, bursts at 0 included.
`vfx.stop(requests, e)` lets particles finish; a later start resumes without filling the gap.
`vfx.burst(requests, e, 30)` works in either mode for every layer or just the second with `layer=1`.
`pause` and `resume` freeze and continue live particles; `restart` begins a new generation.
`vfx.run_tree(requests, root)` starts and unpauses a subtree, root included, and keeps tails unless
`restart_live=true`. `vfx.status(clocks, emitter, e)` reports the effect, or a layer with `layer=N`.

## Values of one instance

```odin
err:=vfx.request_value(requests, e, "parameters.heat", f32(0.8)) // layers whose program has it
if err!=.None {core.report(problems, e, "game.vfx", "%s", vfx.error_message(err))}
vfx.request_value(requests, e, "layers.1.rate", f32(40))     // the second layer alone
```

A name is a field path (`rate`, `bursts.0.count`) or `parameters.` and a parameter of the
program, checked when asked; without `layers.N.` a field is of the primary layer and a parameter
of every layer whose program declares it (none: `particle.instance.inspect` says why). Also
`request_value_remove`, `request_values_clear`. Assets belong to the effect. A value changed every
tick allocates nothing.

## Author an effect

Edit the `.particle` v18 document or use `particle.set` and `particle.inspect`. For debris, use
`Mesh` with up to four weighted meshes and `Velocity` facing. See [assets](assets.md).

Sprites start unlit and `stateless`. For scene shadows, use `lit=true` or the `Smoke` preset.
Both switch to `stateful` and keep the same curl path for each birth seed and age.

```odin
fx:=effect.PARTICLE_DEFAULTS
fx.duration, fx.rate, fx.bursts[0] = .05, 0, {count=50, cycles=1}
err:=effect.particle_save("assets/particles/dust.particle", &types, {id=id, info=fx})
```

## Trails

A trail behind each spark: a `Ribbon` effect (`Point`, speed 0) named by `sub_particle` of the
first with `trigger` `Trail`, `sub_count` 1; a program may set `particle.ribbon` in `initialize`.

## Pitfalls

- Particles need an active `vfx` plugin. Select it directly or through `water`. Bad requests report
  `vfx.request`, a full pool `vfx.capacity` (`engine.diagnostics`).
- `destroy_when_done` never fires with `loop` on, unless the emitter is stopped.
- `render.particle_zombie_layer` identifies an active layer with no births or visible pixels.
- An emitter that does not show: `particle.instance.inspect` gives `why`; NaN or Inf in its
  particles report `vfx.nan`, naming the fields of its program that hold them.
