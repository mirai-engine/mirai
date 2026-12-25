package anim

import "core:testing"
import "core:fmt"
import "core:log"
import "core:mem"
import "mirai:asset"
import "mirai:core"
import erender "mirai:engine/render"
import "mirai:host"
import lib "mirai:std/anim"
import "mirai:std/base"

@(private) Timeline_Flag :: enum u8 {Lit,Flickers}
@(private)
Timeline_Lamp :: struct {
    time:f32,
    color:[4]f32,
    intensity:f64,
    on:bool,
    steps:i16,
    flags:bit_set[Timeline_Flag;u8],
    mode:Timeline_Flag,
}

@(private)
Clip_Test :: struct {
    using w:Played_World,
    shared:Played_Host,
    problems:^core.Problems,
    poses:^Rig_Poses,
    app:^host.App,
}

@(private)
clip_test_init :: proc(t:^testing.T,f:^Clip_Test,app:^host.App) -> bool {
    f.app=app
    if !test_world_init(t,&f.w) || !played_attach(t,&f.w,&f.shared,app) {return false}
    f.problems=core.by_world_get(&f.shared.problems,f.id)
    f.poses=core.by_world_get(&f.shared.poses,f.id)
    return true
}

@(private)
clip_test_destroy :: proc(f:^Clip_Test) {
    if f.app!=nil && f.app.shared==&f.shared {f.app.shared,f.app.info=nil,nil}
    if f.w.made_of.storages!=nil {core.world_destroy(test_world_info(&f.w),.Shared,&f.shared)}
    test_world_destroy(&f.w)
}

@(private)
clip_tick :: proc(f:^Clip_Test,dt:f32=.25) {
    f.app.info,f.app.shared=test_world_info(&f.w),&f.shared
    f.time.dt=dt
    played_tick(&f.w,f.app)
    test_world_settle(&f.w)
}

@(private)
clip_actor :: proc(f:^Clip_Test,animation:Animation) -> core.Entity {
    actor:=timeline_named(f,"actor")
    timeline_named(f,"hip",actor)
    core.add(&f.animations,actor,animation)
    test_world_settle(&f.w)
    core.hierarchy_settle(&f.hierarchy,&f.parents,&f.entities)
    return actor
}

@(private)
Timeline_Track :: struct {target:string,property:lib.Property,keys:[]lib.Keyframe}

// A clip "open" of an .anim the application holds, with its "@field" curves as the load finds them.
@(private)
timeline_content :: proc(t:^testing.T,app:^host.App,id:base.Asset_Id,tracks:[]Timeline_Track,markers:[]asset.Animation_Marker_Desc={},name:string="open") -> bool {
    source:=host.Content_Animation{id=id,generation=1,clip_count=1}
    keys:=0
    for track in tracks {keys+=len(track.keys)}
    if !testing.expect(t,lib.library_init(&source.lib,{max_clips=2,max_tracks=max(len(tracks),1),max_keys=max(keys,1),max_markers=len(markers),allocator=app.allocator})) {return false}
    descs:=make([]lib.Track_Desc,len(tracks),context.temp_allocator)
    rows:=make([]asset.Animation_Track,len(tracks),context.temp_allocator)
    for track,i in tracks {
        descs[i]={target=base.name_hash(track.target) if track.target!="" else 0,property=track.property,keys=track.keys}
        rows[i].property=track.property
        base.text_set(rows[i].target[:],track.target)
    }
    marks:=make([]lib.Marker,len(markers),context.temp_allocator)
    source.markers=make([]host.Content_Marker,len(markers),app.allocator)
    for marker,i in markers {
        marks[i]={time=marker.time,id=u32(i),duration=marker.duration}
        source.markers[i].name=base.name_hash(marker.name)
        if marker.target!="" {source.markers[i].target=base.name_hash(marker.target);base.text_set(source.markers[i].text[:],marker.name)}
    }
    clip,error:=lib.clip_add(&source.lib,{name=base.name_hash(name),tracks=descs,markers=marks})
    if !testing.expect(t,clip==1 && error==.None) {return false}
    host.content_animation_loops(&source.lib,1)
    source.names=make([][asset.ANIMATION_NAME_CAPACITY]u8,1,app.allocator)
    base.text_set(source.names[0][:],name)
    source.roots=make([]asset.Animation_Root,1,app.allocator)
    fielded:bool
    source.fields,fielded=host.content_animation_fields({tracks=rows},app.allocator)
    content:=host.app_content(app)
    append(&content.animations,source);content.index[id]={kind=.Animation,index=u32(len(content.animations)-1)}
    return testing.expect(t,fielded)
}

@(private="file")
timeline_named :: proc(w:^Clip_Test,text:string,parent:=core.NONE,transform:=core.TRANSFORM_IDENTITY) -> core.Entity {
    e:=core.create(&w.entities)
    name:core.Name;base.text_set(name.text[:],text)
    core.add(&w.names,e,name);core.add(&w.transforms,e,transform)
    if parent!=core.NONE {core.add(&w.parents,e,core.Parent{entity=parent})}
    return e
}

