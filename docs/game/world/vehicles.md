# Walkable submarine decks

Use `physics`, `locomotion` and [multiplayer](../networking.md). A walker keeps an active capsule.
Reserve `core.Carried` for a [mounted rider](../character/vehicles.md#mounts). It disables
the rider's body and suppresses network poses.

Build the same hierarchy with stable scene IDs on each end. Use unit scales. Import
`phys "plugins:physics/runtime"`, `loco "plugins:locomotion/runtime"`,
`inp "mirai:engine/input"`, `cam "mirai:engine/camera"` and `"mirai:engine/volume"`.

| Entity | Parent and local position (m) | Components |
| --- | --- | --- |
| Sea | Root, `{0,10,0}` | `volume.plane()`, `phys.Fluid{density=1000}` |
| Hull | Root, `{0,-0.25,0}` | `phys.RIGID_BODY_KINEMATIC`, `phys.collider_box({5,0.25,12})`, `Replicate` |
| Dry room | Hull, `{0,1.5,0}` | `volume.box({3,2,10})`, `phys.Fluid{priority=1,density=0}` |
| Diver | Hull, `{0,0.25,0}` | `phys.character_default()`, `phys.collider_character()`, `loco.WALK_DEFAULT`, `loco.SWIM_DEFAULT`, `inp.Move_Input{}`, `Replicate` |
| Eyes | Diver, origin | `render.Camera`, `cam.camera_preset(.First_Person).follow` |

The box sizes are half extents. The dry volume cuts the sea out of the cabin. Its side at
local x = 3 m is an open airlock with two metres of submerged floor beyond it. Add wall
colliders as hull children around the opening. Slow the boat for recovery so the swimmer
can keep up. A default swimmer makes 2 m/s through still water.

## Predict the deck

Use `multiplayer.Replicate{audience=.Always,priority=1}` on both bodies. The server seats
the player on the diver. Leave `predict` off so the observer interpolates. Standing couples
the deck to the predicted character. At 60 Hz, `Net_Settings.critical_ticks=120` keeps the
deck predicted for two seconds after contact ends. Allow replay time for both bodies.

In fixed intent, given `targets: ^core.Table(core.Pose_Target,.Read)` and
`requests: ^phys.Body_Requests`, run the same course on the server and in prediction.

```odin
if target,has:=core.get(targets,hull);!has || !target.follow {
    position,rotation:=course(time.tick) // same route and start tick on both ends
    phys.move_kinematic(requests,hull,position,rotation)
}
```

## Fixed order

1. In `begin`, after `net_tick_head` and before `physics_pose_targets`, apply the helper
   below to the received locomotion mode. This also restores the frame during replay.
2. In intent, drive the hull as above and keep the seat on the diver. Let the seat supply
   movement. Rotate custom deck input into world axes once. Physics adds support velocity.
3. In `simulate`, `locomotion_step` supplies the drive, `physics_step` resolves support and
   fluid, then `locomotion_settle` chooses the [mode](../character/swimming.md).
4. In `react`, apply the helper again with the settled mode before `net_tick_tail` publishes
   the local pose. In `late`, the eyes follow the predicted body.

For this single cabin the diver is aboard whenever out of the water. With several rooms,
track which hull owns the doorway in a replicated entity field. Pass that hull or
`core.NONE` as `next`. Keep the same world pose and velocity across the change.

```odin
deck_frame :: proc(
    parents:^core.Table(core.Parent),locals:^core.Table(core.Transform),
    diver,next:core.Entity,
) -> bool {
    old,_:=core.get(parents,diver)
    if old.entity==next {return true}
    world:=core.world_of(locals,parents,diver) or_return
    local:=core.local_under(locals,parents,next,world) or_return
    if next==core.NONE {
        core.remove(parents,diver)
    } else if !core.add(parents,diver,core.Parent{entity=next}) {return false}
    core.edit(locals,diver)^=core.from_math(local)
    return true
}
```

Call with `next := state.mode==loco.MODE_SWIMMING ? core.NONE : hull`. Change only the
coordinate frame. Use `core.place` for an actual teleport.

Observers receive the parent and local pose together. Between samples that use different
parents, the observer holds the earlier pose until the new sample is due. While the diver
walks on deck, extrapolation uses movement relative to the hull. The hull supplies its own
motion once.
