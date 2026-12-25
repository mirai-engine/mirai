package abilities_multiplayer

import "mirai:core"
import inp "mirai:engine/input"
import ab "plugins:abilities/runtime"
import anim "plugins:animation/runtime"
import rewind "plugins:animation_multiplayer/runtime"
import multiplayer "plugins:multiplayer/runtime"
import phys "plugins:physics/runtime"

// Lag compensation of the rays of abilities. On a server, a pellet that the seat of a remote player
// aimed is judged where that player saw the others: at the tick its input says it showed them
// (multiplayer.rewind_tick), against the hit zones of each entity with multiplayer.Rewind and of the
// rigs that hang from it as they were then, or its colliders at its pose then without zones, and against
// the rest of the world as it is. It runs between abilities_step and abilities_shots without moving the world.

// What the lag compensation of a tick reads.
@(params)
Rewind_World :: struct {
    seats:core.Ref(inp.Seats),
    net_seats:^core.Table(multiplayer.Net_Seat,.Read),
    inputs:core.Ref(multiplayer.Remote_Inputs),
    rewinds:core.Ref(multiplayer.Rewind_History),
    history:core.Ref(rewind.Zone_History),
    marked:^core.Table(multiplayer.Rewind,.Read),
    physics:core.Ref(phys.Physics_State),
    zone_sets:^core.Table(anim.Hit_Zone_Set,.Read),
    zone_poses:^core.Table(anim.Hit_Zone_Pose,.Read),
    zones:core.Records(anim.Hit_Zones),
    time:core.Time,
}

// Judges each pellet a remote seat aimed at the tick its player saw, before abilities_shots
// applies it. Nothing runs in a tick without pellets or without rewound entities.
@(step="fixed",loops="game",server,after="abilities_step",before="abilities_shots",stale="Rewind_History Zone_History")
abilities_rewind :: proc(shots:^ab.Ability_Shots,w:Rewind_World) {
    if shots.count==0 || core.count(w.marked)==0 || w.history.ptr==nil {return}
    w:=w
    for &shot in shots.items[:min(shots.count,ab.SHOTS)] {
        if shot.resolved || shot.aim==core.NONE {continue}
        net,remote:=core.get(w.net_seats,inp.seat_of(w.seats,shot.aim))
        if !remote || net.connection==0 {continue}
        tick:=multiplayer.rewind_tick(w.inputs,net.connection,w.time) or_continue
        shot.hit=shot_rewind(&w,&shot,tick)
        shot.resolved=true
    }
}

// Where a pellet stops when the entities with Rewind are where they were at tick: their zones then
// (their colliders then, without zones), and the rest of the world as it is now. The zones of a rig
// that hangs from one of them are hits of that one.
shot_rewind :: proc(w:^Rewind_World,shot:^ab.Ability_Shot,tick:f64) -> ab.Shot_Hit {
    present:=ab.Shot_World{physics=w.physics,zone_sets=w.zone_sets,zone_poses=w.zone_poses,zones=w.zones}
    marked:=w.marked.entities[:core.count(w.marked)]
    passes:=make([dynamic]core.Entity,0,2*len(marked),context.temp_allocator)
    append(&passes,..marked)
    for e in marked {
        at:=0
        for zones in rewind.zones_next(w.history.ptr,e,tick,&at) {
            if zones.entity!=e {append(&passes,zones.entity)}
        }
    }
    best:=ab.shot_cast(&present,shot,passes[:])
    for e in marked {
        if e==shot.aim || e==shot.user {continue}
        at:=0
        zoned:=false
        for zones in rewind.zones_next(w.history.ptr,e,tick,&at) {
            zones:=zones
            zoned=true
            // Placed by other definitions than those now, before a reload: they are of no shape.
            pose,_:=core.get(w.zone_poses,zones.entity)
            if pose.generation!=zones.generation || zones.generation!=core.records_generation(w.zones) {continue}
            set,has:=core.get(w.zone_sets,zones.entity)
            hit:=anim.zones_ray(anim.zones_of(w.zones,set.zones) if has else nil,zones.placed[:],zones.placed_bits,shot.origin,shot.direction,best.distance,shot.radius) or_continue
            best={entity=e,point=hit.point,normal=hit.normal,distance=hit.distance,zone=i8(hit.zone),tags=hit.tags}
        }
        if zoned || w.rewinds.ptr==nil {continue}
        position,rotation:=multiplayer.rewind_pose(w.rewinds.ptr,e,tick) or_continue
        hit:=phys.raycast_at(w.physics,e,position,rotation,shot.origin,shot.direction,best.distance) or_continue
        if hit.distance<best.distance {best={entity=e,point=hit.point,normal=hit.normal,distance=hit.distance,zone=-1}}
    }
    return best
}