// A clip is the one timeline: its tracks move the entity that plays it, what is below it by name,
// an entity anywhere that names it, and the fields of their components; the commands of one queue
// play, pause, resume, stop and seek it, and a clip that does not move leaves what it drives alone.
@(test)
a_clip_drives_the_transforms_and_the_fields_it_is_bound_to_while_it_moves :: proc(t:^testing.T) {
    assets:host.Assets;app:=host.App{assets=&assets,allocator=context.allocator};defer host.app_content_destroy(&app)
    id:=base.Asset_Id{0x71,0x72}
    rise:=[]lib.Keyframe{{time=0,value={0,0,0,0}},{time=1,value={0,4,0,0}}}
    slide:=[]lib.Keyframe{{time=0,value={0,0,0,0}},{time=1,value={8,0,0,0}}}
    ramp:=[]lib.Keyframe{{time=0,value={2,0,0,0}},{time=1,value={6,0,0,0}}}
    grow:=[]lib.Keyframe{{time=0,value={1,1,1,0}},{time=1,value={3,5,7,0}}}
    dive:=[]lib.Keyframe{{time=0,value={-2.4,0,0,0}},{time=1,value={-1e9,0,0,0},interpolation=.Step}}
    flag:=[]lib.Keyframe{{time=0,value={0,0,0,0}},{time=.5,value={1,0,0,0},interpolation=.Step}}
    if !timeline_content(t,&app,id,{
        {"",.Position,rise},{"leaf",.Position,slide},{"actor",.Position,slide},
        {"@field/Timeline_Lamp.time",.Float,ramp},
        {"actor/@field/Timeline_Lamp.color",.Vector,grow},
        {"actor/@field/Timeline_Lamp.intensity",.Float,ramp},
        {"actor/@field/Timeline_Lamp.on",.Float,flag},
        {"actor/@field/Timeline_Lamp.steps",.Float,dive},
        {"actor/@field/Timeline_Lamp.flags.Flickers",.Float,flag},
        {"actor/@field/Hidden",.Float,flag},          // given from a half up, taken below
        {"actor/@field/Timeline_Lamp",.Float,flag},   // a component with fields is not given
        {"actor/@field/Timeline_Lamp.mode",.Float,ramp},  // an enum
        {"actor/@field/Timeline_Lamp.color",.Float,ramp}, // a color from a Float track
        {"actor/@field/Timeline_Lamp.nothing",.Float,ramp},
        {"actor/@field/Nothing.x",.Float,ramp},
        {"nobody/@field/Timeline_Lamp.color",.Vector,grow},
        {"leaf/@field/Timeline_Lamp.intensity",.Float,ramp}, // the leaf has no lamp: nothing to write
    },{{time=.6,name="half"}}) {return}
    w:Clip_Test
    defer clip_test_destroy(&w)
    if !clip_test_init(t,&w,&app) {return}
    door:=timeline_named(&w,"door")
    leaf:=timeline_named(&w,"leaf",door)
    actor:=timeline_named(&w,"somebody")
    other:=timeline_named(&w,"actor") // has the name of the track and is not below the door
    target:Animation_Target;base.text_set(target.path[:],"actor");target.animation=door
    core.add(&w.targets,actor,target)
    core.add(&w.lamps,actor,Timeline_Lamp{flags={.Lit}})
    animation:=ANIMATION_DEFAULT;animation.asset,animation.loop,animation.fade,animation.playing=id,false,0,false
    core.add(&w.animations,door,animation)
    core.add(&w.lamps,door,Timeline_Lamp{})
    test_world_settle(&w.w)
    core.hierarchy_settle(&w.hierarchy,&w.parents,&w.entities)
    at :: proc(w:^Clip_Test,e:core.Entity) -> [3]f32 {value,_:=core.get(&w.transforms,e);return value.position}

    // Not playing, it writes where its clip starts once, and then leaves what it drives alone.
    clip_tick(&w)
    testing.expect_value(t,at(&w,leaf),[3]f32{0,0,0})
    core.edit(&w.transforms,leaf).position={9,9,9}
    clip_tick(&w)
    testing.expect_value(t,at(&w,leaf),[3]f32{9,9,9})
    testing.expect(t,len(w.events.items)==0)

    // Play starts it from its start; every kind of target follows its track.
    animation_command(&w.requests,door,.Play)
    clip_tick(&w)
    testing.expect(t,animation_playing(core.ref(&w.playback),door),"a command plays a clip whose Animation does not")
    testing.expect_value(t,at(&w,door),[3]f32{0,1,0})
    testing.expect_value(t,at(&w,leaf),[3]f32{2,0,0})
    testing.expect_value(t,at(&w,actor),[3]f32{2,0,0})
    testing.expect_value(t,at(&w,other),[3]f32{0,0,0})
    progress,_:=core.get(&w.lamps,door)
    testing.expect_value(t,progress.time,f32(3))
    lamp,_:=core.get(&w.lamps,actor)
    testing.expect_value(t,lamp,Timeline_Lamp{color={1.5,2,2.5,0},intensity=3,steps=-2,flags={.Lit}})
    testing.expect(t,!core.has(&w.hiddens,actor),"shown before its key")

    // Paused it holds nothing; resumed it goes on from where it was, and reports the marker it crosses.
    animation_command(&w.requests,door,.Pause)
    clip_tick(&w)
    core.edit(&w.transforms,leaf).position={9,9,9}
    core.edit(&w.lamps,actor).intensity=40
    clip_tick(&w)
    testing.expect_value(t,at(&w,leaf),[3]f32{9,9,9})
    lamp,_=core.get(&w.lamps,actor)
    testing.expect_value(t,lamp.intensity,f64(40))
    animation_command(&w.requests,door,.Resume)
    clip_tick(&w)
    testing.expect_value(t,at(&w,leaf),[3]f32{4,0,0})
    clip_tick(&w)
    testing.expect_value(t,at(&w,leaf),[3]f32{6,0,0})
    testing.expect(t,len(w.events.items)==2 && w.events.items[0].kind==.Started &&
        w.events.items[0].clip==base.name_hash("open") && w.events.items[0].action==0 &&
        w.events.items[1].entity==door && w.events.items[1].kind==.Marker &&
        w.events.items[1].name==base.name_hash("half"))
    lamp,_=core.get(&w.lamps,actor)
    testing.expect(t,lamp.on && lamp.flags=={.Lit,.Flickers} && lamp.intensity==5,"a Float track sets a flag and a member of a bit set from a half up")
    testing.expect(t,core.has(&w.hiddens,actor),"a Float track gives a component without fields from a half up")

    // An entity whose Transform another component owns is asked of its owner, at the place of the track.
    testing.expect(t,core.owner_set(&w.transforms,leaf,1))
    animation_command(&w.requests,door,.Seek,.25)
    clip_tick(&w)
    testing.expect_value(t,at(&w,leaf),[3]f32{6,0,0})
    if testing.expect_value(t,len(w.places.queue.items),1) {
        asked:=w.places.queue.items[0]
        testing.expect(t,asked.entity==leaf && asked.position==[3]f32{4,2,0},"the place is in the world: under the door the clip moved")
    }
    clear(&w.places.queue.items)
    testing.expect(t,core.owner_set(&w.transforms,leaf,0))

    // Stop takes it back to its start and it waits there; the end of a clip that does not loop holds.
    animation_command(&w.requests,door,.Stop)
    clip_tick(&w)
    testing.expect(t,!animation_playing(core.ref(&w.playback),door))
    testing.expect(t,w.events.items[len(w.events.items)-1].kind==.Interrupted &&
        w.events.items[len(w.events.items)-1].clip==base.name_hash("open"))
    testing.expect_value(t,at(&w,leaf),[3]f32{0,0,0})
    testing.expect(t,!core.has(&w.hiddens,actor),"and takes it below a half")
    // Animation.playing only starts it: once it plays, the game writing it changes nothing.
    core.edit(&w.animations,door).playing=true
    clip_tick(&w)
    testing.expect(t,!animation_playing(core.ref(&w.playback),door))
    play_clip(&w.requests,door,"open",fade=0,loop=false,speed=2)
    clip_tick(&w)
    play_clip(&w.requests,door,"open",speed=1)
    clip_tick(&w)
    at_time,_,_,_:=animation_progress(core.ref(&w.playback),door)
    testing.expect_value(t,at_time,f32(.75))
    play_clip(&w.requests,door,"open",restart=true)
    clip_tick(&w)
    at_time,_,_,_=animation_progress(core.ref(&w.playback),door)
    testing.expect_value(t,at_time,f32(.25))
    for _ in 0..<7 {clip_tick(&w)}
    testing.expect_value(t,at(&w,leaf),[3]f32{8,0,0})
    _,_,ended,_:=animation_progress(core.ref(&w.playback),door)
    testing.expect(t,ended)
    last:=w.events.items[len(w.events.items)-1]
    testing.expect(t,last.kind==.Ended && last.clip==base.name_hash("open") &&
        last.animation==id)

    // What a track cannot write is a problem of the entity that plays it, each with its cause.
    for code in ([]string{"animation.field_type","animation.field_path","animation.field_component","animation.field_target"}) {
        testing.expectf(t,core.problem_find(w.problems,door,code)!=nil,"%s was not reported",code)
    }
    lamp,_=core.get(&w.lamps,actor)
    testing.expect_value(t,lamp.steps,min(i16))
    testing.expect_value(t,len(w.fields.fields),8)
    // Resume at a negative speed takes it back from where it is.
    animation_command(&w.requests,door,.Resume,speed=-1)
    clip_tick(&w)
    testing.expect(t,animation_playing(core.ref(&w.playback),door) && at(&w,leaf)==[3]f32{6,0,0})
    // A command needs an Animation, a real command and a finite time.
    animation_command(&w.requests,leaf,.Play)
    clip_tick(&w)
    testing.expect(t,core.problem_find(w.problems,leaf,"animation.command")!=nil)
    refused:=w.requests.timeline.refused
    animation_command(&w.requests,core.NONE,.Play)
    animation_command(&w.requests,door,Timeline_Command(200))
    animation_command(&w.requests,door,.Seek,f32(0h7fc00000))
    animation_command(&w.requests,door,.Resume,speed=f32(0h7f800000))
    animation_command(nil,door,.Play)
    testing.expect_value(t,w.requests.timeline.refused,refused+4)
    testing.expect_value(t,len(w.requests.timeline.items),0)
}

