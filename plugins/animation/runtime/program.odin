package anim

import cmath "core:math"
import "core:mem"
import "core:math/linalg"
import aa "mirai:asset"
import "mirai:core"
import "mirai:host"
import "mirai:std/base"
import lib "mirai:std/anim"
import mm "mirai:std/math"

// The program of an Animation whose asset is a .character with locomotion: the clips the search
// picked or a chooser row names, or those of a space together in one phase, entered through an inertial
// transition. The layers of the set go over the pose it gives.
PROGRAM_LEAVES :: SPACE_LEAVES
PROGRAM_PLAYERS :: PROGRAM_LEAVES*2
// travel: m/s its space places it at, 0 for one that stands or is placed by no speed.
Program_Leaf :: struct {clip:u64,key:u32,weight,speed,travel:f32,loop:bool,player:u8,start:f32}
// space: its leaves are at the same share of their clips, over the mean of their durations by how far
// each travels, so that the pose travels at the speed its space is asked; by weight when none does.
Program_Output :: struct {leaves:[PROGRAM_LEAVES]Program_Leaf,count:u8,space,mirror:bool}
Program_Player :: struct {key:u32,player:lib.Player,seen:u64,from,to:f32,active_last:bool}
// Pending: a source still loads (host.content_animation_pending); nothing plays until it is ready.
// Retarget: a source cannot be retargeted onto the rig (Source_Plan.fault says why).
Program_Error :: enum u8 {None,Invalid_Asset,Invalid_Parameter,Missing_Clip,Incompatible_Root,Out_Of_Memory,Capacity,Pending,Retarget}
Program_Playing :: struct {
    error:Program_Error,
    asset:base.Asset_Id,
    library:base.Asset_Id,        // the .anim the program plays
    revision:u64,
    checked:u64 `mirai:"transient"`, // revision of the registry its kind was looked up in + 1
    kind:aa.Fourcc,  // of its asset
    matched:bool,    // its asset is a .character with locomotion
    players:[PROGRAM_PLAYERS]Program_Player,
    player_count:int,
    leader:u32,
    frame:u64,
    root:Root_Motion,
    has_root,ready:bool,
    current_phase:lib.Sync_Phase,
    output:Program_Output,
    transition:f32, // negative: cut
    epoch:u16,
    match:Match_Playing,
}

