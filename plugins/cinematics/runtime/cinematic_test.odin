package cinematics

import "core:testing"
import "mirai:asset"
import "mirai:core"
import cam "mirai:engine/camera"
import input "mirai:engine/input"
import render "mirai:engine/render"
import "mirai:host"
import lib "mirai:std/anim"
import "mirai:std/base"
import anim "plugins:animation/runtime"

@(private)
@(test_world)
Cinematic_World :: struct {
    using world:Test_World,
    transforms:core.Table(core.Transform),
    parents:core.Table(core.Parent),
    names:core.Table(core.Name),
    cameras:core.Table(render.Camera),
    meshes:core.Table(render.Mesh_Renderer),
    targets:core.Table(anim.Animation_Target),
    animations:core.Table(anim.Animation),
    progress:core.Table(anim.Animation_Progress),
    attachments:core.Table(anim.Bone_Attachment),
    sources:core.Table(anim.Pose_Source),
    cinematics:core.Table(Cinematic),
    cinematic_states:core.Table(Cinematic_State),
    activations:core.Table(cam.Camera_Activation),
    follows:core.Table(cam.Camera_Follow),
    seats:core.Table(input.Seat),
    seat_runtime:input.Seat_States,
    moves:core.Table(input.Move_Input),
    network:core.Network,
    mounts:core.Table(input.Mount),
    carried:core.Table(core.Carried),
    remotes:core.Table(core.Remote),
    hierarchy:core.Hierarchy,
    playback:anim.Playback,
    fields:anim.Field_Playback,
    requests:anim.Animation_Requests,
    events:anim.Animation_Events,
    modifier_runtime:anim.Modifier_Runtime,
    actions:anim.Action_Runtime,
    motion:anim.Motion_Runtime,
    played:core.Table(anim.Animation_Played),
    shown:cam.Cameras,
    seat_state:input.Seats,
    camera_requests:cam.Camera_Requests,
    seat_requests:input.Seat_Requests,
}

// The clip "intro" and what it moves: it dollies the camera "wide" from 0 to 8 on x in a second and
// narrows the lens of "close"; its markers cut to wide at 0, wave the actor "hero" from .25 to .5,
// blend into close from .5 over half a second and cut to "gone" at .75.
@(private="file")
Cinematic_Fixture :: struct {
    using w:Cinematic_World,
    problems:core.Problems,
    assets:host.Assets,
    app:host.App,
    characters:anim.Character_Assets,
    skeletons:anim.Skeleton_Assets,
    content_sources:anim.Source_Assets,
    poses:anim.Rig_Poses,
    timeline,seat,wide,close,hero,gone:core.Entity,
}