// play and stop of an entity whose Animation plays a plain .anim name its clip: a weapon's reload
// plays as an ability's action without a .character.
@(test)
play_and_stop_name_the_clip_of_a_plain_anim :: proc(t:^testing.T) {
    assets:host.Assets;app:=host.App{assets=&assets,allocator=context.allocator};defer host.app_content_destroy(&app)
    id:=base.Asset_Id{0x73,0x74}
    slide:=[]lib.Keyframe{{time=0,value={0,0,0,0}},{time=1,value={8,0,0,0}}}
    if !timeline_content(t,&app,id,{{"",.Position,slide}},name="reload") {return}
    w:Clip_Test
    defer clip_test_destroy(&w)
    if !clip_test_init(t,&w,&app) {return}
    gun:=timeline_named(&w,"gun")
    animation:=ANIMATION_DEFAULT;animation.asset,animation.loop,animation.fade,animation.playing=id,false,0,false
    core.add(&w.animations,gun,animation)
    test_world_settle(&w.w)
    clip_tick(&w)
    testing.expect(t,!animation_playing(core.ref(&w.playback),gun))
    play(&w.requests,gun,"reload")
    clip_tick(&w)
    testing.expect(t,animation_playing(core.ref(&w.playback),gun),"play starts the clip of that name")
    stop(&w.requests,gun,"reload")
    clip_tick(&w)
    testing.expect(t,!animation_playing(core.ref(&w.playback),gun),"stop stops it")
    testing.expect(t,core.problem_find(w.problems,gun,"animation.action_owner")==nil)
}

// The parts of a track target that drives a field, whatever is given.
@(test)
a_field_target_names_its_entity_component_and_field :: proc(t:^testing.T) {
    Case :: struct {target,node,component,field:string,ok:bool}
    long:=make([]u8,asset.ANIMATION_FIELD_CAPACITY+16,context.temp_allocator)
    for &c in long {c='a'}
    cases:=[]Case{
        {"@field/Point_Light.intensity","","Point_Light","intensity",true},
        {"Lamp/@field/Point_Light.color","Lamp","Point_Light","color",true},
        {"Room/Lamp/@field/Camera.lens.fov","Room/Lamp","Camera","lens.fov",true},
        {"a/@field/b/@field/C.d[2]","a/@field/b","C","d[2]",true},
        {"@field/Hidden","","Hidden","",true},
        {"Gun/Magazine/@field/Hidden","Gun/Magazine","Hidden","",true},
        {target="Lamp"},{target=""},{target="@field/"},{target="@field/.x"},{target="@field/Light."},
        {target="Lamp@field/Light.x"},{target="Lamp/@morph/smile"},
    }
    for c in cases {
        node,component,field,ok:=asset.animation_field_target(c.target)
        testing.expectf(t,ok==c.ok && node==c.node && component==c.component && field==c.field,"%q: %q %q %q %v",c.target,node,component,field,ok)
    }
    _,_,_,ok:=asset.animation_field_target(string(long))
    testing.expect(t,!ok)
    copy(long,"@field/C.")
    _,_,_,ok=asset.animation_field_target(string(long))
    testing.expect(t,!ok,"a field path too long for its row is no field target")
}

@(test)
a_character_plays_an_explicit_additive_clip_over_its_base :: proc(t:^testing.T) {
    assets:host.Assets
    app:=host.App{assets=&assets,allocator=context.allocator}
    defer {host.app_content_destroy(&app);test_registry_free(&assets)}
    w:Clip_Test
    defer clip_test_destroy(&w)
    if !clip_test_init(t,&w,&app) {return}
    primary,gesture,character:=base.Asset_Id{8,1},base.Asset_Id{8,2},base.Asset_Id{8,3}
    if !timeline_content(t,&app,primary,{{"",.Position,{{time=1,value={2,0,0,0}}}}},
        name="idle") {return}
    if !timeline_content(t,&app,gesture,{{"",.Position,{{time=0},{time=1,value={0,4,0,0}}}}},
        name="rise") {return}
    test_character_register(&assets,character)
    layers:=[1]Stack_Layer{STACK_LAYER_DEFAULT}
    base.text_set(layers[0].name[:],"gesture")
    test_character_seed(&w.shared.characters,character,{info={animation=primary},
        actions={layers=layers[:]}})
    e:=timeline_named(&w,"actor")
    animation:=ANIMATION_DEFAULT
    animation.asset=character
    core.add(&w.animations,e,animation)
    test_world_settle(&w.w)
    core.hierarchy_settle(&w.hierarchy,&w.parents,&w.entities)
    play_clip(&w.requests,e,"rise",asset=gesture,layer="gesture",additive=true,
        weight=.5,fade=0,speed=2)
    clip_tick(&w)
    if !testing.expect(t,len(w.playback.states)==1 && len(playing_pose(&w.playback.states[0],.Local))>0) {return}
    testing.expect_value(t,playing_pose(&w.playback.states[0],.Local)[0].position,[3]f32{2,1,0})
    for event in w.events.items {
        if event.kind==.Started && event.clip==base.name_hash("rise") {
            testing.expect(t,event.animation==gesture && event.action==0)
            testing.expect_value(t,w.problems.count,0)
            return
        }
    }
    testing.expect(t,false,"the additive clip did not report its source and name")
}