// The program an Animation plays this tick, when its asset is a .character with locomotion.
// problems: where what its locomotion cannot do is reported.
@(private)
program_resolve :: proc(state:^Playing,animation:Animation,app:^host.App,characters:^Character_Assets,dt:f32,events:^Animation_Events=nil,playback:^Playback=nil,prepared:^host.Content_Animation=nil,problems:^core.Problems=nil,goals:[]Match_Goal={},facing:=mm.FORWARD) -> (output:^Program_Output,programmed,ok:bool) {
    if app.assets==nil {return nil,false,false}
    runtime:=&state.program
    runtime.error=.None
    defer {if programmed && !ok && runtime.error==.None {runtime.error=.Invalid_Asset}}
    // Only a registry change can change the kind of the referenced file.
    registry:=app.assets.registry.revision+1
    kind:=runtime.kind
    if runtime.asset!=animation.asset || runtime.checked!=registry {
        record,found:=aa.registry_find(&app.assets.registry,animation.asset)
        kind=record.kind if found else aa.Fourcc(0)
        runtime.kind,runtime.checked=kind,registry
    }
    content:^Character_Content
    if kind==CHARACTER_KIND {content=character_content(characters,app.assets,app.allocator,animation.asset);if content==nil {runtime.error=.Invalid_Asset;return nil,true,false}}
    goal:=Match_Goal{mode=runtime.match.mode}
    has_goal:=len(goals)>0
    if has_goal {goal=goals[len(goals)-1]}
    index:=-1
    chosen:Chooser_Row
    if !has_goal {goal.velocity=runtime.match.body}
    yaw:=runtime.match.yaw
    query:=chooser_query(goal,facing,dt,runtime.match.chooser_query,&yaw)
    if content!=nil && len(content.set.chooser)>0 {
        params:=state.stack.parameters[:] if state.stack!=nil else nil
        // The axes of a space keep what set gave them while another row plays.
        for &ready in content.spaces {for name in ready.axis_names {stack_parameter(params,name.hash)}}
        index,chosen,_=chooser_select(content.set.chooser,query,params,filter_names=content.filter_names)
    }
    direct:=chosen.target!=.Database
    if content==nil || !direct && len(content.set.match.clips)==0 {
        if runtime.matched || runtime.player_count>0 {runtime^={}}
        runtime.match.chooser_query,runtime.match.yaw,runtime.match.chooser_row=query,yaw,-1
        if content!=nil {runtime.revision=content.revision}
        runtime.kind,runtime.asset,runtime.checked=kind,animation.asset,registry
        return nil,false,true
    }
    programmed=true
    runtime.matched=true
    if animation.library!={} {
        record,found:=aa.registry_find(&app.assets.registry,animation.library)
        if !found || record.kind!=aa.KIND_ANIMATION {runtime.error=.Invalid_Asset;return nil,true,false}
    }
    output=&runtime.output
    source:=character_primary(content.set,animation.library)
    if chosen.library!={} {source=chosen.library}
    revision:=content.revision
    m:=&runtime.match
    previous:=m.chooser_row
    same_set:=runtime.ready && runtime.asset==animation.asset && runtime.revision==revision
    was_direct:=same_set && previous>=0 && int(previous)<len(content.set.chooser) &&
        content.set.chooser[previous].target!=.Database
    swapped:=same_set && runtime.library!=source
    reset:=!same_set || swapped
    if reset || !direct && was_direct {
        m^=match_swapped(m^) if same_set else MATCH_PLAYING_DEFAULT
    }
    m.chooser_row,m.chooser_query,m.yaw=i32(index),query,yaw
    library:=prepared if prepared!=nil else host.content_animation(app,source)
    if library==nil {runtime.error=.Invalid_Asset;return nil,true,false}
    fade:=chosen.fade if index>=0 && chosen.fade>=0 else content.set.match.info.blend
    noted:=playback_searched(playback,state)
    if direct {
        if noted!=nil {noted^={}}
        clip:=source_clip_name(library.id,source,base.name_hash(base.text_get(chosen.clip[:]))) if chosen.target==.Clip else 0
        space:=base.name_hash(base.text_get(chosen.space[:])) if chosen.target==.Space else 0
        runtime.transition=0
        start:=f32(0)
        entered:=reset || !was_direct || m.space!=space || space==0 && m.clip!=clip
        if entered {
            runtime.epoch+=1
            runtime.transition=fade if m.clip!=0 && fade>0 else -1
        } else if m.loop!=chosen.loop {start=state.time}
        m.clip,m.space,m.mode,m.range,m.loop=clip,space,goal.mode,-1,chosen.loop
        m.rate,m.speed,m.cost,m.phase=chosen.speed,0,0,.Matching
        if has_goal {m.reference,m.body=goal.reference,{goal.velocity.x,0,goal.velocity.z}}
        m.travel,m.lag,m.lag_velocity={},{},{}
        if space!=0 {
            if entered && !space_enter(state,content,library,source,chosen,problems) {runtime.error=.Missing_Clip;return nil,true,false}
            ok=space_output(state,output,content,library.id,source,chosen,dt,entered)
        } else {
            output^={count=1}
            output.leaves[0]={clip=clip,weight=1,speed=chosen.speed,loop=chosen.loop,start=start}
            ok=true
        }
    } else {
        // The joined library also contains the old source's clips. A failed search
        // must fall back to a clip from the selected source.
        if was_direct || swapped && len(content.set.chooser)>0 {m.clip=0}
        m.space=0
        if chosen.search!=0 {goal.mode,has_goal=u16(chosen.search),true}
        ok=match_output(state,output,content,library,source,dt,facing,app.assets,app.allocator,
            problems,noted,goal,has_goal,fade)
        if was_direct || swapped {runtime.transition=fade if fade>0 else -1}
    }
    if reset {
        runtime.players,runtime.player_count={},0
        runtime.epoch=0
        // A swapped library enters its clip through the capture match_output asked for.
        if !swapped {runtime.transition=-1}
    }
    if !ok {return nil,true,false}
    for &leaf in output.leaves[:output.count] {leaf.key+=u32(runtime.epoch)<<16}
    runtime.asset,runtime.revision,runtime.library=animation.asset,revision,source
    runtime.ready=ok
    return
}
// The clips of the space a chooser row plays at the place its axes are at, in one phase. An axis of the
// speed measure says how fast its clips travel, and one of the angle where to (ahead without one),
// which the warping of the stride corrects from, as with a clip of matching.
@(private)
space_output :: proc(state:^Playing,output:^Program_Output,content:^Character_Content,id,source:base.Asset_Id,row:Chooser_Row,dt:f32,entered:bool) -> bool {
    m:=&state.program.match
    at:=character_space(content.set,row.space)
    if at<0 || at>=len(content.spaces) {return false}
    info,ready:=content.set.spaces[at],&content.spaces[at]
    space_follow(&m.place,state.stack.parameters[:] if state.stack!=nil else nil,m.chooser_query.measures,info,ready,dt,entered)
    weights:=space_sample(info,ready,m.place) or_return
    output^={space=true}
    speed_axis,angle_axis:=space_axis(ready,.Speed),space_axis(ready,.Angle)
    most:f32
    going:mm.Vec3
    for weight,k in weights.weights[:weights.count] {
        if weight<=0 {continue}
        index:=int(weights.samples[k])
        sample:=content.set.space_samples[ready.first+index]
        clip:=source_clip_name(id,source_effective(sample.animation,source,{}),ready.names[index])
        output.leaves[output.count]={clip=clip,key=u32(index)+1,weight=weight,speed=sample.speed*row.speed,loop=true}
        placed:=[3]f32{sample.position.x,sample.position.y,sample.level}
        if speed_axis>=0 {
            leaf:=&output.leaves[output.count]
            leaf.travel=max(placed[speed_axis],0)
            yaw:=placed[angle_axis] if angle_axis>=0 else 0
            going+=mm.Vec3{-mm.sin_det(yaw),0,-mm.cos_det(yaw)}*(leaf.travel*weight)
        }
        output.count+=1
        if weight>most {most,m.clip=weight,clip}
    }
    m.speed,m.travel=linalg.length(going),linalg.normalize0(going)
    return output.count>0
}
// Shares of a cycle a marker of two clips of a space may be apart: past it, one steps with the left
// foot while the other steps with the right.
SPACE_PHASE_APART :: .25
// Checks the clips of a space as a rig enters it: false for one its library does not have. Clips that
// name a marker (a foot that lands) at another point of the cycle are told, and play.
@(private)
space_enter :: proc(state:^Playing,content:^Character_Content,library:^host.Content_Animation,source:base.Asset_Id,row:Chooser_Row,problems:^core.Problems) -> bool {
    at:=character_space(content.set,row.space)
    if at<0 || at>=len(content.spaces) {return false}
    ready:=&content.spaces[at]
    first:lib.Clip
    for name,i in ready.names {
        sample:=content.set.space_samples[ready.first+i]
        clip:=lib.clip_find(&library.lib,source_clip_name(library.id,source_effective(sample.animation,source,{}),name))
        if clip==0 || int(clip)>library.clip_count {return false}
        if first==0 {
            if len(lib.clip_markers(&library.lib,clip))>0 {first=clip}
            continue
        }
        if clip==first {continue}
        if apart:=space_phase_apart(library,first,clip);apart>SPACE_PHASE_APART {
            a,b,named:=source_clip_label(library,first),source_clip_label(library,clip),row.space
            core.report(problems,state.entity,"animation.space_phase","the space %s mixes %s and %s in one phase, and a marker both have is %.0f%% of the cycle apart, so the feet cross; start both clips at the same point of the step in their source, or take one out of the space",base.text_get(named[:]),base.text_get(a[:]),base.text_get(b[:]),apart*100)
        }
    }
    return true
}
@(private)
space_phase_apart :: proc(library:^host.Content_Animation,a,b:lib.Clip) -> (apart:f32) {
    long_a,long_b:=lib.clip_duration(&library.lib,a),lib.clip_duration(&library.lib,b)
    if !(long_a>0) || !(long_b>0) {return}
    for one in lib.clip_markers(&library.lib,a) {
        if one.duration>0 || int(one.id)>=len(library.markers) {continue}
        // The nearest marker of that name: a clip of two steps has each foot twice.
        nearest:=f32(1)
        for other in lib.clip_markers(&library.lib,b) {
            if other.duration>0 || int(other.id)>=len(library.markers) || library.markers[other.id].name!=library.markers[one.id].name {continue}
            away:=abs(one.time/long_a-other.time/long_b)
            nearest=min(nearest,away,1-away)
        }
        if nearest<1 {apart=max(apart,nearest)}
    }
    return
}
// Where a clip of a space is in the cycle: its share of it, whatever its markers. None for a clip
// that plays alone.
@(private)
space_phase :: proc "contextless" (content:^host.Content_Animation,output:^Program_Output,player:lib.Player) -> (phase:lib.Sync_Phase,ok:bool) {
    if !output.space {return}
    phase=lib.sync_phase(&content.lib,player) or_return
    phase.markers=false
    return phase,true
}
@(private)
program_player_find :: proc(runtime:^Program_Playing,key:u32) -> int {
    for player,i in runtime.players[:runtime.player_count] {if player.seen!=0 && player.key==key {return i}}
    if runtime.player_count<PROGRAM_PLAYERS {
        runtime.player_count+=1
        return runtime.player_count-1
    }
    oldest:=-1
    for player,i in runtime.players[:runtime.player_count] {if player.seen!=runtime.frame && (oldest<0 || player.seen<runtime.players[oldest].seen) {oldest=i}}
    if oldest>=0 {return oldest}
    return -1
}