@(private="file")
fixture_init :: proc(t:^testing.T,f:^Cinematic_Fixture) -> bool {
    f.app={assets=&f.assets,allocator=context.allocator}
    id:=base.Asset_Id{0xc1,0xc2}
    {
        dolly:=[]lib.Keyframe{{time=0,value={0,0,0,0}},{time=1,value={8,0,0,0}}}
        zoom:=[]lib.Keyframe{{time=0,value={1,0,0,0}},{time=1,value={.5,0,0,0}}}
        tracks:=[]lib.Track_Desc{
            {target=base.name_hash("wide"),property=.Position,keys=dolly},
            {target=base.name_hash("close/@field/Camera.fov"),property=.Float,keys=zoom},
        }
        rows:[2]asset.Animation_Track
        base.text_set(rows[0].target[:],"wide");rows[0].property=.Position
        base.text_set(rows[1].target[:],"close/@field/Camera.fov");rows[1].property=.Float
        named:=[]asset.Animation_Marker_Desc{{0,"Shot",0,"wide"},{.25,"Wave",.25,"hero"},{.5,"Shot",.5,"close"},{.75,"Shot",0,"gone"}}
        marks:=make([]lib.Marker,len(named),context.temp_allocator)
        source:=host.Content_Animation{id=id,generation=1,clip_count=1}
        source.markers=make([]host.Content_Marker,len(named),f.app.allocator)
        for marker,i in named {
            marks[i]={time=marker.time,id=u32(i),duration=marker.duration}
            source.markers[i]={name=base.name_hash(marker.name),target=base.name_hash(marker.target)}
            base.text_set(source.markers[i].text[:],marker.name)
        }
        if !testing.expect(t,lib.library_init(&source.lib,{max_clips=2,max_tracks=2,max_keys=4,max_markers=len(named),allocator=f.app.allocator})) {return false}
        clip,_:=lib.clip_add(&source.lib,{name=base.name_hash("intro"),tracks=tracks,markers=marks})
        host.content_animation_loops(&source.lib,1)
        source.names=make([][asset.ANIMATION_NAME_CAPACITY]u8,1,f.app.allocator)
        source.roots=make([]asset.Animation_Root,1,f.app.allocator)
        source.fields,_=host.content_animation_fields({tracks=rows[:]},f.app.allocator)
        content:=host.app_content(&f.app)
        append(&content.animations,source);content.index[id]={kind=.Animation,index=0}
        if !testing.expect(t,clip==1 && len(source.fields)==1) {return false}
    }
    if !test_world_init(t,&f.w) {return false}
    es:=&f.entities
    actor :: proc(f:^Cinematic_Fixture,name:string,position:[3]f32,lens:bool) -> core.Entity {
        e:=core.create(&f.entities)
        transform:=core.TRANSFORM_IDENTITY;transform.position=position
        core.add(&f.transforms,e,transform)
        if lens {
            value:=render.CAMERA_DEFAULT;value.fov,value.near=1,.1
            core.add(&f.cameras,e,value)
        }
        target:anim.Animation_Target;base.text_set(target.path[:],name);target.animation=f.timeline
        core.add(&f.targets,e,target)
        return e
    }
    f.timeline,f.seat=core.create(es),core.create(es)
    core.add(&f.transforms,f.timeline,core.TRANSFORM_IDENTITY)
    f.wide,f.close,f.gone=actor(f,"wide",{0,0,0},true),actor(f,"close",{0,5,0},true),actor(f,"gone",{0,9,0},true)
    f.hero=actor(f,"hero",{1,0,1},false)
    animation:=anim.ANIMATION_DEFAULT;animation.asset,animation.loop,animation.fade=id,false,0
    core.add(&f.animations,f.timeline,animation)
    core.add(&f.cinematics,f.timeline,Cinematic{audience=.Seat,seat=f.seat,block_mask=3})
    test_world_settle(&f.w)
    core.hierarchy_settle(&f.hierarchy,core.read(&f.parents),&f.entities)
    return true
}

@(private="file")
fixture_destroy :: proc(f:^Cinematic_Fixture) {
    test_world_destroy(&f.w)
    anim.character_assets_free(&f.characters);anim.skeleton_assets_free(&f.skeletons);anim.source_assets_free(&f.content_sources);anim.rig_poses_free(&f.poses)
    host.app_content_destroy(&f.app)
}