// A prop or a timeline plays its clip alone: it makes no stack, no inertia, no matching and no
// retarget, so its state stays small, and a copy of its world (Play, a rollback snapshot) carries
// its clock, bindings and pose without the work of a tick; a copy back into a world that played
// allocates nothing.
@(test)
props_play_without_a_stack_and_copy_only_what_they_simulate :: proc(t:^testing.T) {
    assets:host.Assets;app:=host.App{assets=&assets,allocator=context.allocator};defer host.app_content_destroy(&app)
    id:=base.Asset_Id{0x71,0x73}
    rise:=[]lib.Keyframe{{time=0,value={0,0,0,0}},{time=1,value={0,4,0,0}}}
    ramp:=[]lib.Keyframe{{time=0,value={2,0,0,0}},{time=1,value={6,0,0,0}}}
    if !timeline_content(t,&app,id,{{"",.Position,rise},{"leaf",.Position,rise},{"@field/Timeline_Lamp.time",.Float,ramp}}) {return}
    w:Clip_Test
    defer clip_test_destroy(&w)
    if !clip_test_init(t,&w,&app) {return}
    PROPS :: 64
    doors:[PROPS]core.Entity
    for &door in doors {
        door=timeline_named(&w,"door")
        timeline_named(&w,"leaf",door)
        animation:=ANIMATION_DEFAULT;animation.asset=id
        core.add(&w.animations,door,animation)
        core.add(&w.lamps,door,Timeline_Lamp{})
    }
    test_world_settle(&w.w)
    core.hierarchy_settle(&w.hierarchy,&w.parents,&w.entities)
    for _ in 0..<2 {clip_tick(&w)}
    animation_command(&w.requests,doors[0],.Pause)
    clip_tick(&w)
    progress,_:=core.get(&w.lamps,doors[1])
    sought,_:=core.get(&w.lamps,doors[0])
    testing.expectf(t,w.problems.count==0 && len(w.playback.states)==PROPS && progress.time==5 && sought.time==4,"the props play, pause their clips and write their fields: %d problems, %v and %v",w.problems.count,progress.time,sought.time)
    for &state in w.playback.states {
        testing.expect(t,state.stack==nil && state.program.player_count==0 && state.follow==nil,"a prop has no stack, matching or follow")
    }
    // Taken into a world that never played, and back into this one.
    tracking:mem.Tracking_Allocator;mem.tracking_allocator_init(&tracking,context.allocator);defer mem.tracking_allocator_destroy(&tracking)
    copied:Playback;defer playback_free(&copied)
    {
        context.allocator=mem.tracking_allocator(&tracking)
        testing.expect(t,playback_copy(&copied,&w.playback))
    }
    taken,bytes:=tracking.total_allocation_count,tracking.total_memory_allocated
    for &state in copied.states {testing.expect(t,state.stack==nil)}
    testing.expect(t,len(copied.work.rows)==0 && len(copied.work.contents)==0 && len(copied.work.jobs)==0,"a copy carries no work of a tick")
    // What one prop costs a copy is less than a stack alone would.
    testing.expectf(t,int(bytes)/PROPS<size_of(Playing)+size_of(Stack_Playing),"a copy takes %d B a prop",int(bytes)/PROPS)
    back:mem.Tracking_Allocator;mem.tracking_allocator_init(&back,context.allocator)
    {
        context.allocator=mem.tracking_allocator(&back)
        testing.expect(t,playback_copy(&w.playback,&copied))
    }
    again:=back.total_allocation_count;mem.tracking_allocator_destroy(&back)
    testing.expectf(t,again==0,"a copy back into a world that played allocates nothing (%d allocations)",again)
    clip_tick(&w)
    testing.expect(t,w.problems.count==0)
    log.infof("copy of %d props: %d allocations, %d B, Playing %d B (before the split of the stack and its scratch: 458 allocations, 450332 B, Playing 6416 B)",PROPS,taken,bytes,size_of(Playing))
}

// The "@field/Material_Live" curves of a clip are the look of the meshes of its rig: the render
// phase gives it them (animation_skin), of slot 0, of a slot or of every one, as their keys step,
// and takes it away when the curve stops or the clip changes. The fields the fixed phase writes
// leave Material_Live alone, so a server or a rollback never writes it.
@(test)
material_live_curves_give_the_meshes_of_a_rig_their_look_in_the_render_phase :: proc(t:^testing.T) {
    assets:host.Assets;app:=host.App{assets=&assets,allocator=context.allocator};defer host.app_content_destroy(&app)
    face_id,plain_id:=base.Asset_Id{0x7a,1},base.Asset_Id{0x7a,2}
    frames:=[]lib.Keyframe{{time=0},{time=.5,value={1,0,0,0},interpolation=.Step},
        {time=1,value={2,0,0,0},interpolation=.Step}}
    glow:=[]lib.Keyframe{{time=0},{time=1,value={4,2,0,0}}}
    rough:=[]lib.Keyframe{{time=0,value={.5,0,0,0}},{time=1,value={.5,0,0,0}}}
    if !timeline_content(t,&app,face_id,{
        {"@field/Material_Live.1.frame",.Float,frames},
        {"@field/Material_Live.*.emission",.Vector,glow},
        {"@field/Material_Live.roughness",.Float,rough},
        {"@field/Material_Live.32.frame",.Float,frames}, // past the slots a mesh may have: written nowhere
    }) {return}
    if !timeline_content(t,&app,plain_id,{{"",.Position,rough}}) {return}
    w:Clip_Test
    defer clip_test_destroy(&w)
    if !clip_test_init(t,&w,&app) {return}
    face:=timeline_named(&w,"face")
    animation:=ANIMATION_DEFAULT;animation.asset,animation.loop,animation.fade=face_id,false,0
    core.add(&w.animations,face,animation)
    test_world_settle(&w.w)
    core.hierarchy_settle(&w.hierarchy,&w.parents,&w.entities)
    for _ in 0..<3 {clip_tick(&w,.3)}
    time,_,_,_:=animation_progress(core.ref(&w.playback),face)
    testing.expectf(t,time>.5 && time<1,"between the keys of its frames: %v",time)
    testing.expect(t,w.problems.count==0 && core.count(&w.lives)==0,"the fixed phase writes no look")
    cache:Skin_Runtime;defer skin_runtime_free(&cache)
    meshes:=[2]core.Entity{core.create(&w.entities),core.create(&w.entities)}
    instances:[2]Skin_Instance
    state:=constraint_playing(core.ref(&w.playback),face)
    draw :: proc(w:^Clip_Test,cache:^Skin_Runtime,instances:^[2]Skin_Instance,meshes:[2]core.Entity,
        state:^Playing,app:^host.App,problems:^core.Problems) {
        for mesh,i in meshes {
            material_curves_apply(cache,&instances[i],&w.lives,mesh,2,core.ref(&w.playback),state,{},app,problems)
        }
        test_world_settle(&w.w)
    }
    value :: proc(w:^Clip_Test,mesh:core.Entity,slot:int,name:string) -> (found:[4]f32,ok:bool) {
        live:=core.get(&w.lives,mesh) or_return
        at:=erender.material_value_find(&live,slot,base.name_hash(name))
        return live.values[at] if at>=0 else {},at>=0
    }
    draw(&w,&cache,&instances,meshes,state,&app,w.problems)
    for mesh in meshes {
        live,_:=core.get(&w.lives,mesh)
        frame,framed:=value(&w,mesh,1,"frame")
        testing.expectf(t,framed && frame==[4]f32{1,0,0,0},"slot 1 shows the frame its keys step to: %v",frame)
        _,unslotted:=value(&w,mesh,0,"frame")
        lit,lit_ok:=value(&w,mesh,0,"emission");lit_too,lit_too_ok:=value(&w,mesh,1,"emission")
        testing.expectf(t,!unslotted && lit_ok && lit_too_ok && lit==lit_too && abs(lit.x-4*time)<1e-4 &&
            abs(lit.y-2*time)<1e-4,"every slot glows as its Vector curve: %v",lit)
        surface,surface_ok:=value(&w,mesh,0,"roughness")
        testing.expect(t,surface_ok && surface==[4]f32{.5,0,0,0},"an unslotted value is of slot 0")
        testing.expect_value(t,live.count,4)
    }
    testing.expect(t,core.problem_find(w.problems,face,"animation.material_field")!=nil,
        "a field past the slots is a problem of the rig")
    // A curve that stops takes its values away, and the component with the last of them.
    for &curve in state.curves {curve.weight=0}
    draw(&w,&cache,&instances,meshes,state,&app,w.problems)
    testing.expect(t,!core.has(&w.lives,meshes[0]) && !core.has(&w.lives,meshes[1]))
    clip_tick(&w,.05)
    draw(&w,&cache,&instances,meshes,state,&app,w.problems)
    testing.expect(t,core.has(&w.lives,meshes[0]) && core.has(&w.lives,meshes[1]),"they play again")
    // A clip without them takes them away, and so does the change on the mesh of the rig alone.
    core.edit(&w.animations,face).asset=plain_id
    clip_tick(&w,.05)
    draw(&w,&cache,&instances,meshes,state,&app,w.problems)
    testing.expect(t,!core.has(&w.lives,meshes[0]) && !core.has(&w.lives,meshes[1]),"the new clip has no look")
    for code in ([3]string{"animation.field_component","animation.field_path","animation.field_type"}) {
        testing.expectf(t,core.problem_find(w.problems,face,code)==nil,"the fields leave Material_Live alone: %s",code)
    }
}

