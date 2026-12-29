# Particles: the `vfx` plugin

Particles simulated, lit and drawn on the GPU. Editor: [vfx-editor.md](vfx-editor.md). Guides:
[vfx](../../../../docs/game/vfx.md), [layers](../../../../docs/game/vfx/layers.md),
[channels](../../../../docs/game/vfx/channels.md) and
[weapons](../../../../docs/game/vfx/weapons.md).

## Format

A `.particle` has up to 32 layers of `Particle_Info` (`plugins/vfx/runtime/effect/effect.odin` says
what each field does), with their parameters.

- Look for a field before writing a program: vortex, orbit, curl noise, radial speed, drag, flipbook
  with motion vectors and ribbon fade are there.
- **Shape** of birth (point, sphere, cone, box, circle, cylinder, line, surface of a mesh), moved
  per layer by `shape_offset`: no extra entity to raise a layer.
- **Render** as sprite, mesh, ribbon, beam, or only light. Meshes blend by the `alpha_mode` of their
  material; `blend` is for the others.
- Paths (`rate`, `layers.1.rate`, `bursts.0.count`, `parameters.heat`) name a value in overrides,
  API and merges alike. The text of a program cannot be overridden.

## Game

- `Particle_Emitter` plays by `active`; stopping lets the living ones end. `destroy_when_done`
  destroys the whole subtree.
- `Particle_Requests` starts, stops, bursts and changes values. `Particle_Override` does it by data,
  without allocating.
- The same emitter gives the same births: they depend on its `Id`.
- What does not fit is `vfx.capacity` (`Particle_Settings`); with a `capacity` of 0 the pool grows
  instead (`pool_grow`), without its particles.

## Particle lights

`Particle_Info.light` gives lights without shadow to the
[dynamic ones](../../mirai-rendering/references/lights.md#local-lights), with a cap per layer and
per project (`vfx.lights_over`). Without a range each reaches as far as its intensity shows, and
without a fraction the emitters share those of the world by level (`lights_each`). A layer that only
gives light writes first, so sparks do not take its place.

## Animation spans

`Particle_Animation_Span` turns an emitter on during a span of the animation of its entity or
parent, also when the action is interrupted. For a single burst use the cues of the `.character`
([cues](../../../../docs/game/audio/cues.md)).

## Culling

`cull_distance` and `max_instances` of the first layer pause the whole emitter, by distance to the
simulation sources, never to the view. Without a distance, `cull_distance_of` finds it from the
values of the effect alone, so every machine agrees; what has no known reach never waits.

## Surfaces and resources

- `Surface` births over a mesh, also posed. A program declares what it reads with
  `//! resource name surface|channel|grid|bones|transform`, and `Particle_Emitter.bindings` says
  from which entity. Without one, a surface and bones are those of the nearest entity it hangs from
  that draws them, and any resource the only entity of its name around it (`resource_named`). What
  is still not found reads empty.
- `medium` keeps a layer in the air or in water and ends it at the surface.
- `vfx.run_tree` starts every emitter under an entity.

## Grids and stages

`Particle_Grid` is a field of cells that programs read and write, which can follow the view. Two
emitters cannot run the same one (`vfx.grid`). `//! stage name over particles|grid [iterations N]`
adds passes between birth and update, also to look at neighbors.

## World textures

`Particle_World_Texture` shows a layer of a flat grid to Surface programs, with the values of the
previous frame.

## Volumes

`Particle_Volume` draws the layer 0 of a 3D grid as smoke (`x`) and glow (`y`). Large ones go
through the [fog](../../mirai-plugins/references/render-plugins.md#fog), when there is one, and
share its light; fine ones march by themselves. Both sample with `media_field.slang`.

## Channels

Anyone asks for an effect with `core.birth` and its channel; a `Particle_Channel` of that name
answers. `silent` keeps the births only for a program that reads them. A replay finds the births it
already made by `Birth.by`, or by place when it has none, so nothing repeats: give `by` whenever
there is one. Too many in a tick are `vfx.births`.

## UI effects

A `Particles` node of a `.ui` runs also in pause, without light or collision.

## GPU

### Automatic layer mode

- **`Stateless`** computes each particle from its age: it takes no memory, seeks at once and starts
  prewarmed. **`Stateful`** simulates. The author does not choose: a layer passes to stateful when
  it needs it (collision, attractors, ribbons, sub-emitters, programs, depth sorting, lights, a
  surface...).
- Both share format, modules and shaders of drawing: never a second format or backend for one of
  them.
- At run time one also passes for what its entity has, such as moving in world space.
  `particle.inspect` gives the reason. Losing it by accident in a layer with many particles is
  expensive.

### Pools and emitters

One pool per world; a stable frame uploads nothing. Positions are relative to the origin of the
renderer: a program that stores places of the world declares `//! rebase`. Programs, surfaces and
channels have no bounds to calculate, so they are never culled by the view.

### Births and steps

A long frame is simulated in several steps, up to a limit.

### Vfx programs

The contract is `shaders/include/mirai_vfx.slang`
([programs](../../mirai-rendering/references/shaders.md#programs)): `initialize`, `update` before
the forces of the effect, and `render`. With `//! births` it says how many are born and needs
`max_particles`. Example: `plugins/vfx/shaders/orbit.slang`.

Sprite `pivot` is a UV measured from the top left, centered by default. Surface programs for
sprites and blended meshes read `particle_center` (origin-relative), `particle_velocity` (world
m/s) and four custom `particle_data` vectors set by `visual.data` and `visual.given`
([example](../../../../docs/game/vfx/layers.md#particle-data-in-a-surface-program)).

### Passes

Simulation, lights and sorting go in `Simulate`; opaque meshes in `Lit`; the rest in `Blend`, after
the volumes. Unlit sprites cost much less than lit ones, and one with a normal map or a Surface
program is shaded per pixel.

Each view sorts and draws only the sprites of a large sorted emitter that reach it
(`particle_cull`); simulation and particle lights keep every particle. Unsorted ones are drawn
whole: the test costs more than the vertices it saves. `effect.particle_sorted` says which sort.

### Outlines

`outline.odin` finds once per image the convex fan (`std/geom` `alpha_polygon`) of what its frames
show, and `particle_outline` grows it in the vertex shader by the filter of the level each sprite
samples, so the image is the same. A view takes it only from `OUTLINE_FRAGMENTS` saved a sprite:
below that the extra vertices cost more. Measure with `bench_particle_outlines`
(`-define:VFX_BENCH_PARTICLES=100000`).

### Distortion

`Distort` moves the image behind, once for all, and never drags what is in front.

## Ribbons

A particle joins the ribbon of its emitter, or of `particle.ribbon`. Stopping, starting or
teleporting starts another one. `ribbon_axis=Emitter_Up` fixes its width (a sword); otherwise it
looks at the camera.

## Mesh particles

One draw per mesh and program. They leave motion vectors but are not in rays or GI.

## Verification

- `mirai test plugins/vfx/runtime/effect plugins/vfx/runtime plugins/vfx_animation/runtime
  plugins/vfx/editor --no-gpu`.
- GPU: `MIRAI_VALIDATION=1 mirai test plugins/vfx/runtime gpu_test.odin
  -define:ODIN_TEST_THREADS=1`.
