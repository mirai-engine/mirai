package anim

import "base:runtime"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import "mirai:host"
import lib "mirai:std/anim"
import "mirai:std/base"
import mm "mirai:std/math"

@(private)
program_test_content :: proc(t:^testing.T,content:^host.Content_Animation) -> Playing {
    state:=layer_fixture(t,content)
    content.roots=make([]asset.Animation_Root,3)
    for i in ([2]int{0,2}) {base.text_set(content.roots[i].bone[:],"hip");content.roots[i].translation=true}
    content.lib.tracks[5]={target=base.name_hash("pulse"),property=.Float,first=8,count=1}
    content.lib.keys[8]={value={6,0,0,0}}
    content.lib.track_count,content.lib.key_count=6,9
    content.lib.clips[2].track_count,content.lib.clips[5].track_count=2,2
    content.lib.markers=make([]lib.Marker,2);content.lib.marker_count=2
    content.lib.markers[0]={time=.25,id=0};content.lib.markers[1]={time=.125,id=0}
    content.lib.clips[0].first_marker,content.lib.clips[0].marker_count=0,1
    content.lib.clips[2].first_marker,content.lib.clips[2].marker_count=1,1
    content.lib.clips[3]=content.lib.clips[0];content.lib.clips[3].loop=.Loop
    content.lib.clips[5]=content.lib.clips[2];content.lib.clips[5].loop=.Loop
    content.markers=make([]host.Content_Marker,1);content.markers[0].name=base.name_hash("step")
    return state
}

@(private)
program_test_content_free :: proc(content:^host.Content_Animation) {lib.library_destroy(&content.lib);delete(content.roots);delete(content.markers)}

@(private)
program_test_sync_markers :: proc(content:^host.Content_Animation) {
    delete(content.lib.markers);content.lib.markers=make([]lib.Marker,4);content.lib.marker_count=4
    markers:=[4]lib.Marker{{time=.2,id=0},{time=1.2,id=1},{time=.1,id=0},{time=.4,id=1}};copy(content.lib.markers,markers[:])
    for index in ([2]int{0,3}) {content.lib.clips[index].first_marker,content.lib.clips[index].marker_count=0,2}
    for index in ([2]int{2,5}) {content.lib.clips[index].first_marker,content.lib.clips[index].marker_count=2,2}
    delete(content.markers);content.markers=make([]host.Content_Marker,2);content.markers[0].name,content.markers[1].name=base.name_hash("step"),base.name_hash("lift")
}

// The program of one group of clips, as the search of the locomotion of a .character leaves it.
@(private)
program_test_output :: proc(leaves:..Program_Leaf) -> Program_Output {
    output:=Program_Output{count=1}
    output.count=u8(len(leaves))
    for leaf,i in leaves {output.leaves[i]=leaf}
    return output
}
@(private)
program_test_leaf :: proc(clip:string,key:u32,weight:f32=1,loop:=false) -> Program_Leaf {
    return {clip=base.name_hash(clip),key=key,weight=weight,speed=1,loop=loop}
}