// A tick of the game for a timeline, in the order of its stages: the camera overrides asked in the
// tick before, the commands and the clip, the fields and the transforms the clip writes, and then
// what the timeline asks of it. acting runs before the timeline: what the actions play then.
@(private="file")
fixture_tick :: proc(f:^Cinematic_Fixture,tick:u64,dt:f32,playing:=true,acting:proc(f:^Cinematic_Fixture)=nil) {
    time:=core.Time{dt=dt,tick=tick,playing=playing}
    anim.animation_requests_serve(&f.requests,anim.ANIMATION_SETTINGS_DEFAULT,&f.problems,&f.playback,&f.actions,time,
        &f.events,&f.modifier_runtime,core.ref(&f.characters),&f.motion,core.read(&f.animations))
    cam.camera_select(core.ref(&f.entities),core.read(&f.cameras),&f.shown,&f.camera_requests,core.read(&f.activations),core.read(&f.follows),core.read(&f.parents),core.read(&f.seats),core.ref(&f.seat_state),{},&f.problems)
    anim.animation_prepare(core.read(&f.animations),core.read(&f.attachments),nil,core.read(&f.meshes),core.read(&f.sources),&f.modifier_runtime,&f.playback,&f.characters,&f.skeletons,&f.app,&f.problems)
    anim.animation_sample({core.read(&f.animations),nil,core.read(&f.attachments),core.read(&f.progress),nil,&f.played,&f.transforms,core.read(&f.parents),core.ref(&f.hierarchy),core.read(&f.names),core.read(&f.targets),core.read(&f.remotes),{}},{&f.requests,&f.events,&f.modifier_runtime,&f.playback,&f.characters,&f.skeletons,&f.actions,&f.motion,&f.content_sources},{anim.ANIMATION_BUDGET_CONFIG_DEFAULT,{},{},nil,nil,nil},&f.app,time,{},core.CLOCK_DEFAULT,&f.problems)
    test_world_settle(&f.w)
    anim.animation_fields(test_world_ref(&f.w),core.ref(&f.playback),&f.fields,core.ref(&f.content_sources),&f.app,&f.problems)
    anim.animation_constraints(&f.transforms,core.read(&f.parents),{},&f.requests,&f.modifier_runtime,&f.playback,&f.poses,{},{},time,&f.problems,&f.motion,core.ref(&f.characters),{},{},core.CLOCK_DEFAULT,{},nil)
    anim.animation_place(&f.transforms,core.read(&f.parents),{},&f.modifier_runtime,&f.playback,&f.poses,{},{},time,&f.problems,&f.motion,core.ref(&f.characters),{},{},core.CLOCK_DEFAULT,nil,{},nil,{})
    if acting!=nil {acting(f)}
    cinematic_advance(
        core.ref(&f.entities),core.read(&f.cinematics),&f.cinematic_states,
        {core.read(&f.animations),core.ref(&f.playback),core.ref(&f.content_sources),core.ref(&f.actions),&f.requests},
        {core.read(&f.cameras),core.ref(&f.shown),core.ref(&f.seat_state),&f.camera_requests,&f.seat_requests,core.read(&f.seats)},
        &f.app,time,core.read(&f.remotes),&f.problems,
    )
    test_world_settle(&f.w)
}