@(test)
a_material_live_field_names_a_slot_and_a_value :: proc(t:^testing.T) {
    Case :: struct {field:string,slot:int,parameter:string,ok:bool}
    cases:=[]Case{
        {"emission",0,"emission",true},{"1.frame",1,"frame",true},{"*.emission",-1,"emission",true},
        {"7.base_color",7,"base_color",true},{"12.frame",12,"frame",true},{"31.frame",31,"frame",true},
        {field="32.frame"},{field="255.frame"},{field=""},{field=".frame"},{field="1."},{field="a.frame"},
        {field="1.a.b"},{field="*."},{field="-1.frame"},
    }
    for c in cases {
        slot,parameter,ok:=material_field(c.field)
        testing.expectf(t,ok==c.ok && (!ok || slot==c.slot && parameter==c.parameter),"%q: %d %q %v",c.field,slot,parameter,ok)
    }
}

// A prop plays its clip alone, without a stack; an additive clip a command plays over the clip of
// an entity without a .character makes its stack and plays in its first slot.
@(test)
an_additive_clip_over_an_entity_without_a_character_plays_in_the_first_slot_of_its_stack :: proc(t:^testing.T) {
    assets:host.Assets
    app:=host.App{assets=&assets,allocator=context.allocator}
    defer host.app_content_destroy(&app)
    w:Clip_Test
    defer clip_test_destroy(&w)
    if !clip_test_init(t,&w,&app) {return}
    primary,gesture:=base.Asset_Id{8,11},base.Asset_Id{8,12}
    if !timeline_content(t,&app,primary,{{"",.Position,{{time=1,value={2,0,0,0}}}}},name="idle") {return}
    if !timeline_content(t,&app,gesture,{{"",.Position,{{time=0},{time=1,value={0,4,0,0}}}}},
        name="rise") {return}
    prop,actor:=timeline_named(&w,"prop"),timeline_named(&w,"actor")
    for e in ([2]core.Entity{prop,actor}) {
        animation:=ANIMATION_DEFAULT;animation.asset=primary
        core.add(&w.animations,e,animation)
    }
    test_world_settle(&w.w)
    core.hierarchy_settle(&w.hierarchy,&w.parents,&w.entities)
    play_clip(&w.requests,actor,"rise",asset=gesture,additive=true,weight=.5,fade=0,speed=2)
    clip_tick(&w)
    plain,layered:=constraint_playing(core.ref(&w.playback),prop),constraint_playing(core.ref(&w.playback),actor)
    if !testing.expect(t,plain!=nil && layered!=nil) {return}
    testing.expect(t,plain.stack==nil,"a prop makes no stack")
    if !testing.expect(t,layered.stack!=nil && layered.stack.slots==1) {return}
    testing.expect(t,layered.stack.clips[0].active && layered.stack.clips[0].additive)
    testing.expect_value(t,playing_pose(layered,.Local)[0].position,[3]f32{2,1,0})
    started:=false
    for event in w.events.items {
        started ||= event.kind==.Started && event.clip==base.name_hash("rise") &&
            event.animation==gesture && event.group==1
    }
    testing.expect(t,started && w.problems.count==0,"the clip tells it started, of its .anim, in slot 0")
}

// Each slot of the stack of a .character plays its own: a clip a command plays in a layer, of any
// .anim, or an action, which takes the slot from the clip there and tells it interrupted it.
// Actions that end in the same tick each chain their next clip in their own slot.
@(test)
each_slot_of_a_stack_plays_its_own_clip_or_action :: proc(t:^testing.T) {
    assets:host.Assets
    app:=host.App{assets=&assets,allocator=context.allocator}
    defer {host.app_content_destroy(&app);test_registry_free(&assets)}
    w:Clip_Test
    defer clip_test_destroy(&w)
    if !clip_test_init(t,&w,&app) {return}
    primary,swing,character:=base.Asset_Id{9,1},base.Asset_Id{9,2},base.Asset_Id{9,3}
    waves:=[4]base.Asset_Id{{9,4},{9,5},{9,6},{9,7}}
    if !timeline_content(t,&app,primary,{{"",.Position,{{time=1,value={2,0,0,0}}}}},name="idle") {return}
    if !timeline_content(t,&app,swing,{{"",.Position,{{time=0},{time=.5,value={0,1,0,0}}}}},
        name="swing") {return}
    for id,i in waves {
        if !timeline_content(t,&app,id,{{"",.Position,{{time=0},{time=1,value={0,0,f32(i+1),0}}}}},
            name="wave") {return}
    }
    test_character_register(&assets,character)
    names:=[4]string{"a","b","c","d"}
    layers:[4]Stack_Layer
    for &layer,i in layers {layer=STACK_LAYER_DEFAULT;base.text_set(layer.name[:],names[i])}
    definitions:[2]Action_Definition
    for &definition,i in definitions {
        definition=ACTION_DEFINITION_DEFAULT;definition.animation=swing
        base.text_set(definition.name[:],"swing_a" if i==0 else "swing_b")
        base.text_set(definition.clip[:],"swing");base.text_set(definition.layer[:],names[i])
    }
    test_character_seed(&w.shared.characters,character,{info={animation=primary},
        actions={layers=layers[:],actions=definitions[:]}})
    e:=timeline_named(&w,"actor")
    animation:=ANIMATION_DEFAULT;animation.asset=character
    core.add(&w.animations,e,animation)
    test_world_settle(&w.w)
    core.hierarchy_settle(&w.hierarchy,&w.parents,&w.entities)
    // A wave of another .anim in each layer: four sources besides those of the set play at once.
    for id,i in waves {play_clip(&w.requests,e,"wave",asset=id,layer=names[i],fade=0)}
    clip_tick(&w,.1)
    state:=constraint_playing(core.ref(&w.playback),e)
    if !testing.expect(t,state!=nil && state.stack!=nil) {return}
    started:[4]bool
    for event in w.events.items {
        slot:=int(event.group)-2
        if event.kind==.Started && event.clip==base.name_hash("wave") && slot>=0 && slot<4 {
            started[slot]=event.animation==waves[slot]
        }
    }
    testing.expectf(t,w.problems.count==0 && started==[4]bool{true,true,true,true},
        "each layer plays the wave of its .anim: %v, %d problems",started,w.problems.count)
    testing.expect_value(t,len(source_ids(core.ref(&w.shared.libraries),state)),6)
    // The actions take their slots from the waves there, which they interrupt.
    play(&w.requests,e,"swing_a",next_clip="swing")
    play(&w.requests,e,"swing_b",next_clip="swing")
    clip_tick(&w,.1)
    testing.expect(t,core.has(&w.played,e) && !core.has(&w.clips,e))
    interrupted:=0
    for event in w.events.items {
        if event.kind==.Interrupted && event.clip==base.name_hash("wave") {interrupted+=1}
    }
    clips:=&state.stack.clips
    testing.expect(t,interrupted==2 && !clips[1].active && !clips[2].active && clips[3].active &&
        clips[4].active,"two actions interrupt the waves of their slots, the others play on")
    // Both end in one tick and chain their next clip each in its slot, the tick after.
    ended,chained:[2]int
    for tick_index in 1..=12 {
        clear(&w.events.items)
        clip_tick(&w,.1)
        for event in w.events.items {
            for name,i in ([2]string{"swing_a","swing_b"}) {
                if event.kind==.Ended && event.action==base.name_hash(name) {ended[i]=tick_index}
            }
            slot:=int(event.group)-2
            if event.kind==.Started && event.action==0 && event.clip==base.name_hash("swing") &&
                slot>=0 && slot<2 && event.animation==swing {chained[slot]=tick_index}
        }
    }
    testing.expectf(t,ended[0]>0 && ended[0]==ended[1] && chained==[2]int{ended[0]+1,ended[0]+1},
        "ended %v, chained %v",ended,chained)
    testing.expect_value(t,w.problems.count,0)
}