@(test)
a_program_blends_its_clips_with_curves_and_root_motion_under_the_layers_without_allocations :: proc(t:^testing.T) {
    problems:core.Problems
    content:host.Content_Animation;defer program_test_content_free(&content)
    playback:Playback;defer playback_free(&playback)
    append(&playback.states,program_test_content(t,&content));state:=&playback.states[0]
    resize(&playback.rows,2);playback.rows[1]=1
    testing.expect(t,tracks_bind(&playback,state,&content))
    events:Animation_Events;defer delete(events.items)
    built:=program_test_output(program_test_leaf("walk",0,.75),program_test_leaf("run",256,.25));output:=&built
    animation:=ANIMATION_DEFAULT;animation.loop=false;animation.root_motion=.Extract
    playback.frame,state.seen=1,1;state.program.ready=true
    // The wave plays over the branch of the hip at half its weight.
    testing.expect(t,test_layer(state,1,"wave",over="hip",weight=.5,loop=false))
    pose :: proc(playback:^Playback,state:^Playing,content:^host.Content_Animation,animation:Animation,output:^Program_Output,events:^Animation_Events,dt:f32,problems:^core.Problems) -> bool {
        if !curves_prepare(state,content) || !program_players(state,output,content,animation,events,playback,dt,-1,problems) || !program_pose(playback,state,content,animation,output) {return false}
        layers_advance(playback,state,content,animation,events,0,problems)
        pose_layers(playback,state,content,animation,playing_pose(state,.Local))
        return true
    }
    if !testing.expect(t,pose(&playback,state,&content,animation,output,&events,.5,&problems)) {return}
    testing.expect(t,abs(playing_pose(state,.Local)[1].position.x-.875)<1e-5)
    testing.expect(t,abs(playing_pose(state,.Local)[3].position.z-.375)<1e-5 && playing_pose(state,.Local)[3].position.y==0)
    testing.expect_value(t,playing_pose(state,.Local)[2].position,mm.Vec3{0,.5,0})
    testing.expect(t,abs(animation_curve(core.ref(&playback),state.entity,"pulse",default_value=5)-5.25)<1e-5)
    delta,present:=animation_root_delta(core.ref(&playback),state.entity)
    testing.expect(t,present && abs(delta.translation.x-.875)<1e-5)
    testing.expect(t,len(events.items)==1 && events.items[0].clip==base.name_hash("walk") && events.items[0].weight==.75,"the clip with the most weight emits, with its share")
    for event in events.items {testing.expect(t,event.entity==state.entity && event.kind==.Marker && event.name==base.name_hash("step") && event.action==0)}
    transforms:core.Table(core.Transform);defer core.table_destroy(&transforms)
    constraints:Modifier_Runtime;defer modifier_runtime_free(&constraints)
    state.program.root.in_place=true
    if bone,reference,pinned:=animation_root_reference(state,state.program.root,playing_pose(state,.Local),(^core.Table(core.Transform))(nil));pinned {playing_pose(state,.Local)[bone]=reference}
    testing.expect_value(t,playing_pose(state,.Local)[1].position,mm.Vec3{})
    copy(playing_pose(state,.Local),state.rest[:]);state.program.root.in_place=false
    resize(&state.stack.inertia.poses,len(playing_pose(state,.Local))*4);copy(state.stack.inertia.poses[:len(playing_pose(state,.Local))],playing_pose(state,.Local))
    before:=state.program.players[0].player.time
    copied:Playback;playback_copy(&copied,&playback);defer playback_free(&copied)
    copied.states[0].stack.inertia.poses[1].position.x=17
    copied.states[0].program.players[0].player.time=17
    testing.expect(t,state.stack.inertia.poses[1].position.x==0 && raw_data(copied.states[0].stack.inertia.poses)!=raw_data(state.stack.inertia.poses))
    testing.expect(t,state.program.players[0].player.time==before && copied.states[0].program.players[0].player.time==17)
    saved:=context;context.allocator=runtime.nil_allocator();context.temp_allocator=runtime.nil_allocator()
    steady:=true
    for _ in 0..<100 {
        clear(&events.items)
        copy(playing_pose(state,.Local),state.rest[:])
        steady &&=pose(&playback,state,&content,animation,output,&events,0,&problems)
    }
    context=saved
    testing.expect(t,steady && state.program.players[0].player.time==before)
    testing.expect(t,abs(playing_pose(state,.Local)[1].position.x-.875)<1e-5 && problems.count==0)
}

@(test)
the_clips_of_a_space_share_their_phase_and_only_the_leader_emits :: proc(t:^testing.T) {
    content:host.Content_Animation;defer program_test_content_free(&content)
    state:=program_test_content(t,&content);defer playing_free(&state)
    playback:Playback;defer playback_free(&playback)
    events:Animation_Events;defer delete(events.items)
    output:=program_test_output(program_test_leaf("walk",0,.75,true),program_test_leaf("run",256,.25,true));output.space=true
    animation:=ANIMATION_DEFAULT;animation.root_motion=.Extract
    // The walk lasts 2 s and the run 1: at their weights a cycle lasts 1.75 s.
    moved:=f32(.75*(1./1.75)+.25*4*(.5/1.75))
    for step in 0..<5 {
        clear(&events.items)
        testing.expect(t,program_players(&state,&output,&content,animation,&events,&playback,.5,-1,nil))
        walk:=state.program.players[output.leaves[0].player].player
        run:=state.program.players[output.leaves[1].player].player
        testing.expect(t,abs(lib.player_time(&content.lib,walk)/2-lib.player_time(&content.lib,run))<1e-5)
        testing.expectf(t,abs(state.motion.translation.x-moved)<1e-4,"%v",state.motion.translation.x)
        if step==0 {testing.expect(t,len(events.items)==1 && events.items[0].clip==base.name_hash("walk"))}
    }
    // Even halves in the order the space gives them: one of them still tells its steps.
    output=program_test_output(program_test_leaf("run",256,.5,true),program_test_leaf("walk",0,.5,true));output.space=true
    clear(&events.items)
    for _ in 0..<8 {testing.expect(t,program_players(&state,&output,&content,animation,&events,&playback,.25,-1,nil))}
    testing.expectf(t,len(events.items)>0,"halves tell no step")
}