// A cinematic is a clip whose markers stage it: one on a camera is a shot, which the timeline asks
// of engine/camera as the camera_override of its seat with the blend of the marker, while the clip
// plays or is paused; one on an actor drives the action of its name there by the time of the clip
// and a span stops it at its end. A marker on an entity that is gone is a problem, never a crash.
@(test)
the_markers_of_a_clip_cut_between_cameras_and_play_actions_while_it_plays :: proc(t:^testing.T) {
    DT :: f32(.25)
    f:=new(Cinematic_Fixture);defer free(f)
    if !fixture_init(t,f) {return}
    defer fixture_destroy(f)
    core.destroy(&f.entities,f.gone);test_world_settle(&f.w)
    asked :: proc(f:^Cinematic_Fixture,camera:core.Entity,seconds:f32) -> cam.Camera_Request {
        r:cam.Camera_Requests
        cam.camera_override(&r,f.timeline,f.seat,camera,
            blend={seconds,cam.CAMERA_BLEND.ease},cinematic=true)
        defer delete(r.items)
        return r.items[0]
    }
    plays :: proc(f:^Cinematic_Fixture) -> (asked:[dynamic]anim.Play_Request) {
        for request in f.requests.plays.items {append(&asked,request)}
        clear(&f.requests.plays.items)
        return
    }

    // The clip plays by itself: the first shot cuts to wide, the input of the seat is blocked, and
    // the actor starts to wave, driven from the start of its marker.
    fixture_tick(f,1,DT)
    c,_:=core.get(core.read(&f.cinematic_states),f.timeline)
    testing.expect(t,c.status==.Playing && c.time==.25 && c.duration==1)
    testing.expect(t,len(f.camera_requests.items)==1 && f.camera_requests.items[0]==asked(f,f.wide,0))
    testing.expect(t,len(f.seat_requests.items)==1 && f.seat_requests.items[0].kind==.Block_Add && f.seat_requests.items[0].mask==3)
    clear(&f.seat_requests.items)
    waves:=plays(f);defer delete(waves)
    testing.expect(t,len(waves)==1 && waves[0].driven && !waves[0].seek && waves[0].at==0 && waves[0].entity==f.hero && base.text_get(waves[0].action[:])=="Wave")

    // At the end of its span the wave is stopped, while it plays; the shot of close is asked with the
    // blend of its marker, as camera_override asks it.
    fixture_tick(f,2,DT,acting=proc(f:^Cinematic_Fixture) {
        profile:anim.Action_Profile
        profile.actions=make([]anim.Action_Definition,1,context.temp_allocator);base.text_set(profile.actions[0].name[:],"Wave")
        append(&f.actions.plans,anim.Action_Plan{profile=profile})
        state:=anim.Action_State{entity=f.hero};state.slots[0]={active=true}
        append(&f.actions.states,state)
        resize(&f.actions.rows,core.entity_index(f.hero)+1);f.actions.rows[core.entity_index(f.hero)]=i32(len(f.actions.states))
    })
    clear(&f.actions.plans);clear(&f.actions.states);clear(&f.actions.rows)
    stops:=plays(f);defer delete(stops)
    testing.expect(t,len(stops)==1 && stops[0].stop && stops[0].entity==f.hero)
    testing.expect(t,len(f.camera_requests.items)==1 && f.camera_requests.items[0]==asked(f,f.close,.5))
    fixture_tick(f,3,DT)
    cinematic:bool
    selected,_:=cam.camera_selected(core.ref(&f.shown),core.read(&f.seats),
        core.read(&f.cameras),core.ref(&f.hierarchy),nil,f.seat,&cinematic)
    testing.expect(t,cinematic)
    testing.expect_value(t,selected,f.close)
    testing.expect(t,len(f.camera_requests.items)==0,"the shot in force is asked once")
    lens,_:=core.get(core.read(&f.cameras),f.close)
    testing.expect_value(t,lens.fov,f32(.625))
    testing.expect(t,core.problem_find(&f.problems,f.timeline,"cinematics.marker_target")!=nil,"the shot on the camera that is gone is reported and left out")

    // Paused, the shot stays; at the end of the clip the seat gets its view and its input back.
    anim.animation_command(&f.requests,f.timeline,.Pause)
    fixture_tick(f,4,DT)
    c,_=core.get(core.read(&f.cinematic_states),f.timeline)
    testing.expect(t,c.status==.Paused && len(f.camera_requests.items)==0)
    anim.animation_command(&f.requests,f.timeline,.Resume)
    clear(&f.seat_requests.items)
    fixture_tick(f,5,DT)
    c,_=core.get(core.read(&f.cinematic_states),f.timeline)
    testing.expect(t,c.status==.Completed && c.time==1)
    testing.expect(t,len(f.camera_requests.items)==1 && !f.camera_requests.items[0].add && f.camera_requests.items[0].override.owner==f.timeline)
    testing.expect(t,len(f.seat_requests.items)==0,"no block is asked once it ends")

    // On an end that does not decide the timeline, the clip is asked to go where the anchor says.
    core.add(&f.remotes,f.timeline,core.Remote{});test_world_settle(&f.w)
    remote:=core.edit(&f.cinematic_states,f.timeline)
    remote.status,remote.anchor_tick,remote.anchor_time,remote.anchor_rate=.Playing,10,.25,1
    clear(&f.requests.timeline.items)
    cinematic_follow(core.read(&f.cinematics),core.read(&f.cinematic_states),core.read(&f.animations),core.ref(&f.playback),&f.requests,{dt=DT,tick=11,playing=true},core.read(&f.remotes))
    commands:=f.requests.timeline.items[:]
    testing.expect(t,len(commands)==1 && commands[0].entity==f.timeline && commands[0].command==.Seek && commands[0].time==.25,"a clip that plays is sought a tick before the half second the anchor gives the end of the tick")
    clear(&f.requests.timeline.items)
    remote.status,remote.anchor_time,remote.anchor_rate=.Paused,.75,0
    cinematic_follow(core.read(&f.cinematics),core.read(&f.cinematic_states),core.read(&f.animations),core.ref(&f.playback),&f.requests,{dt=DT,tick=40,playing=true},core.read(&f.remotes))
    commands=f.requests.timeline.items[:]
    testing.expect(t,len(commands)==2 && commands[0].command==.Pause && commands[1].entity==f.timeline && commands[1].command==.Seek && commands[1].time==.75,"paused by the server, it pauses where the anchor is")
    clear(&f.requests.timeline.items)
    core.remove(&f.remotes,f.timeline);test_world_settle(&f.w)

    // A Cinematic whose entity has no Animation says so.
    bare:=core.create(&f.entities)
    core.add(&f.cinematics,bare,Cinematic{});test_world_settle(&f.w)
    fixture_tick(f,7,DT)
    testing.expect(t,core.problem_find(&f.problems,bare,"cinematics.animation")!=nil)
}

