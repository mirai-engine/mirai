package anim

import cmath "core:math"
import "core:mem"
import "mirai:core"
import "mirai:std/base"
import lib "mirai:std/anim"

// A crowd: the rigs of a tick that loop one clip alone at one pace, each at its own place of it.
// Once they are more than the phases of the clip, each rig shows the pose of the nearest phase, so
// a tick samples a pose a phase and the frames that draw them build a palette a phase
// (Pose_Palette_Work.posed). Phases run with the clip: they are places relative to the first rig of
// the crowd, so a rig moves on as smoothly as alone, off its clock by half a phase or so. Clocks,
// markers, events, curves and root motion stay its own.
//
// It goes by what the world plays, never by a view, so every end and every replay decide alike.

// Seconds of the clip between two phases at most: a long clip has more phases.
CROWD_STEP :: 1.0/15
// Phases away from its place at which a rig keeps the phase it had: past the half that picks one, so
// that roundoff does not take a rig between two of them from one to the other and back.
CROWD_HOLD :: .75

@(private)
Pose_Crowd :: struct {
    row:i32,       // the first of its rigs, in Playback.work.rows
    count:i32,
    phases:i32,    // 0: too few rigs to share
    first:i32,     // in Playback.work.crowd_rows: by phase, 1 + the row that samples it
    time,step:f32, // of the first rig in the clip, and between two phases
}

// Whether the pose of a row is its clip alone, which nothing but the skin reads.
@(private)
crowd_joins :: proc(playback:^Playback,row:^Pose_Row) -> bool {
    lods:=playback.work.lods[:]
    if row.content==0 || row.programmed || row.rig<0 || int(row.rig)>=len(lods) {return false}
    lod:=&lods[row.rig]
    rig:=playback.rigs[row.rig]
    if lod.read || lod.modified || rig.leader!=core.NONE || rig.attachment!=core.NONE {return false}
    animation:=&row.animation
    if !animation.playing || animation.mirror || !(animation.weight>=1) || row.sought>=0 {return false}
    state:=&playback.states[row.state]
    // A .character warps, blends and corrects each of its rigs by its own movement.
    if state.program.kind==CHARACTER_KIND || state.fader.outgoing_count>0 {return false}
    if stack:=state.stack;stack!=nil && (stack.slots>0 || suppression_share(state,.Locomotion)!=1) {return false}
    player:=state.fader.current
    clip:=lib.clip_data(&playback.work.contents[row.content-1].lib,player.clip)
    return clip.loop==.Loop && clip.duration>0 && player.speed!=0 && player.weight==1
}

@(private)
crowd_same :: proc "contextless" (playback:^Playback,a,b:^Pose_Row) -> bool {
    x,y:=&playback.states[a.state],&playback.states[b.state]
    return x.tracks==y.tracks && x.shared_topology==y.shared_topology && x.fader.current.clip==y.fader.current.clip &&
        x.fader.current.speed==y.fader.current.speed && a.dt==b.dt && a.animation.root_motion==b.animation.root_motion
}

// Gives each row of the tick the phase it shows and the row that samples it, once lod_settle said
// which are posed. phases: of a clip at least (Animation_Budget_Config.crowd_phases); 0: none is
// shared. Without memory each rig is posed by itself.
@(private)
crowds_form :: proc(playback:^Playback,phases:u16,problems:^core.Problems) {
    work:=&playback.work
    rows:=work.rows[:]
    if phases==0 || len(work.lods)==0 || len(rows)<=int(phases) {
        for row in rows {playback.states[row.state].phase=0}
        return
    }
    clear(&work.crowds)
    if !program_array_resize(&work.crowd_rows,2*len(rows)) || !program_array_reserve(&work.crowds,len(rows)) {
        for row in rows {playback.states[row.state].phase=0}
        memory_problem(problems,core.NONE,"the shared poses of its crowds, so each rig is posed by itself")
        return
    }
    // By hash first: 1 + the crowd.
    slots:=work.crowd_rows[:]
    mem.zero_slice(slots)
    for &row,i in rows {
        row.crowd=0
        if !crowd_joins(playback,&row) {continue}
        state:=&playback.states[row.state]
        key:=u64(state.tracks)<<32|u64(state.fader.current.clip)
        slot:=int(base.hash_u64(base.hash_combine(key,u64(transmute(u32)state.fader.current.speed)))%u64(len(slots)))
        for slots[slot]!=0 && !crowd_same(playback,&rows[work.crowds[slots[slot]-1].row],&row) {slot=(slot+1)%len(slots)}
        if slots[slot]==0 {
            append(&work.crowds,Pose_Crowd{row=i32(i)})
            slots[slot]=i32(len(work.crowds))
        }
        row.crowd=slots[slot]
        work.crowds[row.crowd-1].count+=1
    }
    // Then by phase. Each crowd that shares has more rigs than phases, so they fit in the rows.
    mem.zero_slice(slots)
    used:=i32(0)
    for &crowd in work.crowds {
        row:=&rows[crowd.row]
        library:=&work.contents[row.content-1].lib
        player:=playback.states[row.state].fader.current
        duration:=lib.clip_duration(library,player.clip)
        count:=max(f32(phases),cmath.ceil(duration/CROWD_STEP))
        if f32(crowd.count)<=count {continue}
        crowd.phases,crowd.first=i32(count),used
        crowd.time,crowd.step=lib.player_time(library,player),duration/count
        used+=crowd.phases
    }
    for &row,i in rows {
        state:=&playback.states[row.state]
        crowd:=&work.crowds[row.crowd-1] if row.crowd!=0 else nil
        if crowd==nil || crowd.phases==0 {state.phase=0;continue}
        time:=lib.player_time(&work.contents[row.content-1].lib,state.fader.current)
        phase:=crowd_phase((time-crowd.time)/crowd.step,crowd.phases,i32(state.phase)-1)
        state.phase=u32(phase+1)
        if state.lod.skip {continue}
        lead:=&slots[crowd.first+phase]
        if lead^==0 {
            lead^=i32(i+1)
            row.phased,row.time=true,crowd.time+f32(phase)*crowd.step
        } else {row.lead=lead^}
    }
}

// The phase nearest a place, in phases from the first; held, the one a rig had, while it is near.
@(private)
crowd_phase :: proc "contextless" (place:f32,phases,held:i32) -> i32 {
    count:=f32(phases)
    place:=place+count if place<0 else place
    if held>=0 && held<phases {
        away:=abs(place-f32(held))
        if min(away,count-away)<=CROWD_HOLD {return held}
    }
    return clamp(i32(place+.5),0,phases)%phases
}

// The identity of the pose a row sampled in this tick: rigs of one identity show equal poses.
@(private)
crowd_posed :: proc "contextless" (playback:^Playback,row:^Pose_Row) -> u64 {
    lead:=&playback.work.rows[row.lead-1] if row.lead!=0 else row
    return u64(u32(playback.frame))<<32|u64(core.entity_index(playback.states[lead.state].entity)+1)
}