@(test)
a_space_keeps_its_phase_as_clips_enter_leave_and_lead_without_allocations :: proc(t:^testing.T) {
    problems:core.Problems
    content:host.Content_Animation;defer program_test_content_free(&content)
    state:=program_test_content(t,&content);defer playing_free(&state)
    program_test_sync_markers(&content) // apart in the cycle: its share of it places a clip, not its markers
    playback:Playback;defer playback_free(&playback)
    events:Animation_Events;defer delete(events.items)
    testing.expect(t,tracks_bind(&playback,&state,&content) && curves_prepare(&state,&content))
    walk,run:=program_test_leaf("walk",0,1,true),program_test_leaf("run",256,1,true)
    output:=program_test_output(walk);output.space=true
    animation:=ANIMATION_DEFAULT;animation.root_motion=.Extract
    testing.expect(t,program_players(&state,&output,&content,animation,&events,&playback,.7,-1,&problems))
    saved:=context;context.allocator=runtime.nil_allocator();context.temp_allocator=runtime.nil_allocator()
    Step :: struct {walk,run,dt,share:f32}
    good:=true
    for step in ([?]Step{{0,1,0,.35},{.1,.9,0,.35},{.9,.1,.1,.35+.1/1.9},{0,1,.5,.35+.1/1.9+.5},{.75,.25,0,.35+.1/1.9+.5}}) {
        clear(&events.items)
        output.count=0
        for leaf,i in ([2]Program_Leaf{walk,run}) {
            weight:=step.walk if i==0 else step.run
            if weight<=0 {continue}
            output.leaves[output.count]=leaf;output.leaves[output.count].weight=weight;output.count+=1
        }
        good&&=program_players(&state,&output,&content,animation,&events,&playback,step.dt,-1,&problems) && program_pose(&playback,&state,&content,animation,&output)
        for leaf in output.leaves[:output.count] {
            player:=state.program.players[leaf.player].player
            good&&=abs(lib.player_time(&content.lib,player)/lib.clip_duration(&content.lib,player.clip)-step.share)<1e-4
        }
        good&&=step.dt>0 || state.motion.translation.x==0 && len(events.items)==0
    }
    context=saved
    testing.expect(t,good && problems.count==0)
}

@(test)
program_players_start_without_allocating_replay_once_clips_and_reset :: proc(t:^testing.T) {
    content:host.Content_Animation;defer program_test_content_free(&content)
    state:=program_test_content(t,&content);defer playing_free(&state)
    playback:Playback;defer playback_free(&playback)
    events:Animation_Events;defer delete(events.items)
    built:=program_test_output(program_test_leaf("walk",0));output:=&built
    animation:=ANIMATION_DEFAULT;animation.loop=false
    testing.expect(t,state.program.player_count==0 && state.stack==nil)
    saved:=context;context.allocator=runtime.nil_allocator();context.temp_allocator=runtime.nil_allocator()
    started:=program_players(&state,output,&content,animation,&events,&playback,0,-1,nil)
    context=saved
    testing.expect(t,started && state.program.player_count==1 && state.program.frame==1)
    if !testing.expect(t,program_players(&state,output,&content,animation,&events,&playback,2,-1,nil)) {return}
    testing.expect(t,state.program.player_count==1 && state.ended && state.time==2)
    animation.playing=false
    testing.expect(t,program_players(&state,output,&content,animation,&events,&playback,.1,-1,nil))
    testing.expect(t,!state.was_playing && state.ended && state.time==2)
    animation.playing=true
    testing.expect(t,program_players(&state,output,&content,animation,&events,&playback,.5,-1,nil))
    testing.expect(t,state.was_playing && !state.ended && abs(state.time-.5)<1e-5)
    assets:host.Assets
    app:=host.App{assets=&assets,allocator=context.allocator}
    animation.asset={5,6}
    _,programmed,valid:=program_resolve(&state,animation,&app,nil,0)
    testing.expect(t,valid && !programmed && state.program.player_count==0 && !state.program.ready)
}

@(test)
a_layer_over_a_program_keeps_its_scalar_curves :: proc(t:^testing.T) {
    content:host.Content_Animation; defer program_test_content_free(&content)
    playback:Playback; defer playback_free(&playback)
    append(&playback.states, program_test_content(t,&content)); state:=&playback.states[0]
    resize(&playback.rows,2); playback.rows[1]=1; playback.frame,state.seen=1,1
    testing.expect(t,tracks_bind(&playback,state,&content))
    content.lib.clips[1].first_track,content.lib.clips[1].track_count=2,4
    content.lib.clips[4]=content.lib.clips[1]; content.lib.clips[4].loop=.Loop
    built:=program_test_output(program_test_leaf("walk",0));output:=&built
    animation:=ANIMATION_DEFAULT; animation.loop=false
    testing.expect(t,test_layer(state,1,"wave",loop=false))
    events:Animation_Events; defer delete(events.items)
    testing.expect(t,curves_prepare(state,&content) && program_players(state,output,&content,animation,&events,&playback,0,-1,nil))
    testing.expect(t,program_pose(&playback,state,&content,animation,output))
    layers_advance(&playback,state,&content,animation,&events,0,nil)
    pose_layers(&playback,state,&content,animation,playing_pose(state,.Local))
    sample_layer_curves(state,&content,animation)
    got:=animation_curve(core.ref(&playback),state.entity,"pulse",default_value=2)
    testing.expect_value(t,playing_pose(state,.Local)[2].position.y,f32(1))
    testing.expect_value(t,got,f32(6))
}