// An end that follows a timeline a little behind tells the markers it passes as it catches up; what
// is over by then, as for one that joins late, or was told already, stays silent.
@(test)
a_clip_that_catches_up_with_its_server_tells_what_it_passes :: proc(t:^testing.T) {
    DT :: f32(.1)
    f:=new(Cinematic_Fixture);defer free(f)
    if !fixture_init(t,f) {return}
    defer fixture_destroy(f)
    fixture_tick(f,1,DT)
    core.add(&f.remotes,f.timeline,core.Remote{});test_world_settle(&f.w)
    Case :: struct {name:string,anchor:f32,status:Cinematic_Status,asked,fires:bool}
    for c in ([]Case{
        {"where the server is",.1,.Playing,false,false},
        {"a little behind",.5,.Playing,true,true},
        {"far behind",.85,.Playing,true,false},
        {"ahead",0,.Playing,true,false},
        {"paused there",.5,.Paused,true,false},
    }) {
        state:=core.edit(&f.cinematic_states,f.timeline)
        state.status,state.anchor_tick,state.anchor_time,state.anchor_rate=c.status,10,c.anchor,1 if c.status==.Playing else 0
        clear(&f.requests.timeline.items)
        cinematic_follow(core.read(&f.cinematics),core.read(&f.cinematic_states),core.read(&f.animations),core.ref(&f.playback),&f.requests,{dt=DT,tick=11 if c.name!="ahead" else 10,playing=true},core.read(&f.remotes))
        sought,fires:=false,false
        for command in f.requests.timeline.items {if command.command==.Seek {sought,fires=true,command.fire_events}}
        testing.expectf(t,sought==c.asked && fires==c.fires,"%s: sought %v, telling %v",c.name,sought,fires)
    }
}

// A timeline its server starts tells on the other ends what it passed before they heard, from its
// first instant; one that joins late, or whose timeline started somewhere else, hears none of it.
@(test)
a_clip_its_server_starts_tells_its_first_markers_on_every_end :: proc(t:^testing.T) {
    DT :: f32(.1)
    Case :: struct {name:string,from:f32,behind:u64,first,second:bool} // whether it tells the markers at 0 and at .25
    for c in ([]Case{
        {"heard at once",0,0,true,false},
        {"heard after the round trip",0,3,true,true},
        {"joined late",0,7,false,false},
        {"started past its start",.4,2,false,false},
    }) {
        ends:=new([2]Cinematic_Fixture);defer free(ends)
        for &f in ends {
            if !fixture_init(t,&f) {return}
            core.edit(&f.animations,f.timeline).playing=false
        }
        defer for &f in ends {fixture_destroy(&f)}
        server,client:=&ends[0],&ends[1]
        core.add(&client.remotes,client.timeline,core.Remote{});test_world_settle(&client.w)
        for tick in u64(1)..<10 {
            fixture_tick(server,tick,DT)
            fixture_tick(client,tick,DT)
        }
        anim.animation_command(&server.requests,server.timeline,.Resume)
        if c.from>0 {anim.animation_command(&server.requests,server.timeline,.Seek,c.from)}
        fixture_tick(server,10,DT)
        sent,_:=core.get(core.read(&server.cinematic_states),server.timeline)
        state:=core.edit(&client.cinematic_states,client.timeline)
        state.status,state.anchor_tick,state.anchor_time,state.anchor_rate=sent.status,sent.anchor_tick,sent.anchor_time,sent.anchor_rate
        clear(&client.events.items)
        now:=core.Time{dt=DT,tick=10+c.behind,playing=true}
        cinematic_follow(core.read(&client.cinematics),core.read(&client.cinematic_states),core.read(&client.animations),core.ref(&client.playback),&client.requests,now,core.read(&client.remotes))
        fixture_tick(client,now.tick,DT)
        at,_,_,_:=anim.animation_progress(core.ref(&client.playback),client.timeline)
        testing.expectf(t,abs(at-cinematic_anchored(sent,now.tick,DT,1,false))<1e-4,"%s: it is at %v",c.name,at)
        first,second:=0,0
        for event in client.events.items {
            if event.kind!=.Marker && event.kind!=.Span_Begin {continue}
            first+=int(event.time==0)
            second+=int(event.time==.25)
        }
        testing.expectf(t,first==int(c.first) && second==int(c.second),"%s: told the first marker %d times and the second %d",c.name,first,second)
    }
}

