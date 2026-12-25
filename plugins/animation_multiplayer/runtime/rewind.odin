package animation_multiplayer

import "base:runtime"
import "core:math/linalg"
import "mirai:core"
import mm "mirai:std/math"
import anim "plugins:animation/runtime"
import multiplayer "plugins:multiplayer/runtime"

// The places of the zones of an entity in a tick.
Zone_Rewound :: struct {
    entity:core.Entity,
    root:core.Entity, // with multiplayer.Rewind: the entity, or its nearest ancestor that has it
    jumped:bool,
    placed_bits:u16,
    generation:u32, // zone definitions used to place the bones
    placed:[anim.HIT_ZONES]anim.Zone_Placed,
}

Zone_Frame :: struct {
    tick:u64, // 0: empty
    count:int,
    entries:[]Zone_Rewound, // room for as many entities as the poses of multiplayer.Rewind_History
}

// Server: a frame per tick, by tick modulo its length, as many as Rewind_History has. Of this end:
// neither copied with the world nor sent.
@(storage,life="world_host")
Zone_History :: struct {
    frames:[]Zone_Frame,
    entries:[]Zone_Rewound,
    records:core.Records(anim.Hit_Zones), // the host owns the set for the life of the world
    allocator:runtime.Allocator,
}

zone_history_free :: proc(history:^Zone_History) {
    delete(history.frames,history.allocator)
    delete(history.entries,history.allocator)
    history^={}
}

// Reserve the entire ring on the first recording so a stable tick never allocates.
@(private)
zone_history_make :: proc(history:^Zone_History,slots,entities:int,allocator:runtime.Allocator) -> bool {
    zone_history_free(history)
    history.allocator=allocator
    error:runtime.Allocator_Error
    if history.frames,error=make([]Zone_Frame,slots,allocator);error!=nil {return false}
    if history.entries,error=make([]Zone_Rewound,slots*entities,allocator);error!=nil {zone_history_free(history);return false}
    for &frame,index in history.frames {frame.entries=history.entries[index*entities:][:entities]}
    return true
}

// At the end of a tick on a server, after the poses: the placed zones of every entity with Rewind
// and of what hangs from one (the rigs of a modular character), under the number of the tick.
// Nothing runs in a world without zones.
@(step="fixed",loops="game",stage="end",after="rewind_record",before="net_tick_tail")
zone_history_record :: proc(
    session:core.Ref(multiplayer.Net_Session),time:core.Time,
    poses:^core.Table(anim.Hit_Zone_Pose,.Read),rewinds:core.Ref(multiplayer.Rewind_History),
    records:core.Records(anim.Hit_Zones),history:^Zone_History,allocator:runtime.Allocator,
    problems:^core.Problems,marked:^core.Table(multiplayer.Rewind,.Read),parents:^core.Table(core.Parent,.Read),
) {
    if core.count(poses)==0 && len(history.frames)==0 {return}
    if session.ptr==nil || !session.host_ready || session.mode!=.Server || time.resimulating || rewinds.ptr==nil {return}
    slots:=len(rewinds.frames)
    if slots==0 {return}
    entities:=len(rewinds.frames[0].poses)
    if len(history.frames)!=slots || len(history.frames[0].entries)!=entities {
        if !zone_history_make(history,slots,entities,allocator) {
            core.report(problems,core.NONE,"animation.rewind","the hit zones of %d ticks for lag compensation were not made (out of memory); free memory, or lower Net_Settings.replication.history_seconds or rewind_entities",slots-1)
            return
        }
    }
    history.records=records
    frame:=&history.frames[time.tick%u64(slots)]
    frame.tick,frame.count=time.tick,0
    saved:=&rewinds.frames[time.tick%u64(slots)]
    if saved.tick!=time.tick {return}
    if core.count(marked)==0 {return}
    for row in 0..<core.count(poses) {
        e,pose:=core.entity_at(poses,row),&poses.values[row]
        if pose.placed_bits==0 {continue}
        root:=core.ancestor_with(parents,marked,e)
        if root==core.NONE {continue}
        for p in saved.poses[:saved.count] {
            if p.entity!=root {continue}
            if frame.count==len(frame.entries) {
                core.report(problems,e,"animation.rewind","its hit zones are not remembered for lag compensation: more than %d rigs have zones under entities with Rewind; give them to fewer, or raise Net_Settings.rewind_entities",len(frame.entries))
                return
            }
            frame.entries[frame.count]={e,root,p.jumped,pose.placed_bits,pose.generation,pose.placed}
            frame.count+=1
            break
        }
    }
}