program_players :: proc(state:^Playing,output:^Program_Output,content:^host.Content_Animation,animation:Animation,events:^Animation_Events,playback:^Playback,dt,sought:f32,problems:^core.Problems) -> bool {
    runtime:=&state.program
    runtime.error=.None
    if output.count==0 || output.count>PROGRAM_LEAVES {runtime.error=.Capacity;return false}
    leaves:=output.leaves[:output.count]
    root:Root_Motion
    has_root:=false
    leader,representative:=0,-1
    handles:[PROGRAM_LEAVES]lib.Clip
    for leaf,i in leaves {
        index:=int(lib.clip_find(&content.lib,leaf.clip))-1
        if index<0 || index>=content.clip_count {runtime.error=.Missing_Clip;return false}
        if !finite(leaf.speed*animation.speed) {runtime.error=.Invalid_Parameter;return false}
        handles[i]=lib.Clip(index+1+(content.clip_count if leaf.loop else 0))
        if leaf.weight>leaves[leader].weight || leaf.weight==leaves[leader].weight && leaf.key<leaves[leader].key {leader=i}
        if leaf.weight<=0 || animation.root_motion==.None || index>=len(content.roots) {continue}
        meta:=content.roots[index]
        if !meta.translation && !meta.rotation {continue}
        if has_root && (root.bone!=bone_ref_hash({meta.bone}) || root.translation!=meta.translation || root.rotation!=meta.rotation) {runtime.error=.Incompatible_Root;return false}
        root={bone=bone_ref_hash({meta.bone}),translation=meta.translation,rotation=meta.rotation,in_place=animation.root_motion==.In_Place}
        has_root=true
        if representative<0 || leaf.weight>leaves[representative].weight {representative=i}
    }
    if representative<0 {representative=leader}
    rising:=animation.playing && !state.was_playing
    previous:lib.Player
    for slot in runtime.players[:runtime.player_count] {
        if slot.seen!=0 && slot.key==runtime.leader && slot.key>>16==leaves[0].key>>16 {previous=slot.player;break}
    }
    if rising && previous.done {lib.player_restart(&content.lib,&previous)}
    phase,valid:=space_phase(content,output,previous)

    runtime.frame+=1
    runtime.root=root
    runtime.has_root=has_root
    for leaf in leaves {
        for &slot in runtime.players[:runtime.player_count] {
            if slot.seen!=0 && slot.key==leaf.key {
                slot.active_last=slot.seen==runtime.frame-1
                slot.seen=runtime.frame
                break
            }
        }
    }
    duration,total,far,travelled:f32
    for &leaf,i in leaves {
        at:=program_player_find(runtime,leaf.key)
        if at<0 {runtime.error=.Capacity;return false}
        slot:=&runtime.players[at]
        if slot.seen==0 || slot.key!=leaf.key || slot.player.clip!=handles[i] || !slot.active_last {
            player:=lib.player_make(handles[i],leaf.speed*animation.speed)
            lib.player_restart(&content.lib,&player)
            if valid {
                lib.player_synchronize(&content.lib,&player,phase)
                player.done=previous.done && !leaf.loop
            } else if leaf.start>0 {player.time=leaf.start}
            slot^={key=leaf.key,player=player,active_last=true}
        }
        slot.player.speed,slot.player.weight=leaf.speed*animation.speed,1
        if rising && slot.player.done {lib.player_restart(&content.lib,&slot.player)}
        if sought>=0 {slot.player.time=sought;slot.player.done,slot.player.fresh=false,false}
        slot.seen=runtime.frame
        leaf.player=u8(at)
        if output.space {
            cycle:=lib.clip_duration(&content.lib,handles[i])/max(abs(leaf.speed),1e-6)
            duration+=cycle*leaf.weight
            total+=leaf.weight
            far+=cycle*leaf.weight*leaf.travel
            travelled+=leaf.weight*leaf.travel
        }
    }
    if travelled>0 {duration=far/travelled} else if total>0 {duration/=total}
    lead:=&runtime.players[leaves[leader].player]
    scale:=f32(1)
    if duration>0 {
        scale=lib.clip_duration(&content.lib,lead.player.clip)/(duration*max(abs(leaves[leader].speed),1e-6))
    }
    state.motion=ROOT_DELTA_DEFAULT
    state.root_enabled=has_root
    root_bone:=bone_target(state,root.bone) if has_root else 0
    phase,valid=space_phase(content,output,lead.player)
    for step in 0..<len(leaves) {
        i:=leader if step==0 else step-1 if step<=leader else step
        leaf:=leaves[i]
        slot:=&runtime.players[leaf.player]
        player:=&slot.player
        follows:=i!=leader && valid
        if follows {lib.player_synchronize(&content.lib,player,phase)}
        from:=player.time
        to:=from
        was_done:=player.done
        batch:[EVENT_BATCH]lib.Event
        written,dropped:int
        if follows {
            next,found:=space_phase(content,output,lead.player)
            if found {lib.player_synchronize(&content.lib,player,next)}
            to=player.time
            lead_duration:=lib.clip_duration(&content.lib,lead.player.clip)
            if animation.playing && lib.clip_data(&content.lib,lead.player.clip).loop==.Loop && leaf.loop && lead_duration>0 {
                to+=(cmath.floor(lead.to/lead_duration)-cmath.floor(lead.from/lead_duration))*lib.clip_duration(&content.lib,player.clip)
            }
            player.done=lead.player.done
        } else if animation.playing {
            advance:=dt*(scale if i==leader else 1)
            to=from+advance*player.speed
            if !finite(to) {runtime.error=.Invalid_Parameter;return false}
            written,dropped=lib.player_advance(&content.lib,player,advance,batch[:])
        }
        share:=leaf.weight*mm.saturate(animation.weight)
        if i==leader {emit_events(playback,events,state.entity,content,batch[:written],dropped,problems,share,leaf.key,0,animation)}
        slot.from,slot.to=from,to
        if has_root && animation.playing && sought<0 && !was_done {
            moved,turned:=lib.clip_root_motion(&content.lib,player.clip,root_bone,from,to)
            moved,turned=root_motion_to_rig(state,root_bone,moved,turned)
            if root.translation {state.motion.translation+=moved*share}
            if root.rotation {state.motion.rotation*=mm.quat_slerp(1,turned,share)}
        }
    }
    runtime.leader=lead.key
    current:=runtime.players[leaves[representative].player].player
    state.time=lib.player_time(&content.lib,current)
    state.duration=lib.clip_duration(&content.lib,current.clip)
    state.ended=current.done
    state.clip=int(current.clip-1)%content.clip_count
    state.fader.current=current
    runtime.current_phase,_=lib.sync_phase(&content.lib,current)
    if output.mirror {state.motion=root_delta_mirror(state.mirror_plane,state.motion)}
    state.was_playing=animation.playing
    return true
}