// One timeline takes the views and the input of every player its audience names, and gives each
// back: as the audience or the players change, when the clip ends, when its Cinematic goes and when
// the timeline does.
@(test)
a_cinematic_takes_every_seat_of_its_audience_and_gives_all_back :: proc(t:^testing.T) {
    DT :: f32(.05)
    f:=new(Cinematic_Fixture);defer free(f)
    if !fixture_init(t,f) {return}
    defer fixture_destroy(f)
    seats:[3]core.Entity
    for &seat,slot in seats {
        seat=core.create(&f.entities)
        core.add(&f.seats,seat,input.Seat{slot=u8(slot)})
    }
    away:=core.create(&f.entities)
    core.add(&f.seats,away,input.Seat{remote=true})
    test_world_settle(&f.w)
    // Two ticks: what the timeline asks in one, the camera and the input take in the next.
    run :: proc(f:^Cinematic_Fixture,tick:^u64) {
        for _ in 0..<2 {
            tick^+=1
            fixture_tick(f,tick^,DT)
            input.input_drive(core.ref(&f.entities),&f.moves,&f.seats,&f.seat_state,&f.seat_runtime,&f.seat_requests,core.ref(&f.network),core.read(&f.remotes),&f.mounts,core.read(&f.carried),
                {locals=core.read(&f.transforms),parents=core.read(&f.parents)},&f.problems)
            cam.camera_select(core.ref(&f.entities),core.read(&f.cameras),&f.shown,&f.camera_requests,core.read(&f.activations),core.read(&f.follows),core.read(&f.parents),core.read(&f.seats),core.ref(&f.seat_state),core.ref(&f.seat_runtime),&f.problems)
            test_world_settle(&f.w)
        }
    }
    expect :: proc(t:^testing.T,f:^Cinematic_Fixture,name:string,seats:[]core.Entity,taken:bit_set[0..<4;u8]) {
        for seat,i in seats {
            camera:=cam.override_chosen(core.ref(&f.shown),core.read(&f.cameras),seat)
            testing.expectf(t,(camera!=nil)==(i in taken) && (camera==nil || camera.camera==f.wide && camera.cinematic),"%s: seat %d sees through %v",name,i,camera)
            blocked:=input.Action_Mask(0)
            for block in f.seat_state.blocks {if block.active && (block.seat==seat || block.seat==core.NONE) {blocked|=block.mask}}
            testing.expectf(t,blocked==(3 if i in taken else 0),"%s: seat %d has %b blocked",name,i,blocked)
        }
    }
    for seat in seats {input.seat_runtime_edit(&f.seat_runtime,seat)}
    all:=[]core.Entity{seats[0],seats[1],seats[2],away}
    tick:u64
    Case :: struct {name:string,players,focus:int,config:Cinematic,taken:bit_set[0..<4;u8]}
    for c in ([]Case{
        {"every player",3,0,{audience=.All_Seats},{0,1,2}},
        {"one of them leaves",2,0,{audience=.All_Seats},{0,1}},
        {"the focused one",3,1,{audience=.Focused},{1}},
        {"the focus moves",3,2,{audience=.Focused},{2}},
        {"a seat",3,2,{audience=.Seat,seat=seats[0]},{0}},
        {"every player again",3,0,{audience=.All_Seats},{0,1,2}},
    }) {
        f.seat_state.local_count,f.seat_state.focus=c.players,c.focus
        config:=c.config;config.block_mask=3
        core.edit(&f.cinematics,f.timeline)^=config
        anim.animation_command(&f.requests,f.timeline,.Seek,0)
        run(f,&tick)
        expect(t,f,c.name,all,c.taken)
    }
    config:=core.edit(&f.cinematics,f.timeline)
    config.block_mask=0
    anim.animation_command(&f.requests,f.timeline,.Seek,0)
    run(f,&tick)
    testing.expect(t,!input.blocking(core.ref(&f.seat_state),f.timeline) && cam.camera_overriding(core.ref(&f.shown),f.timeline),"without a mask the shot lets input through")
    core.edit(&f.cinematics,f.timeline).block_mask=3
    for end in ([]struct{name:string,run:proc(f:^Cinematic_Fixture)}{
        {"stopped",proc(f:^Cinematic_Fixture) {anim.animation_command(&f.requests,f.timeline,.Stop)}},
        {"at its end",proc(f:^Cinematic_Fixture) {anim.animation_command(&f.requests,f.timeline,.Seek,1)}},
        {"without its Cinematic",proc(f:^Cinematic_Fixture) {core.remove(&f.cinematics,f.timeline)}},
        {"gone",proc(f:^Cinematic_Fixture) {core.destroy(&f.entities,f.timeline)}},
    }) {
        if !core.has(&f.cinematics,f.timeline) {core.add(&f.cinematics,f.timeline,Cinematic{audience=.All_Seats,block_mask=3});test_world_settle(&f.w)}
        anim.animation_command(&f.requests,f.timeline,.Play)
        run(f,&tick)
        expect(t,f,"it plays",all,{0,1,2})
        end.run(f);test_world_settle(&f.w)
        run(f,&tick)
        expect(t,f,end.name,all,{})
        testing.expect(t,!cam.camera_overriding(core.ref(&f.shown),f.timeline) && !input.blocking(core.ref(&f.seat_state),f.timeline))
    }
}