@(test)
a_program_whose_clips_differ_in_root_channels_is_refused_before_clocks_or_events :: proc(t:^testing.T) {
    content:host.Content_Animation; defer program_test_content_free(&content)
    state:=program_test_content(t,&content); defer playing_free(&state)
    playback:Playback; defer playback_free(&playback)
    events:Animation_Events; defer delete(events.items)
    content.roots[2].translation=false; content.roots[2].rotation=true
    built:=program_test_output(program_test_leaf("walk",0,.75),program_test_leaf("run",256,.25));output:=&built
    animation:=ANIMATION_DEFAULT; animation.loop=false; animation.root_motion=.In_Place
    testing.expect(t,!program_players(&state,output,&content,animation,&events,&playback,.5,-1,nil))
    testing.expect_value(t,state.program.error,Program_Error.Incompatible_Root)
    testing.expect(t,state.program.frame==0 && len(events.items)==0 && state.motion.translation=={})
}

@(test)
clips_of_a_space_share_a_phase_when_the_markers_they_name_are_at_the_same_point :: proc(t:^testing.T) {
    content:host.Content_Animation;defer program_test_content_free(&content)
    state:=program_test_content(t,&content);defer playing_free(&state)
    program_test_sync_markers(&content)
    walk,run:=lib.clip_find(&content.lib,base.name_hash("walk")),lib.clip_find(&content.lib,base.name_hash("run"))
    markers:=lib.clip_markers(&content.lib,run)
    if !testing.expect(t,len(markers)>=2) {return}
    long_walk,long_run:=lib.clip_duration(&content.lib,walk),lib.clip_duration(&content.lib,run)
    for &marker,i in markers {marker.time=lib.clip_markers(&content.lib,walk)[i].time/long_walk*long_run}
    testing.expect(t,space_phase_apart(&content,walk,run)<1e-4)
    for &marker in markers {marker.time+=long_run*.4;if marker.time>long_run {marker.time-=long_run}}
    apart:=space_phase_apart(&content,walk,run)
    testing.expectf(t,abs(apart-.4)<1e-3 && apart>SPACE_PHASE_APART,"%v",apart)
}

@(test)
of_two_clips_that_cross_fade_only_the_one_coming_in_emits :: proc(t:^testing.T) {
    content:host.Content_Animation;defer program_test_content_free(&content)
    state:=program_test_content(t,&content);defer playing_free(&state)
    program_test_sync_markers(&content)
    playback:Playback;defer playback_free(&playback)
    events:Animation_Events;defer delete(events.items)
    // Both cross a marker in the tick the fade begins.
    lib.clip_markers(&content.lib,lib.clip_find(&content.lib,base.name_hash("walk")))[0].time=.03
    lib.clip_markers(&content.lib,lib.clip_find(&content.lib,base.name_hash("run")))[0].time=.01
    animation:=ANIMATION_DEFAULT
    animation.fade=.2
    base.text_set(animation.clip[:],"walk")
    advance(&playback,&state,&content,animation,&events,.02,nil)
    clear(&events.items)
    animation.clip={};base.text_set(animation.clip[:],"run")
    state.clip_serial=7
    advance(&playback,&state,&content,animation,&events,.02,nil)
    marked:=0
    for event in events.items {
        if event.kind!=.Marker {continue}
        marked+=1
        testing.expectf(t,event.clip==base.name_hash("run") && event.serial==7 && event.weight>0 && event.weight<.5,"%v",event)
    }
    testing.expect_value(t,marked,1)
}

@(test)
retiring_generated_geometry_does_not_change_a_clip_asset_kind_check :: proc(t:^testing.T) {
    assets:=new(host.Assets)
    defer free(assets)
    app:=host.App{assets=assets}
    playing:Playing
    description:=ANIMATION_DEFAULT
    description.asset={7,8}
    program_resolve(&playing,description,&app,nil,0)
    checked:=playing.program.checked
    assets.revision+=41
    program_resolve(&playing,description,&app,nil,0)
    testing.expect_value(t,playing.program.checked,checked)
    assets.registry.revision+=1
    program_resolve(&playing,description,&app,nil,0)
    testing.expect(t,playing.program.checked!=checked)
}
