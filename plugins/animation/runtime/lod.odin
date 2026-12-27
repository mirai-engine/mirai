package anim

import "mirai:core"
import scene "mirai:engine/scene"
import "mirai:host"
import "mirai:std/ai"

// How much of the animation of a rig runs in a fixed tick, by its distance to the simulation
// sources (Animation_Budget_Config), never by what a view shows: a world and its copies, and a
// server and its clients, decide alike. Clocks, markers, events and root motion run in every tick;
// the zero value runs everything.
Rig_Lod :: struct {
    period:u32, // ticks between two of its poses (ai.cadence_period); 0 or 1: every tick
    wait:bool,  // not a tick of its cadence: its matching searches only when it must
    skip:bool,  // its pose is not evaluated: it keeps the last one, carried with its entity
    plain:bool, // its grounding, bone dynamics, twists and correctives do not run
}

// The decision of a rig in the tick under way, and the rig whose decision it shares: the rigs
// that follow another (Pose_Source, an attached rig) take that of the first of their chain.
@(private)
Lod_Rig :: struct {
    using lod:Rig_Lod,
    root:i32,    // in Playback.rigs
    read:bool,   // gameplay reads its pose: it runs everything
    modified:bool, // its .character or a Bone_Attachment gives it modifiers
    forced:bool, // a member of its chain changes what it plays, or has no pose yet: it is posed
}

// A rig whose pose gameplay reads in every tick it is on: it is posed with all its modifiers in
// every tick, at any distance, as are those with Bone_Attachments, Hit_Zone_Sets or a
// Camera_Bone_Driver or Viewmodel_Eye, and those a motion target of another rig is a bone or a
// socket of; one a modifier of another rig aims at runs with that rig. The libraries that read a pose add it to their rig while they do (the
// ragdoll, before the tick samples); a game adds it to a rig whose bones it reads or edits.
@(component,shared,life="runtime",description="Poses this rig with all its modifiers in every tick, at any distance: gameplay reads its pose (a ragdoll, a step that reads or edits its bones).")
Pose_Read :: struct {}

// Whether someone watches what the world poses: a dedicated server runs its game without the
// phases Ui and Render (the editor draws the game it plays in its own loop, but runs its Ui).
// Outside a loop of the host (a test, a tool) it is watched.
@(private)
lod_presented :: proc "contextless" (app:^host.App) -> bool {
    if app==nil || app.played_count<=0 {return true}
    for played in app.played[:min(app.played_count,len(app.played))] {if played.phases&{.Ui,.Render}!={} {return true}}
    return false
}