// The editor scrubs a timeline by seeking its clip: whatever the order of the heads, a head shows the
// same cameras where the clip puts them and the same shot, which blends in from the one before it,
// and drives the action of an actor to its time there.
@(test)
a_head_of_a_scrubbed_clip_shows_one_shot :: proc(t:^testing.T) {
    f:=new(Cinematic_Fixture);defer free(f)
    if !fixture_init(t,f) {return}
    defer fixture_destroy(f)
    Seen :: struct {shot,previous:Shot,wide:[3]f32,fov:f32}
    look :: proc(f:^Cinematic_Fixture,head:f32) -> (seen:Seen) {
        anim.animation_command(&f.requests,f.timeline,.Seek,head)
        fixture_tick(f,1,0,playing=false)
        seen.shot,seen.previous=cinematic_shot(core.ref(&f.playback),core.ref(&f.content_sources),&f.app,&f.entities,core.read(&f.cameras),f.timeline,head)
        place,_:=core.get(core.read(&f.transforms),f.wide);seen.wide=place.position
        lens,_:=core.get(core.read(&f.cameras),f.close);seen.fov=lens.fov
        return
    }
    nan:=f32(0h7fc00000)
    look(f,.3)
    driven:=f.requests.plays.items[:]
    testing.expectf(t,len(driven)==1 && driven[0].entity==f.hero && driven[0].driven && driven[0].seek && abs(driven[0].at-.05)<1e-6,"the head asks the wave where it is at its time: %v",driven)
    late,early:=look(f,.6),look(f,.25)
    testing.expect_value(t,look(f,.6),late)
    testing.expect_value(t,look(f,.25),early)
    testing.expect(t,late.shot.camera==f.close && late.shot.time==.5 && late.shot.blend.seconds==.5 && late.previous.camera==f.wide)
    testing.expect(t,early.shot.camera==f.wide && early.previous.camera==core.NONE && early.wide==[3]f32{2,0,0})
    testing.expect_value(t,look(f,.9).shot.camera,f.gone)
    shot,previous:=cinematic_shot(core.ref(&f.playback),core.ref(&f.content_sources),&f.app,&f.entities,core.read(&f.cameras),f.timeline,nan)
    testing.expect(t,shot.camera==core.NONE && previous.camera==core.NONE,"no time of the clip has no shot")
    core.destroy(&f.entities,f.gone);test_world_settle(&f.w)
    testing.expect_value(t,look(f,.9).shot.camera,f.close)
}

