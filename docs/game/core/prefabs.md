# Hierarchy, prefabs and spawning

A [prefab](../assets.md) is a `.prefab` asset with one root. Spawning copies that root and
its children. Use Create > Prefab, File > New prefab, a selection, or `scene.new` with
`kind` set to `Prefab`. The editor opens it in studio light. Code names it by its path
under `assets/` (`"pets/Dog.prefab"`) or its `base.Asset_Id`, as in `Spawn_Point.prefab`.
Every scene and prefab ships.

- `mirai generate` and builds check literal spawn paths against the project's prefabs.
- A `.scene` is a level, even with one root. Load it whole or put it under an entity with
  `scene.Scene_Reference` as a section, loaded with its scene or via `scene.section_request`.
- `mirai scene write` derives a `Scene_Reference.extents` left out or `[0,0,0]` (half its box) from
  the scene's meshes, shapes and volumes, not terrain. `mirai scene check` says if it outgrew it.
- The section a player stands in loads first; the player is held there, drawn and at rest, until it
  joins (`core.place` still moves it). A game with its own loading zone (a lift, a screen) sets
  `scene.Section_Settings{wait=.Free}` and waits for `scene.ready_at(references,worlds,point)`, also
  ahead of a vehicle that slows.
- A scene a prefab references loads with each copy of it.

## Spawn and forget

For a short-lived effect, call
`scene.spawn(spawner,"arena/Burst.prefab",{position=point},transient=true)`.
The prefab can manage its own lifetime.

## Spawn and initialize

```odin
import "mirai:engine/scene"
import phys "plugins:physics/runtime"

launch :: proc(spawner:scene.Spawner,bodies:^phys.Body_Requests,at:core.Transform,
               owner:core.Entity,velocity:[3]f32) {
    box:=scene.spawn(spawner,"Box.prefab",at)
    if box==core.NONE {return}
    core.commands_put(spawner.commands,box,Owner{entity=owner})
    phys.set_velocity(bodies,box,velocity)
}
```

The third argument places the root. A zero rotation is identity and a zero scale becomes 1.
Use `parent=` to attach it and `transient=true` to omit its persistent `Id`. The root's
`scene.Prefab_Instance.prefab` identifies its source. A rejected spawn returns `core.NONE`
and reports `scene.spawn` with the reason.

- `core.commands_put` sets a whole component in the spawning function. It replaces a staged
  prefab value or adds a missing row. Either way your value wins when the prefab loads.
  Rows appear at the end of the function. Once settled, only the table's writer can edit them.
  Use `core.commands_added` to inspect a staged row or change individual fields.
- To create without a prefab, call `core.commands_create(commands)` and use `commands_add`
  or `commands_add_default` for the rows it needs, including `core.Transform`.
- With the physics plugin, velocity, impulses, forces and kinematic targets sent to a pending
  root wait for its first body step. Despawning cancels them. A missing body reports
  `physics.request_body`. Put the `Rigid_Body` on the root or address its child directly.

## Readiness

Scene loads automatically preload prefabs referenced in the document or world, including those
nested in other prefabs. Use `scene.Prefab_Preload` for paths only code knows. A cold spawn
returns a root with `scene.Prefab_Pending` immediately and reports `scene.spawn_pending` once per
prefab while it loads. A new scene stops the old reads.

`scene.ready(spawner,box)` means the live root has been instantiated. It includes rows staged
in the current function. Textures can still stream and `phys.collider_ready` checks collision
separately. To react once, receive `core.Ref(scene.Spawn_Events)` and read its logs.

- `ready.items` contains a `scene.Spawn_Ready` with `entity` and `prefab` for each completed spawn.
- `failed.items` gives the load `error` or sets `cancelled` if the pending root was destroyed.
  Use the handle to match the request. The failed root is gone.

## At spawn points

A `spawn.Spawn_Point` (plugin `spawn`) is a place of the scene where its `prefab` appears. With
`players` on it is one of the players': a player's body appears at the point asked for, or else at
the next one of the players' in turn, of the prefab asked for, or else the point's, or else
`Spawn_Settings.prefab`. While such a prefab is named, each seat gets its body there with no code
([character](../character.md)). With `players` off only the game spawns there, so the point of an
enemy never gives a player its body:

```odin
import spawn "plugins:spawn/runtime"

// An enemy every 10 s, at most 3 alive: Enemy is a component its prefab carries.
@(storage)
Enemy_Clock :: struct {next:u64}

@(step="fixed",server)
enemies_appear :: proc(enemies:^core.Table(Enemy,.Read),requests:^spawn.Spawn_Requests,
    clock:^Enemy_Clock,time:core.Time) {
    if core.count(enemies)>=3 || !core.due(time,clock.next) {return}
    spawn.spawn(requests,core.NONE) // at the next point without players, of its prefab
    clock.next=core.deadline(time,10)
}
```

- `spawn.spawn(requests,core.NONE,path,point)` names a prefab or a point; without them the points
  without players are taken in turn. The copy has its own `core.Id`, so the API names it.
- A client cannot spawn: the server does, and the copy reaches the clients when its prefab
  carries `multiplayer.Replicate`.

## Hierarchy

`core.Transform` is local to the `core.Parent`; `core.World_Transform` (`position`, `rotation`)
is the result, read with `^core.Table(core.World_Transform,.Read)`. Never keep your own child list.

```odin
// hierarchy:core.Ref(core.Hierarchy)
for c:=core.first_child(hierarchy,e);c!=core.NONE;c=core.next_sibling(hierarchy,c) {...}
```

- Whole subtree, parents before children:
  `for at:=root;at!=core.NONE;at=core.subtree_next(hierarchy,root,at) {...}`.
- `core.destroy(commands,e)` destroys what hangs from e with it at the settle; take a child out
  first (`core.remove(parents,child)`) to keep it.
- Upward: `core.ancestor_with(parents,table,e)` and `core.is_under(parents,e,ancestor)`, with
  `parents:^core.Table(core.Parent,.Read)`.

## Pitfalls that fail silently

- The `Hierarchy` shows a `Parent` only after the function that wrote it ends.