@(private)
program_pose :: proc(playback:^Playback,state:^Playing,content:^host.Content_Animation,animation:Animation,output:^Program_Output,worker:=0) -> bool {
    runtime:=&state.program
    scratch,bones,shared,ready:=pose_room(playback,state,worker)
    if !ready {runtime.error=.Out_Of_Memory;return false}
    share:=mm.saturate(animation.weight)*suppression_share(state,.Locomotion)
    for &curve in state.curves {curve.value,curve.weight={},0}
    for leaf in output.leaves[:output.count] {
        player:=runtime.players[leaf.player].player
        lib.bones_blend(bones,shared.bones[:],&content.lib,player,leaf.weight)
        curves_accumulate(state.curves[:],&content.lib,player,leaf.weight*share)
    }
    tracks_twins(shared,bones)
    pose:=scratch.pose[:len(state.bindings)]
    rest:=playing_topology(state).rest
    for reference,b in rest {pose[b],_,_=lib.bone_transform(bones[b],reference)}
    if output.mirror && !playing_mirror(state,pose,scratch.pose[len(pose):]) {runtime.error=.Invalid_Parameter;return false}
    for value,b in pose {
        if state.bindings[b].target!=0 {playing_pose(state,.Local)[b]=mm.transform_interpolate(rest[b],value,share)}
    }
    return true
}

@(private)
program_array_reserve :: proc(array:^[dynamic]$T,count:int) -> bool {
    if cap(array^)>=count {return true}
    if cap(array^)>0 {return reserve(array,count)==nil}
    next,error:=make([dynamic]T,0,count)
    if error!=nil {delete(next);return false}
    array^=next
    return true
}
@(private)
program_array_resize :: proc(array:^[dynamic]$T,count:int) -> bool {
    if !program_array_reserve(array,count) {return false}
    return resize(array,count)==nil
}
// A copy of the rows of an asset, which its view lends, in the memory of allocator.
@(private)
rows_clone :: proc(source:[]$T,allocator:mem.Allocator) -> ([]T,bool) {
    out,error:=make([]T,len(source),allocator);if error!=nil {return nil,false};copy(out,source);return out,true
}