// The state a timeline sends over the network is an anchor: every end finds the same time of
// the clip for the same tick, and a clip that is elsewhere is sought there.
@(test)
an_anchor_gives_the_time_of_a_clip_at_a_tick :: proc(t:^testing.T) {
    DT :: f32(1.0/60)
    nan:=f32(0h7fc00000)
    Case :: struct {name:string,c:Cinematic_State,tick:u64,duration:f32,loop:bool,want:f32}
    cases:=[]Case{
        {"at its anchor",{anchor_tick=100,anchor_time=1,anchor_rate=1},100,4,false,1},
        {"a second later",{anchor_tick=100,anchor_time=1,anchor_rate=1},160,4,false,2},
        {"before its anchor it is the anchor",{anchor_tick=100,anchor_time=1,anchor_rate=1},40,4,false,1},
        {"paused it stays",{anchor_tick=100,anchor_time=1},400,4,false,1},
        {"at half speed",{anchor_tick=0,anchor_time=0,anchor_rate=.5},120,4,false,1},
        {"backwards",{anchor_tick=0,anchor_time=3,anchor_rate=-1},60,4,false,2},
        {"it holds its end",{anchor_tick=0,anchor_time=3,anchor_rate=1},600,4,false,4},
        {"it holds its start",{anchor_tick=0,anchor_time=1,anchor_rate=-1},600,4,false,0},
        {"a loop folds",{anchor_tick=0,anchor_time=3,anchor_rate=1},120,4,true,1},
        {"a clip of no length",{anchor_tick=0,anchor_time=3,anchor_rate=1},60,0,true,4},
        {"a time that is no number",{anchor_tick=0,anchor_time=nan,anchor_rate=1},60,4,true,0},
        {"a rate that is no number",{anchor_tick=0,anchor_time=1,anchor_rate=nan},60,4,false,0},
    }
    for c in cases {
        got:=cinematic_anchored(c.c,c.tick,DT,c.duration,c.loop)
        testing.expectf(t,abs(got-c.want)<1e-4,"%s: %v, not %v",c.name,got,c.want)
    }
    testing.expect_value(t,cinematic_status(true,true,4),Cinematic_Status.Completed)
    testing.expect_value(t,cinematic_status(true,false,0),Cinematic_Status.Playing)
    testing.expect_value(t,cinematic_status(false,false,2),Cinematic_Status.Paused)
    testing.expect_value(t,cinematic_status(false,false,0),Cinematic_Status.Stopped)
}

// A timeline scrubbed in the editor is its preview: the copy Play starts from plays it from its
// start, and an actor acts when the clip reaches its marker, from the start of its action.
@(test)
a_scrubbed_timeline_plays_from_its_start_in_a_play :: proc(t:^testing.T) {
    DT :: f32(.1)
    f:=new(Cinematic_Fixture);defer free(f)
    if !fixture_init(t,f) {return}
    defer fixture_destroy(f)
    anim.animation_command(&f.requests,f.timeline,.Seek,.3)
    fixture_tick(f,1,0,playing=false);fixture_tick(f,2,0,playing=false)
    testing.expect(t,len(f.requests.plays.items)==1 && f.requests.plays.items[0].seek,"the head drives the wave")
    play:=new(Cinematic_Fixture);defer free(play)
    play^=f^;play.w={}
    if !test_world_init(t,&play.w) {return}
    defer test_world_destroy(&play.w)
    testing.expect(t,test_world_copy(&play.w,&f.w))
    asked:[3]f32
    for i in 0..<3 {
        clear(&play.requests.plays.items)
        fixture_tick(play,u64(i+1),DT)
        at,_,_,_:=anim.animation_progress(core.ref(&play.playback),play.timeline)
        asked[i]=-1
        for request in play.requests.plays.items {if request.entity==play.hero {asked[i]=request.at;testing.expect(t,request.driven && !request.seek)}}
        testing.expectf(t,abs(at-DT*f32(i+1))<1e-5,"tick %d: the clip plays from its start, at %v",i+1,at)
    }
    testing.expectf(t,asked[0]<0 && asked[1]<0 && abs(asked[2]-.05)<1e-5,"the wave is asked once the clip reaches it, from its start: %v",asked)
}