@(test)
a_clip_delivers_more_than_sixteen_markers_in_one_tick :: proc(t:^testing.T) {
    assets:host.Assets
    app:=host.App{assets=&assets,allocator=context.allocator}
    defer host.app_content_destroy(&app)
    id:=base.Asset_Id{0x71,0x37}
    markers:[64]asset.Animation_Marker_Desc
    for &marker,i in markers {marker={time=f32(i+1)/128,name="burst"}}
    keys:=[]lib.Keyframe{{time=0},{time=1,value={1,0,0,0}}}
    if !timeline_content(t,&app,id,{{"",.Position,keys}},markers[:]) {return}
    w:Clip_Test
    defer clip_test_destroy(&w)
    if !clip_test_init(t,&w,&app) {return}
    root:=timeline_named(&w,"root")
    animation:=ANIMATION_DEFAULT
    animation.asset=id
    core.add(&w.animations,root,animation)
    test_world_settle(&w.w)
    clip_tick(&w,dt=.5)
    fired:=0
    for event in w.events.items {if event.kind==.Marker && event.entity==root {fired+=1}}
    testing.expect_value(t,fired,len(markers))
    testing.expect_value(t,w.problems.count,0)
}

@(private="file")
Told :: struct {kind:Animation_Event_Kind,name:string}

// The names in order of the markers and spans told in the last tick, and what else, for a failure to say.
@(private="file")
told_check :: proc(t:^testing.T,w:^Clip_Test,entity:core.Entity,label:string,want:[]Told) {
    names:=[?]string{"a","b","c","end","walk","talk"}
    got:=make([dynamic]Told,context.temp_allocator)
    for event in w.events.items {
        if event.entity!=entity {continue}
        name:=""
        for one in names {if event.name==base.name_hash(one) {name=one}}
        append(&got,Told{event.kind,name})
    }
    same:=len(got)==len(want)
    if same {for one,i in want {same&&=got[i]==one}}
    testing.expectf(t,same,"%s: told %v, not %v",label,got,want)
    clear(&w.events.items)
}

// A seek passes over what is on its way in silence, or tells all of it in the order it passes it,
// and the clip goes on from there telling nothing twice. The spans of a clip that plays by itself
// are told as those of an action: entered and left once, also by a clip that is stopped inside.
@(test)
a_seek_tells_the_markers_and_spans_it_passes_only_when_asked :: proc(t:^testing.T) {
    assets:host.Assets
    app:=host.App{assets=&assets,allocator=context.allocator}
    defer host.app_content_destroy(&app)
    id:=base.Asset_Id{0x71,0x38}
    keys:=[]lib.Keyframe{{time=0},{time=4,value={1,0,0,0}}}
    if !timeline_content(t,&app,id,{{"",.Position,keys}},{{.5,"a",0,""},{1,"walk",1,""},{1.5,"b",0,""},{2,"c",0,""},{2,"talk",1.5,""},{4,"end",0,""}}) {return}
    M,B,E :: Animation_Event_Kind.Marker,Animation_Event_Kind.Span_Begin,Animation_Event_Kind.Span_End
    Started :: Told{.Started,""}
    // Each case starts the clip, plays it to `from`, and seeks in the next tick, of a hundredth of a second.
    Case :: struct {name:string,from,to:f32,fire,paused,loop:bool,want,after:[]Told}
    cases:=[]Case{
        {"silent",.25,3,false,false,false,{},{{E,"talk"}}},
        {"in order",.25,3,true,false,false,{{M,"a"},{B,"walk"},{M,"b"},{E,"walk"},{B,"talk"},{M,"c"}},{{E,"talk"}}},
        {"to a marker, told once",.25,1.5,true,false,false,{{M,"a"},{B,"walk"},{M,"b"}},{{E,"walk"},{B,"talk"},{M,"c"}}},
        {"silent to a marker, which starts there",.25,1.5,false,false,false,{{M,"b"}},{{E,"walk"},{B,"talk"},{M,"c"}}},
        {"paused",.25,3,true,true,false,{{M,"a"},{B,"walk"},{M,"b"},{E,"walk"},{B,"talk"},{M,"c"}},{}},
        {"to the end",.25,4,true,false,false,{{M,"a"},{B,"walk"},{M,"b"},{E,"walk"},{B,"talk"},{M,"c"},{E,"talk"},{M,"end"},{.Ended,""}},{}},
        {"past the end",3.75,90,true,false,false,{{M,"end"},{.Ended,""}},{}},
        {"backwards",3,.75,true,false,false,{{E,"talk"},{B,"walk"},{M,"c"},{M,"b"},{E,"walk"}},{{B,"walk"},{M,"b"}}},
        {"backwards, silent",3,.75,false,false,false,{},{{B,"walk"},{M,"b"}}},
        {"of a loop, without going around",.25,3,true,false,true,{{M,"a"},{B,"walk"},{M,"b"},{E,"walk"},{B,"talk"},{M,"c"}},{{E,"talk"}}},
    }
    for c in cases {
        w:Clip_Test
        defer clip_test_destroy(&w)
        if !clip_test_init(t,&w,&app) {return}
        root:=timeline_named(&w,"root")
        animation:=ANIMATION_DEFAULT
        animation.asset,animation.loop=id,c.loop
        core.add(&w.animations,root,animation)
        test_world_settle(&w.w)
        clip_tick(&w,c.from)
        clear(&w.events.items)
        if c.paused {animation_command(&w.requests,root,.Pause)}
        animation_command(&w.requests,root,.Seek,c.to,fire_events=c.fire)
        clip_tick(&w,.01)
        for event in w.events.items {testing.expectf(t,event.time!=.5 || event.fraction==0,"%s: what a seek passes comes at the start of the tick",c.name)}
        told_check(t,&w,root,c.name,c.want)
        clip_tick(&w,.875)
        told_check(t,&w,root,c.name,c.after)
        testing.expect_value(t,w.problems.count,0)
    }

    // Played by itself, over the base or in its place, a clip tells its spans; stopped inside, it leaves them.
    for over in ([2]bool{false,true}) {
        w:Clip_Test
        defer clip_test_destroy(&w)
        if !clip_test_init(t,&w,&app) {return}
        root:=timeline_named(&w,"root")
        animation:=ANIMATION_DEFAULT
        animation.asset,animation.loop,animation.playing=id,false,false
        core.add(&w.animations,root,animation)
        test_world_settle(&w.w)
        clip_tick(&w,.01)
        play_clip(&w.requests,root,"open",fade=0,additive=over,at=1.25)
        clip_tick(&w,.125)
        told_check(t,&w,root,"it starts inside a span",{Started,{B,"walk"}})
        clip_tick(&w,.75)
        told_check(t,&w,root,"it goes on",{{M,"b"},{E,"walk"},{B,"talk"},{M,"c"}})
        animation_command(&w.requests,root,.Seek,2.5)
        clip_tick(&w,.125)
        told_check(t,&w,root,"sought within it",{})
        animation_command(&w.requests,root,.Seek,.25,fire_events=true)
        animation_command(&w.requests,root,.Pause)
        clip_tick(&w,.125)
        told_check(t,&w,root,"rewound",{{E,"talk"},{B,"walk"},{M,"c"},{M,"b"},{E,"walk"},{M,"a"}})
        animation_command(&w.requests,root,.Seek,1.25,fire_events=true)
        clip_tick(&w,.125)
        told_check(t,&w,root,"and on again",{{M,"a"},{B,"walk"}})
        animation_command(&w.requests,root,.Stop)
        clip_tick(&w,.125)
        told_check(t,&w,root,"stopped inside",{{E,"walk"},{.Interrupted,""}})
        testing.expect_value(t,w.problems.count,0)
    }

    // Only a seek tells what it passes.
    w:Clip_Test
    defer clip_test_destroy(&w)
    if !clip_test_init(t,&w,&app) {return}
    animation_command(&w.requests,timeline_named(&w,"root"),.Play,fire_events=true)
    testing.expect_value(t,len(w.requests.timeline.items),0)
}

