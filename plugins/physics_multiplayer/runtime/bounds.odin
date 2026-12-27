package physics_multiplayer

import "core:math/linalg"
import "mirai:core"
import mm "mirai:std/math"
import multiplayer "plugins:multiplayer/runtime"
import phys "plugins:physics/runtime"

// How far what an entity with Replicate collides with reaches, for one that says no radius: a ship is
// seen from as far as its hull, and a client foresees touching it as wide as it is.

BOUNDS_SLACK :: f32(0.25) // of a radius: a body that turns in its box, or grows less than this, keeps its own

@(storage,life="transient")
Bounds_Seen :: struct {
    colliders,replicates:core.Seen,
    waiting:bool, // a Collider had no shape yet when it was looked at: its mesh loads
}

@(step="fixed",loops="game",stage="end",before="net_tick_tail")
replicate_bounds :: proc(
    replicates:^core.Table(multiplayer.Replicate,.Read),bounds:^core.Table(multiplayer.Replicate_Bounds),
    colliders:^core.Table(phys.Collider,.Read),rigids:^core.Table(phys.Rigid_Body,.Read),
    locals:^core.Table(core.Transform,.Read),parents:^core.Table(core.Parent,.Read),
    physics:core.Ref(phys.Physics_State),seen:^Bounds_Seen,time:core.Time,
) {
    if time.resimulating || physics.ptr==nil || !physics.ready {return}
    if !(core.touched(colliders,&seen.colliders) | core.touched(replicates,&seen.replicates) | seen.waiting) {return}
    seen.waiting=false
    for row:=core.count(bounds)-1;row>=0;row-=1 {
        e:=core.entity_at(bounds,row)
        if config,has:=core.get(replicates,e);!has || config.radius!=0 {core.remove(bounds,e)}
    }
    for row in 0..<core.count(replicates) {
        if core.at(replicates,row).radius!=0 {continue}
        e:=core.entity_at(replicates,row)
        box,made:=phys.collider_bounds(physics,e)
        // Its body has the shapes that hang from it too; without one, its own shape may be of the body of another.
        if core.has(rigids,e) || !made {box,made=phys.body_bounds(physics,e)}
        if !made {
            seen.waiting|=core.has(colliders,e)
            continue
        }
        place,placed:=core.world_of(locals,parents,e)
        if !placed {continue}
        radius:=reach_of(box,place.position)
        had,known:=core.get(bounds,e)
        if known && abs(radius-had.radius)<=BOUNDS_SLACK*had.radius || !(radius>0 && radius<=max(f32)) {continue}
        core.add(bounds,e,multiplayer.Replicate_Bounds{radius=radius})
    }
}

// How far from a point the farthest corner of a box is.
@(private)
reach_of :: proc "contextless" (box:mm.Aabb,point:[3]f32) -> f32 {
    return linalg.length(linalg.max(linalg.abs(box.min-point),linalg.abs(box.max-point)))
}