// The zones at a tick, as zones_at, of the next rig recorded under an entity with Rewind, itself
// included. at starts at zero and keeps the place between calls.
zones_next :: proc(history:^Zone_History,root:core.Entity,tick:f64,at:^int) -> (zones:Zone_Rewound,ok:bool) {
    if history==nil || len(history.frames)==0 || !(tick>=1 && tick<f64(max(u64))) {return}
    whole:=u64(tick)
    frame:=&history.frames[whole%u64(len(history.frames))]
    if frame.tick!=whole {return}
    for at^<frame.count {
        entry:=&frame.entries[at^]
        at^+=1
        if entry.root==root {return zones_at(history,entry.entity,tick)}
    }
    return
}

// The zones of e at a tick with fraction: between the frames of the two ticks around it, or the
// one before a teleport (multiplayer.REWIND_TELEPORT). False when the history does not have it.
zones_at :: proc(history:^Zone_History,e:core.Entity,tick:f64) -> (zones:Zone_Rewound,ok:bool) {
    if history==nil || !(tick>=1 && tick<f64(max(u64))) {return}
    whole:=u64(tick)
    zones=zone_find(history,e,whole) or_return
    fraction:=f32(tick-f64(whole))
    if fraction<=0 {return zones,true}
    after,has_after:=zone_find(history,e,whole+1)
    if !has_after || after.jumped || after.placed_bits!=zones.placed_bits ||
        after.generation!=zones.generation {return zones,true}
    for &at,i in zones.placed {
        if zones.placed_bits&(u16(1)<<u16(i))==0 {continue}
        next:=after.placed[i]
        if linalg.length(next.position-at.position)>multiplayer.REWIND_TELEPORT {continue}
        at={linalg.lerp(at.position,next.position,fraction),mm.quat_nlerp(at.rotation,next.rotation,fraction)}
    }
    return zones,true
}

@(private)
zone_find :: proc(history:^Zone_History,e:core.Entity,tick:u64) -> (zones:Zone_Rewound,ok:bool) {
    if len(history.frames)==0 || tick==0 {return}
    frame:=&history.frames[tick%u64(len(history.frames))]
    if frame.tick!=tick {return}
    for &entry in frame.entries[:frame.count] {
        if entry.entity==e {return entry,true}
    }
    return
}

// Test the historical placements against the rig's zone definitions. The current pose
// identifies the binding, never the position used for the ray.
hit_zones_ray_at :: proc(history:core.Ref(Zone_History),sets:^core.Table(anim.Hit_Zone_Set,.Read),
    zones:^core.Table(anim.Hit_Zone_Pose,.Read),entity:core.Entity,tick:f64,
    origin,direction:[3]f32,max_distance:f32,radius:f32=0) -> (hit:anim.Zone_Hit,ok:bool) {
    if sets==nil || zones==nil {return}
    index:=core.row_of(zones,entity)
    if index<0 {return}
    set:=core.get(sets,entity) or_return
    past:=zones_at(history.ptr,entity,tick) or_return
    if zones.values[index].generation!=past.generation ||
        past.generation!=core.records_generation(history.records) {return}
    return anim.zones_ray(anim.zones_of(history.records,set.zones),past.placed[:],past.placed_bits,
        origin,direction,max_distance,radius)
}