// However many markers a skipped clip has, and however they are placed, each is told once.
@(test)
a_skipped_clip_loses_none_of_its_markers :: proc(t:^testing.T) {
    assets:host.Assets
    app:=host.App{assets=&assets,allocator=context.allocator}
    defer host.app_content_destroy(&app)
    id:=base.Asset_Id{0x71,0x39}
    COUNT :: 300
    markers:[COUNT]asset.Animation_Marker_Desc
    for &marker,i in markers {marker={time=59 if i>=COUNT-40 else 60*f32(i*i)/(COUNT*COUNT)*.9,name="burst"}}
    keys:=[]lib.Keyframe{{time=0},{time=60,value={1,0,0,0}}}
    if !timeline_content(t,&app,id,{{"",.Position,keys}},markers[:]) {return}
    w:Clip_Test
    defer clip_test_destroy(&w)
    if !clip_test_init(t,&w,&app) {return}
    root:=timeline_named(&w,"root")
    animation:=ANIMATION_DEFAULT
    animation.asset,animation.loop=id,false
    core.add(&w.animations,root,animation)
    test_world_settle(&w.w)
    animation_command(&w.requests,root,.Seek,60,fire_events=true)
    clip_tick(&w,dt=.01)
    fired,last:=0,f32(0)
    for event in w.events.items {
        if event.kind!=.Marker {continue}
        fired+=1
        testing.expect(t,event.time>=last)
        last=event.time
    }
    testing.expect_value(t,fired,COUNT)
    testing.expect_value(t,w.problems.count,0)
}

// Deliver only the last replicated row. A join at a marker must not replay it. The following
// tick crosses the next marker through the ordinary cue and field systems.
@(test)
standalone_clips_replicate_the_clock_and_drive_the_remote_timeline :: proc(t:^testing.T) {
    assets:host.Assets
    app:=host.App{assets=&assets,allocator=context.allocator}
    defer host.app_content_destroy(&app)
    id:=base.Asset_Id{0x71,0x39}
    keys:=[]lib.Keyframe{{time=0},{time=1,value={4,0,0,0}}}
    if !timeline_content(t,&app,id,{{"",.Position,keys},{"@field/Timeline_Lamp.time",.Float,keys}},
        {{time=.25,name="old"},{time=.5,name="old"},{time=.75,name="click"}}) {return}
    server,client:Clip_Test
    defer clip_test_destroy(&server)
    defer clip_test_destroy(&client)
    if !clip_test_init(t,&server,&app) || !clip_test_init(t,&client,&app) {return}
    animation:=ANIMATION_DEFAULT
    animation.asset,animation.playing=id,false
    door,copy:=clip_actor(&server,animation),clip_actor(&client,animation)
    core.add(&client.remotes,copy,core.Remote{})
    core.add(&client.lamps,copy,Timeline_Lamp{})
    server.time.tick=20
    play_clip(&server.requests,door,"open",loop=false,fade=.125)
    clip_tick(&server)
    row,ok:=core.get(&server.clips,door)
    if !testing.expect(t,ok && row.serial==1 && row.asset==id && row.clip==base.name_hash("open") &&
        row.start_tick==20 && row.start_time==.25 && row.fade==.125 && row.flags=={.Playing}) {return}
    core.add(&client.clips,copy,row)
    test_world_settle(&client.w)
    client.time.tick=21
    clip_tick(&client)
    at,_:=core.get(&client.transforms,copy)
    lamp,_:=core.get(&client.lamps,copy)
    testing.expect(t,at.position.x==2 && lamp.time==2 && count(&client.events,.Marker)==0)
    clear(&client.events.items)
    animation_command(&client.requests,copy,.Stop)
    clip_tick(&client)
    lamp,_=core.get(&client.lamps,copy)
    testing.expect(t,lamp.time==3 && count(&client.events,.Marker)==1)
    cues:Cue_World
    if !test_world_init(t,&cues) {return}
    defer test_world_destroy(&cues)
    cue:Marker_Cue
    base.text_set(cue.marker[:],"click")
    base.text_set(cue.cue.channel[:],"spark")
    core.add(&cues.cues,copy,cue)
    core.table_settle(&cues.cues,&client.entities)
    animation_cues(core.read(&client.animations),core.ref(&client.events),{},
        core.ref(&client.shared.characters),core.read(&cues.cues),&cues.index,
        core.read(&client.transforms),core.read(&client.parents),core.read(&client.worlds),
        &cues.sounds,&cues.births,client.time,client.problems)
    testing.expect(t,len(cues.births.items)==1 && cues.births.items[0].by==copy)

    Case :: struct {command:Timeline_Command,seek:Maybe(f32),delay:u64,at:f32,flags:Clip_Played_Flags}
    for c,i in ([]Case{
        {.Pause,nil,4,.25,{}},{.Seek,.5,3,.5,{}},{.Resume,nil,1,1,{.Playing}},
        {.Stop,nil,3,0,{.Stop}},
    }) {
        animation_command(&server.requests,door,c.command,time=c.seek)
        clip_tick(&server)
        next,_:=core.get(&server.clips,door)
        testing.expect(t,next.serial==u32(i+2) && next.flags==c.flags)
        core.edit(&client.clips,copy)^=next
        client.time.tick=next.start_tick+c.delay
        clip_tick(&client)
        progress,found:=animation_progress_now(core.ref(&client.playback),copy)
        testing.expectf(t,found && progress.time==c.at && progress.playing==(.Playing in c.flags),
            "%v at %v",c,progress)
    }
    core.edit(&client.clips,copy)^=row
    clip_tick(&client)
    testing.expect(t,!animation_playing(core.ref(&client.playback),copy),"an old play stays stopped")
    testing.expect(t,client.problems.count==0 && server.problems.count==0)
}