// Decides, before the clocks of the tick, how much of each rig runs: Playback.work.lods by rig.
// A rig gameplay reads (Pose_Read, a Bone_Attachment, a camera or eye bone, a field its curves
// write, its hit zones, the motion target of another rig) runs everything, and so does the chain it is in; without sources, out of Play or with
// cadence_near, cosmetic_distance and crowd_phases 0, everything runs where it is drawn. Where nothing is drawn,
// only what gameplay reads is posed.
@(private)
lod_decide :: proc(playback:^Playback,runtime:^Modifier_Runtime,motion:core.Ref(Motion_Runtime),inputs:Animation_Sample_Lod,
    transforms:^core.Table(core.Transform),parents:^core.Table(core.Parent,.Read),time:core.Time,
    presented:bool,problems:^core.Problems) {
    config,sources:=inputs.budget,inputs.sources.ptr
    lods:=&playback.work.lods
    clear(lods)
    playback.work.presented=presented
    cadence:=config.cadence_near>0 && config.cadence_near<=max(f32)
    cosmetic:=config.cosmetic_distance>0 && config.cosmetic_distance<=max(f32)
    if !time.playing || presented && !cadence && !cosmetic && config.crowd_phases==0 {return}
    count:=len(playback.rigs)
    if !program_array_resize(lods,count) {
        clear(lods)
        memory_problem(problems,core.NONE,"the level of detail of the rigs, so each is posed in full")
        return
    }
    mark :: proc(playback:^Playback,rig:core.Entity) {
        if at:=rig_find(playback,rig);at>=0 {playback.work.lods[at].read=true}
    }
    for &lod,i in lods {
        lod={root=i32(i)}
        if rig:=modifier_rig(core.ref(runtime),playback.rigs[i].entity);rig.row!=nil {lod.modified,lod.read=true,len(rig.attachments)>0}
    }
    reads,drivers,eyes:=inputs.reads,inputs.drivers,inputs.eyes
    fields,zone_sets:=inputs.outputs.fields.ptr,inputs.outputs.zone_sets
    if reads!=nil {for row in 0..<core.count(reads) {mark(playback,core.entity_at(reads,row))}}
    if drivers!=nil {for row in 0..<core.count(drivers) {if driver:=core.at(drivers,row);driver.enabled {mark(playback,driver.rig)}}}
    if eyes!=nil {for row in 0..<core.count(eyes) {if eye:=core.at(eyes,row);eye.enabled {mark(playback,eye.rig)}}}
    if fields!=nil {for bound in fields.fields {mark(playback,bound.player)}}
    if zone_sets!=nil {for row in 0..<core.count(zone_sets) {mark(playback,core.entity_at(zone_sets,row))}}
    // Root motion runs in every tick, and goes where the pose of the rig it aims at is.
    if motion.ptr!=nil {
        for &entry in motion.targets {
            if entry.target.enabled && spatial_reads_rig(entry.target.target,entry.entity) {mark(playback,entry.target.target.entity)}
        }
    }
    // The first rig of each chain: what a rig follows (Pose_Source), else what it is attached to.
    for &lod,i in lods {
        at:=i
        for _ in 0..<count {
            rig:=playback.rigs[at]
            next:=rig_find(playback,rig.leader if rig.leader!=core.NONE else rig.attachment)
            if next<0 || next==i {break}
            at=next
        }
        lod.root=i32(at)
    }
    for lod in lods {if lod.read {lods[lod.root].read=true}}
    slowest:=core.ticks_of(time,config.cadence_slowest)
    for &lod,i in lods {
        if lod.root!=i32(i) || lod.read {continue}
        e:=playback.rigs[i].entity
        distance:=f32(0)
        if at,placed:=constraint_world(transforms,parents,nil,e);placed {
            distance=scene.sources_distance(sources,at.position,at.position)
        }
        period:=ai.cadence_period(distance,config.cadence_near,slowest) if cadence else 1
        lod.period=u32(min(period,u64(max(u32))))
        lod.wait=!ai.cadence_due(time.tick,u64(core.entity_index(e)),period)
        lod.skip=lod.wait || !presented
        lod.plain=!presented || cosmetic && !(distance<=config.cosmetic_distance)
    }
    // What a rig posed in this tick aims a modifier at is posed with it.
    for lod,i in lods {
        if !lod.modified || lods[lod.root].skip {continue}
        rig:=modifier_rig(core.ref(runtime),playback.rigs[i].entity)
        for &goal in rig.overrides {
            if goal.name==0 || !goal.enabled || !spatial_reads_rig(goal.target,goal.rig) {continue}
            if at:=rig_find(playback,goal.target.entity);at>=0 {lods[lods[at].root].lod={}}
        }
    }
    for &lod in lods {if lod.root>=0 {lod.lod=lods[lod.root].lod}}
}

// The decision of the rig at row of Playback.rigs for its state: everything without one.
@(private)
lod_of :: #force_inline proc "contextless" (playback:^Playback,row:int) -> Rig_Lod {
    return playback.work.lods[row].lod if row>=0 && row<len(playback.work.lods) else {}
}

// Once the clocks of the tick ran: a chain is posed whole when one of its rigs changes what it
// plays (a jump of its matching, an action that starts or ends: its blend starts in this tick)
// or has no pose yet, where poses are drawn. Each rig then takes the decision of its chain.
@(private)
lod_settle :: proc(playback:^Playback) {
    lods:=playback.work.lods[:]
    if len(lods)==0 {return}
    if playback.work.presented {
        for row in playback.work.rows {
            if row.rig<0 || int(row.rig)>=len(lods) {continue}
            state:=&playback.states[row.state]
            changed:=state.program.transition!=0 || state.stack!=nil && (state.stack.blend.slots|state.stack.blend.cuts)!=0
            if changed || !state.pose_ready {lods[lods[row.rig].root].forced=true}
        }
    }
    for row in playback.work.rows {
        if row.rig<0 || int(row.rig)>=len(lods) {continue}
        chain:=lods[lods[row.rig].root]
        state:=&playback.states[row.state]
        state.lod.skip=chain.skip && !chain.forced
    }
}

// Starts the bone dynamics and the grounding of a rig over from its pose.
@(private)
lod_restart :: proc "contextless" (rig:Modifier_View) {
    for &binding in rig.grounding {grounding_reset(&binding.record)}
    for &binding in rig.dynamics_states {binding.active=false}
}