@(test)
late_clips_wrap_clamp_and_chain_in_either_direction_without_a_prefab :: proc(t:^testing.T) {
    directory:=base.test_folder(t,"clip-replicas")
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    id:=base.Asset_Id{0x71,0x40}
    keys:=[]lib.Keyframe{{time=0},{time=1,value={4,0,0,0}}}
    next:=[]lib.Keyframe{{time=0},{time=2,value={8,0,0,0}}}
    clips:=[]asset.Animation_Clip_Desc{
        {name="open",tracks={{property=.Position,keys=keys}}},
        {name="close",tracks={{property=.Position,keys=next}}},
    }
    if !testing.expect_value(t,asset.animation_save(fmt.tprintf("%s/door.anim",directory),&types,
        {id=id,clips=clips}),asset.Error.None) {return}
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=directory})) {return}
    defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    defer host.app_content_destroy(&app)
    Case :: struct {speed:f32,loop:bool,chain:string,delay:u64,clip:string,at:f32,ended:bool}
    for c in ([]Case{
        {-1,false,"",1,"open",.5,false},{-1,false,"",8,"open",0,true},
        {2,true,"",4,"open",.5,false},{-1,true,"",4,"open",.75,false},
        {1,false,"close",5,"close",.5,false},{-1,false,"close",5,"close",1.5,false},
        {1,false,"close",20,"close",2,true},
    }) {
        w:Clip_Test
        defer clip_test_destroy(&w)
        if !clip_test_init(t,&w,&app) {return}
        animation:=ANIMATION_DEFAULT
        animation.asset,animation.playing=id,false
        door:=clip_actor(&w,animation)
        if c.speed==1 && c.chain!="" {
            play(&w.requests,door,"open",next_clip=c.chain)
        } else {
            play_clip(&w.requests,door,"open",loop=c.loop,speed=c.speed,next_clip=c.chain)
        }
        clip_tick(&w)
        row,ok:=core.get(&w.clips,door)
        if !testing.expect(t,ok && row.speed==c.speed && (.Loop in row.flags)==c.loop) {return}
        replica:=timeline_named(&w,"replica")
        core.add(&w.remotes,replica,core.Remote{})
        core.add(&w.clips,replica,row)
        test_world_settle(&w.w)
        w.time.tick=row.start_tick+c.delay
        clip_tick(&w)
        state:=constraint_playing(core.ref(&w.playback),replica)
        if !testing.expect(t,state!=nil) {return}
        testing.expectf(t,state.time==c.at && state.selection.clip==base.name_hash(c.clip) &&
            state.ended==c.ended && w.problems.count==0,"%v got %v at %v, ended %v",
            c,state.selection,state.time,state.ended)
    }
}

// A replica is sampled at the tick it is shown at, as its pose, so a command it sees as it happens
// tells there what it told on its owner, its first instant included, and keeps the time of its owner
// at that tick. Who joins later goes where the clock is without a word.
@(test)
a_replica_tells_a_fresh_command_at_the_tick_it_is_shown_and_a_late_one_never :: proc(t:^testing.T) {
    assets:host.Assets
    app:=host.App{assets=&assets,allocator=context.allocator}
    defer host.app_content_destroy(&app)
    id:=base.Asset_Id{0x71,0x41}
    keys:=[]lib.Keyframe{{time=0},{time=2,value={4,0,0,0}}}
    if !timeline_content(t,&app,id,{{"",.Position,keys}},{{time=0,name="start"},{time=.09,name="step"},{time=1.5,name="far"}}) {return}
    DT :: f32(1)/64
    Case :: struct {
        name:string,
        ahead:u64, // ticks the client runs past the owner's when it hears the command
        behind:u16, // ticks it shows the entity behind its own
        loop:bool,
        told:int, // markers in the tick it hears it
        part:bool, // it hangs from what is shown behind
    }
    for c in ([]Case{
        {"a part of what is shown as it happens",20,20,false,1,true},
        {"shown as it happens",20,20,false,1,false},
        {"looping",20,20,true,1,false},
        {"between two states",20,17,false,1,false},
        {"past a marker",20,10,false,2,false},
        {"predicted, a round trip ahead",8,0,false,2,false},
        {"joined later",80,20,false,0,false},
        {"joined later, looping",80,20,true,0,false},
    }) {
        server,client:Clip_Test
        defer clip_test_destroy(&server)
        defer clip_test_destroy(&client)
        if !clip_test_init(t,&server,&app) || !clip_test_init(t,&client,&app) {return}
        animation:=ANIMATION_DEFAULT
        animation.asset,animation.playing=id,false
        door,copy:=clip_actor(&server,animation),clip_actor(&client,animation)
        core.add(&client.remotes,copy,core.Remote{})
        shown_at:=copy
        if c.part {
            shown_at=timeline_named(&client,"mount")
            core.add(&client.parents,copy,core.Parent{entity=shown_at})
        }
        core.add(&client.shown,shown_at,core.Pose_Target{follow=true,behind=c.behind,rotation=1,scale=1})
        server.time.tick=100
        play_clip(&server.requests,door,"open",loop=c.loop)
        clip_tick(&server,DT)
        testing.expect_value(t,count(&server.events,.Marker),1)
        row,ok:=core.get(&server.clips,door)
        if !testing.expect(t,ok) {return}
        core.add(&client.clips,copy,row)
        test_world_settle(&client.w)
        client.time.tick=100+c.ahead
        shown:=100+c.ahead-u64(c.behind)
        for server.time.tick<=shown {clip_tick(&server,DT)}
        total:=0
        for i in 0..<12 {
            clear(&client.events.items)
            clip_tick(&client,DT)
            told:=count(&client.events,.Marker)
            total+=told
            if i==0 {testing.expectf(t,told==c.told,"%s: %d markers, not %d",c.name,told,c.told)}
            a,_:=animation_progress_now(core.ref(&server.playback),door)
            b,_:=animation_progress_now(core.ref(&client.playback),copy)
            testing.expectf(t,abs(a.time-b.time)<1e-4 && b.playing,"%s, tick %d: at %v, its owner at %v",c.name,i,b.time,a.time)
            clip_tick(&server,DT)
        }
        testing.expectf(t,total==(c.told==0?0:2),"%s: %d markers in all",c.name,total)
        // Paused and resumed it tells nothing again, and restarted it does.
        follow :: proc(server,client:^Clip_Test,door,copy:core.Entity,behind:u16) -> int {
            client.time.tick=server.time.tick+u64(behind)
            clip_tick(server,DT)
            core.edit(&client.clips,copy)^=core.at(&server.clips,0)
            clear(&client.events.items)
            clip_tick(client,DT)
            return count(&client.events,.Marker)
        }
        animation_command(&server.requests,door,.Pause)
        testing.expect_value(t,follow(&server,&client,door,copy,c.behind),0)
        animation_command(&server.requests,door,.Resume)
        testing.expect_value(t,follow(&server,&client,door,copy,c.behind),0)
        play_clip(&server.requests,door,"open",loop=c.loop,restart=true)
        testing.expectf(t,follow(&server,&client,door,copy,c.behind)==1,"%s: restarted",c.name)
        animation_command(&server.requests,door,.Stop)
        testing.expect_value(t,follow(&server,&client,door,copy,c.behind),0)
        play_clip(&server.requests,door,"open",loop=c.loop)
        testing.expectf(t,follow(&server,&client,door,copy,c.behind)==1,"%s: played after a stop",c.name)
        testing.expect(t,client.problems.count==0 && server.problems.count==0)
    }
}
