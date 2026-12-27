package animation_editor

import "core:fmt"
import "core:math/linalg"
import "core:strings"
import "mirai:asset"
import "mirai:core"
import "mirai:editor"
import "mirai:editor/api"
import "mirai:host"
import "mirai:platform"
import lib "mirai:std/anim"
import "mirai:std/base"
import mm "mirai:std/math"
import "mirai:std/serial"
import anim "plugins:animation/runtime"

// What a character should be able to do.
Setup_Want :: enum u8 {Locomotion,Look,Foot_Ik,Hand_Ik,Gestures}
Setup_Wants :: bit_set[Setup_Want]
SETUP_ALL :: Setup_Wants{.Locomotion,.Look,.Foot_Ik,.Hand_Ik,.Gestures}
Setup_Status :: enum u8 {Ready,Partial,Missing,Skipped}

SETUP_GESTURES :: anim.CALIBRATE_GESTURES
SETUP_CLIPS :: anim.MATCH_CLIPS+SETUP_GESTURES
Setup_Speed :: struct {clip:[64]u8 `mirai:"text"`,speed:f32 `mirai:"unit=m/s,label=Above 0"`}
Setup_Rate :: struct {
    clip:[64]u8 `mirai:"text"`,
    min_rate:f32 `mirai:"min=0,label=Above 0"`,
    max_rate:f32 `mirai:"min=0,label=At least min_rate"`,
}
Setup_Bias :: struct {clip:[64]u8 `mirai:"text"`,bias:f32 `mirai:"label=Negative favors the clip, positive keeps it for when nothing else fits"`}

Setup_Params :: struct {
    entity:editor.Api_Entity_Text `mirai:"text,entity,optional,label=The rig: the entity with the skinned mesh, whose Animation gets the .character. Or skeleton"`,
    skeleton:base.Asset_Id `mirai:"optional,label=The .skeleton instead of id: only writes the .character and returns it, with library"`,
    library:base.Asset_Id `mirai:"optional,label=The .anim with its clips; empty takes what id plays, else the only .anim of the project that moves the skeleton"`,
    clips:[SETUP_CLIPS][64]u8 `mirai:"text,optional,label=The clips of the library to classify by name; omitted is all of them"`,
    speeds:[anim.MATCH_CLIPS]Setup_Speed `mirai:"optional,label=The m/s a locomotion clip travels at instead of the one measured from its feet"`,
    rates:[anim.MATCH_CLIPS]Setup_Rate `mirai:"optional,label=The least and most share of its own speed a locomotion clip plays at, in place of min_rate and max_rate: a set authored slower than it is played (a crouch), or a jog kept from beating a sprint"`,
    min_rate:f32 `mirai:"optional,min=0,label=The least share of its own speed a locomotion clip plays at to follow the body; omitted is the default of a .character"`,
    max_rate:f32 `mirai:"optional,min=0,label=The most share of its own speed a locomotion clip plays at, at least min_rate"`,
    trajectory_direction:f32 `mirai:"optional,min=0,label=Weight of where the body faces along its trajectory; 0 for a body that never turns, as one that walks sideways"`,
    landing_marker:[64]u8 `mirai:"text,optional,label=The marker of first contact on the clips that land (a jump), played to reach it when the body lands; omitted is the default of a .character, empty plays no landing"`,
    landing_rates:[2]f32 `mirai:"optional,min=0,label=The least and most rate a clip plays at to reach its landing marker when the body lands; omitted is the default of a .character"`,
    spans:[anim.MATCH_SPANS]anim.Match_Span `mirai:"optional,label=Rules over the rows of the locomotion clips inside their spans of each name: Exclude (never searched, left at once), Block (never searched, played on into) or Keep (searched, and played through without a search leaving it)"`,
    biases:[anim.MATCH_CLIPS]Setup_Bias `mirai:"optional,label=What the rows of a locomotion clip cost more in a search"`,
    extras:[lib.MATCH_EXTRAS]anim.Match_Extra `mirai:"optional,label=Points the search matches besides the feet: the tip of a bone, offset in its frame (a sword's tip along the hand), by weight"`,
    libraries:[anim.MATCH_LIBRARIES]anim.Match_Library `mirai:"optional,label=The .anim Animation.library swaps in (a weapon's set), whose databases are built ahead; no_mirror plays its mirrored clips as they were made"`,
    want:Setup_Wants `mirai:"optional,label=Locomotion (the clips told apart by name: idle and walk to sprint walk, a fall or air loop falls, jump and land enter falling and walking, swim and fly; the physics plugin moves it); Look (head); Foot_Ik (grounding); Hand_Ik (reach); Gestures (actions that play each clip that is not locomotion over the upper body or one arm). Omitted is all of them"`,
    folder:[1024]u8 `mirai:"text,optional,label=Folder of the .character; empty puts it by the clips"`,
    name:[64]u8 `mirai:"text,optional,label=Name of the .character; empty takes the skeleton's"`,
    replace:bool `mirai:"optional,label=Overwrites the .character of a previous setup"`,
    dry_run:bool `mirai:"optional,label=Plans and answers without writing"`,
}
Setup_Asset_Result :: struct {kind,path:string,asset:base.Asset_Id,replaced:bool}
Setup_Capability_Result :: struct {want:Setup_Want,status:Setup_Status,detail:string,fix:string `mirai:"label=How to make it Ready"`}
// A locomotion clip: the Locomotion_Mode it serves; entry: it starts that mode; told: its
// speed came from speeds; rates: its own from rates.
Setup_Match_Clip_Result :: struct {clip,mode:string,entry,loop:bool,speed:f32 `mirai:"unit=m/s"`,told:bool `mirai:"optional"`,rates:[2]f32 `mirai:"optional"`}
Setup_Clips_Result :: struct {locomotion:[]Setup_Match_Clip_Result,gestures:[]string}
Setup_Result :: struct {
    id:base.Entity_Id `mirai:"optional"`,skeleton:base.Asset_Id `mirai:"optional"`,dry_run:bool `mirai:"optional"`,body:string `mirai:"label=stored or detected"`,
    library:base.Asset_Id `mirai:"label=The .anim whose clips it plays"`,
    assets:[]Setup_Asset_Result,capabilities:[]Setup_Capability_Result,clips:Setup_Clips_Result,
}

@(private)
setup_register :: proc(s:^editor.Session) {
    defaults:=Setup_Params{want=SETUP_ALL}
    editor.api_method_register(s,{params=type_info_of(Setup_Params),result=type_info_of(Setup_Result),name="animation.character.setup",summary="Makes a character move: writes the .character of each capability from its skeleton's body and its clips (the locomotion of its clips, which its Character of the physics plugin drives, its gestures, and the modifiers of the intents of animation.request), sets it as its Animation.asset, and says how ready each is. One step of undo.",defaults=&defaults,run=setup})
}

@(private)
Setup_Clip :: struct {name:string,class:anim.Clip_Class,mode:u16,loop:bool,speed,duration:f32,told:bool,rates:[2]f32}
@(private)
Setup_Clips :: struct {all:[dynamic]Setup_Clip,locomotion:[dynamic]Setup_Clip,gestures:[dynamic]string}

// The .anim of the project whose bone tracks all name bones of the skeleton.
@(private)
setup_libraries :: proc(s:^editor.Session,skeleton:asset.Skeleton_View) -> []^asset.Registry_File {
    found:=make([dynamic]^asset.Registry_File,context.temp_allocator)
    for &record in s.app.assets.registry.files {
        if record.kind!=asset.KIND_ANIMATION {continue}
        file:asset.Asset
        if host.assets_file(s.app.assets,record.id,asset.KIND_ANIMATION,&file)!=.None {continue}
        defer asset.asset_close(&file)
        view,error:=asset.animation_view(&file,&s.app.assets.types)
        if error!=.None {continue}
        if tracks,strange:=clip_strange_track(view,skeleton);tracks>0 && strange=="" {append(&found,&record)}
    }
    return found[:]
}

// The clips of the library, or those p names, by class and by how fast they travel (measured, or
// told in p.speeds). Without a walking clip by name, loops that stand or travel walk; gestures are
// the clips that stay in place and are none of those. A clip of the library that cannot be sampled
// is left out; one that p names fails.
@(private)
setup_clips :: proc(call:^api.Call,animation:asset.Animation_View,skeleton:asset.Skeleton_View,p:^Setup_Params) -> (clips:Setup_Clips,ok:bool) {
    clips.all=make([dynamic]Setup_Clip,context.temp_allocator)
    clips.locomotion=make([dynamic]Setup_Clip,context.temp_allocator)
    clips.gestures=make([dynamic]string,context.temp_allocator)
    find :: proc(animation:asset.Animation_View,name:string) -> int {
        for &clip,i in animation.clips {if base.text_get(clip.name[:])==name {return i}}
        return -1
    }
    indices:=make([dynamic]int,context.temp_allocator)
    named,_:=api.params_array_count(call,"clips")
    for i in 0..<min(named,SETUP_CLIPS) {
        name:=base.text_get(p.clips[i][:])
        index:=find(animation,name)
        if index<0 {authoring_failure(call,fmt.tprintf("clips[%d]",i),"Missing_Clip","a clip of the library",name,"The library has no clip of that name",fix="Name clips of the library; animation.clip.inspect lists them");return}
        for other in indices {if other==index {authoring_failure(call,fmt.tprintf("clips[%d]",i),"Duplicate","each clip once",name,"The clip is named twice",fix="Name each clip once");return}}
        append(&indices,index)
    }
    if named==0 {for _,i in animation.clips {append(&indices,i)}}
    told,_:=api.params_array_count(call,"speeds")
    told=min(told,len(p.speeds))
    for &value,i in p.speeds[:told] {
        name:=base.text_get(value.clip[:])
        index:=find(animation,name)
        listed:=false
        for other in indices {listed ||= other==index}
        if !listed {authoring_failure(call,fmt.tprintf("speeds[%d].clip",i),"Missing_Clip","a clip of the library that is classified",name,"The speed names a clip that is not classified",fix="Name a clip of the library, and of clips when it is given");return}
        if !(value.speed>0) {authoring_failure(call,fmt.tprintf("speeds[%d].speed",i),"Invalid_Speed","a speed above 0 m/s",fmt.tprintf("%v",value.speed),"A clip travels at a positive speed",fix="Pass the m/s the clip covers, or leave the clip out of speeds to measure it");return}
    }
    rated,_:=api.params_array_count(call,"rates")
    rated=min(rated,len(p.rates))
    for &value,i in p.rates[:rated] {
        name:=base.text_get(value.clip[:])
        index:=find(animation,name)
        listed:=false
        for other in indices {listed ||= other==index}
        if !listed {authoring_failure(call,fmt.tprintf("rates[%d].clip",i),"Missing_Clip","a clip of the library that is classified",name,"The rates name a clip that is not classified",fix="Name a clip of the library, and of clips when it is given");return}
        for &other in p.rates[:i] {if base.text_get(other.clip[:])==name {authoring_failure(call,fmt.tprintf("rates[%d].clip",i),"Duplicate","each clip once",name,"The clip has rates twice",fix="Give each clip its rates once");return}}
        if !(value.min_rate>0) || !(value.min_rate<=value.max_rate) {authoring_failure(call,fmt.tprintf("rates[%d].min_rate",i),"Invalid_Rate","0 < min_rate <= max_rate",fmt.tprintf("min_rate %v, max_rate %v",value.min_rate,value.max_rate),"A clip plays between a positive least and a greater most share of its speed",fix="Pass min_rate above 0 and max_rate at least min_rate; 1 plays the clip at its own speed");return}
    }
    for index in indices {
        clip:=&animation.clips[index]
        name:=base.text_get(clip.name[:])
        sampled,sampled_ok:=clip_sample(call,animation,index,skeleton,30,.Auto)
        if !sampled_ok {
            if named>0 {return}
            call.failed=false;call.error={};continue
        }
        metrics,measured:=clip_measure(sampled.rig,sampled.frames,nil)
        if !measured {
            if named>0 {authoring_failure(call,"clips","Unmeasured","clips that compose on the skeleton",name,"The clip could not be measured",fix="Leave it out of clips");return}
            continue
        }
        class,loop:=anim.clip_class(name)
        value:=Setup_Clip{name=name,class=class,loop=loop,speed=linalg.length(metrics.travel),duration=metrics.duration}
        for &speed in p.speeds[:told] {if base.text_get(speed.clip[:])==name {value.speed,value.told=speed.speed,true}}
        for &rate in p.rates[:rated] {if base.text_get(rate.clip[:])==name {value.rates={rate.min_rate,rate.max_rate}}}
        if class==.None && !sampled.frames.loop {value.loop=false}
        append(&clips.all,value)
    }
    walking:=false
    for value in clips.all {if value.class==.Walking {walking=true}}
    for &value in clips.all {if !walking && value.class==.None && value.loop && (value.speed<.15 || value.speed>=.4) {value.class=.Walking}}
    for value in clips.all {
        has :: proc(name:string,words:[]string) -> bool {
            lower:=strings.to_lower(name,context.temp_allocator)
            for word in words {if strings.contains(lower,word) {return true}}
            return false
        }
        if value.class==.None && value.speed<.3 && value.duration<=8 && !has(value.name,{"death","die","hit","crouch"}) {append(&clips.gestures,value.name)}
    }
    return clips,true
}

// Names of clips, the first few of a long list: "a, b, c and 12 more".
@(private)
setup_names :: proc(names:[]string,shown:=8) -> string {
    b:=strings.builder_make(context.temp_allocator)
    for name,i in names[:min(len(names),shown)] {if i>0 {strings.write_string(&b,", ")};strings.write_string(&b,name)}
    if len(names)>shown {fmt.sbprintf(&b," and %d more",len(names)-shown)}
    return strings.to_string(b)
}

@(private)
Setup_File :: struct {kind,extension,path:string,id:base.Asset_Id,replaced:bool,doc:asset.Document,bytes:[]u8}

@(private)
setup :: proc(s:^editor.Session,call:^api.Call) {
    p:=api.call_params(call,Setup_Params)
    if !authoring_editable(s,call) {return}
    want:=p.want if authoring_field_present(call,"want") else SETUP_ALL
    if (p.entity[0]!=0)==(p.skeleton!={}) {authoring_failure(call,"entity","Exclusive_Reference","exactly one of entity or skeleton","both" if p.entity[0]!=0 else "neither","Setup needs the rig or its skeleton",fix="Pass id of the rig to assign the assets to it, or skeleton with library to only write them");return}
    // With the rig: its skeleton and what it plays. With a skeleton alone, no entity changes.
    w:core.World_Ref;e:core.Entity
    rigged:=p.entity[0]!=0
    skeleton_id:=p.skeleton
    animation:=anim.ANIMATION_DEFAULT
    if rigged {
        ok:bool
        w,e,ok=subject(s,call,p.entity[:]);if !ok {return}
        e=pose_owner(s,w,e)
        skeleton_id=rig_skeleton(s,w,e)
        if skeleton_id=={} {authoring_failure(call,"entity","Missing_Skeleton","an entity that shows a skinned mesh","none","A character needs a skeleton",fix="Pass the id of the rig: the entity with the Mesh_Renderer of a skinned mesh");return}
        if value,present:=editor.entity_get(w,e,anim.Animation);present {animation=value}
    }
    skeleton_file,library_file:Authoring_File;defer asset.asset_close(&skeleton_file.file);defer asset.asset_close(&library_file.file)
    skeleton,opened:=authoring_skeleton_open(s,call,skeleton_id,&skeleton_file);if !opened {return}
    body,detected,found:=anim.calibrate_body(skeleton,call.allocator)
    if !found {authoring_failure(call,"skeleton","Invalid_Skeleton","a rest pose that composes","detection failed","The body of the skeleton could not be found");return}
    body_source:="detected" if detected else "stored"
    library:=p.library
    if library=={} {library=animation.library}
    if library=={} && animation.asset!={} {
        source,found:=program_source(s,call,animation.asset);if !found {return}
        library=source
    }
    if library=={} {
        found:=setup_libraries(s,skeleton)
        if len(found)==0 {authoring_failure(call,"library","Required","the .anim with the clips of the character","none","The character has no clips",fix="Pass library: an .anim asset with idle, walk and gesture clips");return}
        if len(found)>1 {
            paths:=make([]string,len(found),context.temp_allocator)
            for record,i in found {paths[i]=record.path}
            authoring_failure(call,"library","Ambiguous","the .anim with the clips of the character",fmt.tprintf("%d move the skeleton: %s",len(found),setup_names(paths)),"Several .anim move the skeleton",fix="Pass library: one of them");return
        }
        library=found[0].id
    }
    clips_view,loaded:=authoring_clip_open(s,call,library,&library_file);if !loaded {return}
    clips,classified:=setup_clips(call,clips_view,skeleton,p);if !classified {return}
    Capability :: struct {status:Setup_Status,detail,fix:string}
    capabilities:[Setup_Want]Capability
    for &value,which in capabilities {value.status=.Skipped if which not_in want else .Missing}
    say :: proc(capability:^Capability,status:Setup_Status,detail,fix:string) {capability^={status,detail,fix}}
    parts:anim.Calibrate_Parts
    if .Look in want {parts+={.Look}}
    if .Hand_Ik in want {parts+={.Hand_Ik}}
    if .Foot_Ik in want {parts+={.Foot_Ik}}
    calibrated,taken:=anim.calibrate_pose(skeleton,body,parts,call.allocator)
    if taken!=nil {authoring_failure(call,"skeleton","Out_Of_Memory","memory for the modifiers of the body","allocation failed","The body could not be calibrated",api.SERVER_ERROR);return}
    if .Look in want {
        if calibrated.look {say(&capabilities[.Look],.Ready,"the head turns toward a target, off until asked","")
        } else {say(&capabilities[.Look],.Missing,"the body has no head","Set it with skeleton.body.set")}
    }
    if .Hand_Ik in want {
        switch calibrated.arms {
        case 2: say(&capabilities[.Hand_Ik],.Ready,"each hand reaches a target with its arm, off until asked","")
        case 1: say(&capabilities[.Hand_Ik],.Partial,"one arm of the body is incomplete","Set shoulder, elbow and hand of both arms with skeleton.body.set")
        case: say(&capabilities[.Hand_Ik],.Missing,"the body has no complete arm","Set shoulder, elbow and hand with skeleton.body.set")
        }
    }
    if .Foot_Ik in want {
        if calibrated.feet {say(&capabilities[.Foot_Ik],.Ready,"the feet stand on the ground under them, with physics colliders","")
        } else {say(&capabilities[.Foot_Ik],.Missing,"the body has no pelvis or not both legs","Set pelvis, and hip, knee and foot of both legs with skeleton.body.set")}
    }
    pose:=calibrated.pose

    // Locomotion: the clips by mode, which the Character of the body drives; the warping stretches
    // the stride of a walk to the speed of the body.
    locomotion:=false
    rates:=[2]f32{anim.MATCH_INFO_DEFAULT.min_rate,anim.MATCH_INFO_DEFAULT.max_rate}
    if .Locomotion in want {
        modes:=anim.locomotion_modes(s.info)
        if len(modes)==0 {locomotion_modes_failure(call,"want");return}
        modeless:=make([dynamic]string,context.temp_allocator)
        for value in clips.all {
            if value.class==.None {continue}
            classes:=anim.CLIP_CLASS_MODES;mode,known:=anim.locomotion_mode_value(modes,classes[value.class])
            if !known {append(&modeless,value.name);continue}
            clip:=value;clip.mode=mode;append(&clips.locomotion,clip)
        }
        if len(clips.locomotion)>anim.MATCH_CLIPS {
            authoring_failure(call,"clips","Capacity",fmt.tprintf("at most %d locomotion clips",anim.MATCH_CLIPS),fmt.tprintf("%d: %s",len(clips.locomotion),setup_locomotion_detail(clips.locomotion[:],modes,3)),"The library has more locomotion clips than a .character takes",fix=fmt.tprintf("Pass clips: the at most %d idle, walk, run, jump, fall, swim or fly clips the character uses, and its gestures",anim.MATCH_CLIPS))
            return
        }
        told,_:=api.params_array_count(call,"speeds")
        for &value,i in p.speeds[:min(told,len(p.speeds))] {
            name:=base.text_get(value.clip[:])
            found:=false
            for clip in clips.locomotion {found ||= clip.name==name}
            if !found {authoring_failure(call,fmt.tprintf("speeds[%d].clip",i),"Not_Locomotion","a locomotion clip",name,"Only the locomotion clips have a speed",fix="Leave it out of speeds, or rename the clip so that its words say how it moves (idle, walk, run, jump, fall, swim, fly)");return}
        }
        rated,_:=api.params_array_count(call,"rates")
        for &value,i in p.rates[:min(rated,len(p.rates))] {
            name:=base.text_get(value.clip[:])
            found:=false
            for clip in clips.locomotion {found ||= clip.name==name}
            if !found {authoring_failure(call,fmt.tprintf("rates[%d].clip",i),"Not_Locomotion","a locomotion clip",name,"Only the locomotion clips have rates",fix="Leave it out of rates, or rename the clip so that its words say how it moves (idle, walk, run, jump, fall, swim, fly)");return}
        }
        if authoring_field_present(call,"min_rate") {rates[0]=p.min_rate}
        if authoring_field_present(call,"max_rate") {rates[1]=p.max_rate}
        if !(rates[0]>0) || !(rates[0]<=rates[1]) {authoring_failure(call,"min_rate","Invalid_Rate","0 < min_rate <= max_rate",fmt.tprintf("min_rate %v, max_rate %v",rates[0],rates[1]),"A clip plays between a positive least and a greater most share of its speed",fix="Pass min_rate above 0 and max_rate at least min_rate; 1 plays a clip at its own speed");return}
        if authoring_field_present(call,"landing_rates") && !(p.landing_rates[0]>0 && p.landing_rates[0]<=p.landing_rates[1]) {
            authoring_failure(call,"landing_rates","Invalid_Rate","0 < landing_rates[0] <= landing_rates[1]",fmt.tprintf("%v",p.landing_rates),"A clip reaches its landing marker between a positive least and a greater most rate",fix="Pass [least, most] with least above 0, as [0.5, 2]");return
        }
        still,moving:=false,false
        for value in clips.locomotion {if value.class==.Walking && value.loop {if value.speed<anim.CALIBRATE_STATIONARY_SPEED {still=true} else {moving=true}}}
        detail:=setup_locomotion_detail(clips.locomotion[:],modes)
        if len(modeless)>0 {detail=fmt.tprintf("%s; left out, the project has no mode for them: %s",detail,setup_names(modeless[:]))}
        switch {
        case !anim.calibrate_mapped(body,.Foot_L,.Foot_R,.Pelvis): say(&capabilities[.Locomotion],.Missing,"the body has no pelvis or feet to match","Set pelvis and feet with skeleton.body.set")
        case !still && !moving: say(&capabilities[.Locomotion],.Missing,"no looping clip stands or walks","Add looping idle and walk clips to the library, or make one loop with animation.clip.edit Make_Loop")
        case:
            locomotion=true
            fix:="" if still && moving else "Add a looping walk clip to the library" if still else "Add a looping idle clip to the library"
            say(&capabilities[.Locomotion],.Ready if fix=="" else .Partial,detail,fix)
        }
    }
    folder:=base.text_get(p.folder[:])
    if folder=="" {
        record,_:=asset.registry_find(&s.app.assets.registry,library)
        folder=strings.clone(record.path,call.allocator)
        if at:=strings.last_index_byte(folder,'/');at>=0 {folder=folder[:at]} else {folder=""}
    }
    name:=base.text_get(p.name[:])
    if name=="" {
        record,_:=asset.registry_find(&s.app.assets.registry,skeleton_id)
        name=record.path
        if at:=strings.last_index_byte(name,'/');at>=0 {name=name[at+1:]}
        if at:=strings.last_index_byte(name,'.');at>0 {name=name[:at]}
        if name=="" {name="character"}
    }
    relative:=fmt.aprintf("%s/%s.character",folder,name,allocator=call.allocator) if folder!="" else fmt.aprintf("%s.character",name,allocator=call.allocator)
    file:=Setup_File{kind="Character",extension=".character",path=editor.scene_file(s,relative,call.allocator)}
    if existing,read:=editor.file_read(s,file.path);read {
        if !p.replace {authoring_failure(call,"replace","Already_Exists","a new file, or replace true",relative,"A previous setup left this file",fix="Pass replace true to overwrite it, or another name or folder");return}
        if header,error:=asset.header_read(existing);error==.None {file.id=header.id}
        file.replaced=true
    }
    if file.id=={} {rng:=base.rng_make(s.id_state~platform.clock_ns());file.id=base.asset_id_random(&rng);s.id_state=rng.state}
    set:=anim.character_set_make(library);set.pose=pose
    if locomotion {
        info:=&set.match.info
        anim.calibrate_locomotion(info)
        info.min_rate,info.max_rate=rates[0],rates[1]
        if authoring_field_present(call,"trajectory_direction") {info.trajectory_direction=p.trajectory_direction}
        if authoring_field_present(call,"landing_marker") {info.landing_marker=p.landing_marker}
        if authoring_field_present(call,"landing_rates") {info.landing_rates=p.landing_rates}
        sources:=make([dynamic]anim.Match_Source,call.allocator)
        for clip in clips.locomotion {
            entry:=anim.clip_class_entry(clip.class,clip.loop)
            source:=anim.Match_Source{modes=u32(1)<<clip.mode,loop=clip.loop,entry=entry,speed=clip.speed if clip.told else 0,min_rate=clip.rates[0],max_rate=clip.rates[1]};base.text_set(source.clip[:],clip.name)
            append(&sources,source)
        }
        biased,_:=api.params_array_count(call,"biases")
        for &value,i in p.biases[:min(biased,len(p.biases))] {
            name:=base.text_get(value.clip[:]);found:=false
            for &source in sources {if base.text_get(source.clip[:])==name {source.bias,found=value.bias,true}}
            if !found {authoring_failure(call,fmt.tprintf("biases[%d].clip",i),"Not_Locomotion","a locomotion clip",name,"Only the locomotion clips have a bias",fix="Name a locomotion clip, or leave it out of biases");return}
            if !finite(value.bias) {authoring_failure(call,fmt.tprintf("biases[%d].bias",i),"Invalid_Bias","a finite bias",fmt.tprintf("%v",value.bias),"A bias is a finite cost",fix="Pass a negative bias to favor the clip, a positive one to keep it for when nothing else fits");return}
        }
        set.match.clips=sources[:]
        span_count,_:=api.params_array_count(call,"spans")
        set.match.spans=p.spans[:min(span_count,anim.MATCH_SPANS)]
        if !anim.match_spans_check(set.match.spans) {authoring_failure(call,"spans","Invalid_Span","spans each named, of a kind, and one rule per name","an invalid span","A span rule is invalid",fix="Name each span, give it the kind Exclude, Block or Keep, and give a name one rule");return}
        extra_count,_:=api.params_array_count(call,"extras")
        for &extra,i in p.extras[:min(extra_count,len(p.extras))] {
            name:=base.text_get(extra.bone[:]);found:=false
            for &bone in skeleton.bones {if base.text_get(bone.name[:])==name {found=true}}
            if !found {authoring_failure(call,fmt.tprintf("extras[%d].bone",i),"Missing_Bone","a bone of the skeleton",name,"The point is on a bone the skeleton does not have",fix="Name a bone of the skeleton (animation.asset.inspect lists them)");return}
            if !finite(extra.offset.x) || !finite(extra.offset.y) || !finite(extra.offset.z) || !(extra.weight>=0) || !finite(extra.weight) {authoring_failure(call,fmt.tprintf("extras[%d]",i),"Invalid_Extra","a finite offset and a weight of at least 0",fmt.tprintf("offset %v, weight %v",extra.offset,extra.weight),"The point is not measurable",fix="Pass the offset in m in the frame of the bone and a weight of at least 0");return}
            info.extras[i]=extra
        }
        library_count,_:=api.params_array_count(call,"libraries")
        set.match.libraries=p.libraries[:min(library_count,anim.MATCH_LIBRARIES)]
        for library,i in set.match.libraries {
            if library.animation=={} {authoring_failure(call,fmt.tprintf("libraries[%d].animation",i),"Required","an .anim","none","A library names its .anim",fix="Pass the .anim a weapon's set swaps into Animation.library");return}
            for other in set.match.libraries[:i] {if other.animation==library.animation {authoring_failure(call,fmt.tprintf("libraries[%d].animation",i),"Duplicate","each .anim once","twice","The library is listed twice",fix="List each .anim once");return}}
        }
        anim.calibrate_warp(body,&set.motion.warp)
    }
    if .Gestures in want {
        if len(clips.gestures)>SETUP_GESTURES {
            authoring_failure(call,"clips","Capacity",fmt.tprintf("at most %d gestures",SETUP_GESTURES),fmt.tprintf("%d: %s",len(clips.gestures),setup_names(clips.gestures[:])),"The library has more gestures than a .character takes",fix=fmt.tprintf("Pass clips with the locomotion and at most %d gestures the character uses, or leave Gestures out of want",SETUP_GESTURES))
            return
        }
        actions,spined,no_room:=anim.calibrate_gestures(skeleton,body,clips.gestures[:],call.allocator)
        if no_room!=nil {authoring_failure(call,"clips","Out_Of_Memory","memory for the gestures","allocation failed","The gestures could not be laid out",api.SERVER_ERROR);return}
        if len(clips.gestures)==0 {say(&capabilities[.Gestures],.Missing,"no clip of the library is a gesture","Add gesture clips that stay in place (wave, point, nod)")
        } else if !spined {say(&capabilities[.Gestures],.Missing,"the body has no spine to play gestures over","Set pelvis and neck with skeleton.body.set")
        } else {
            set.actions=actions
            say(&capabilities[.Gestures],.Ready,fmt.tprintf("%d gestures over the upper body or one arm",len(clips.gestures)),"")
        }
    }
    // A document outgrows the scratch of a request.
    if anim.character_document(&file.doc,&s.app.assets.types,file.id,set,context.temp_allocator)!=.None {authoring_failure(call,"clips","Invalid_Character","clips of the library with names shorter than 64 bytes","refused","The .character could not be built",api.SERVER_ERROR);return}
    defer asset.document_destroy(&file.doc)
    bytes:serial.Writer;serial.writer_init(&bytes,4096,context.temp_allocator)
    if asset.document_write(&file.doc,&bytes)!=.None {authoring_failure(call,file.kind,"Serialization","a valid document","refused","The .character could not be serialized",api.SERVER_ERROR);return}
    file.bytes=serial.writer_bytes(&bytes)
    dry_run:=authoring_dry_run(call)
    if !dry_run {
        // One step of undo for the file and the Animation of the rig; without a history only the
        // write.
        gesture:=s.edits!=nil
        if gesture && !editor.api_edit_begin(s,call,"Character setup") {return}
        if !editor.file_write(s,file.path,file.bytes,"Character setup") {
            authoring_failure(call,file.kind,"Write_Error","an asset write",file.path,"The .character could not be written",api.SERVER_ERROR)
            if gesture {editor.api_edit_end(s,call,false)}
            return
        }
        if rigged {
            animation.asset,animation.library=file.id,{}
            if locomotion {
                animation.clip={}
                animation.speed,animation.playing=1,true
                // The Character moves the body: the clips that carry a root play it in place.
                for &clip in clips_view.clips {if clip.root.translation || clip.root.rotation {animation.root_motion=.In_Place;break}}
            }
            core.add(core.world_table_of(w,anim.Animation),e,animation)
            core.world_settle(w)
        }
        if gesture && !editor.api_edit_end(s,call,true) {return}
    }
    // The answer is written after the library closes and the temporary memory goes: its texts are copies.
    r:=api.call_result(call,Setup_Result)
    if rigged {r.id=editor.api_entity_id(w,e)} else {r.skeleton=p.skeleton}
    r.dry_run,r.body,r.library=dry_run,body_source,library
    r.assets=make([]Setup_Asset_Result,1,call.allocator)
    r.assets[0]={file.kind,file.path,file.id,file.replaced}
    shown:=make([dynamic]Setup_Capability_Result,call.allocator)
    for &value,which in capabilities {
        if value.status!=.Skipped {append(&shown,Setup_Capability_Result{which,value.status,strings.clone(value.detail,call.allocator),strings.clone(value.fix,call.allocator)})}
    }
    r.capabilities=shown[:]
    modes:=anim.locomotion_modes(s.info)
    matched:=make([dynamic]Setup_Match_Clip_Result,call.allocator)
    for clip in clips.locomotion {
        mode,_:=anim.locomotion_mode_name(modes,clip.mode)
        append(&matched,Setup_Match_Clip_Result{clip=strings.clone(clip.name,call.allocator),mode=mode,entry=anim.clip_class_entry(clip.class,clip.loop),loop=clip.loop,speed=clip.speed,told=clip.told,rates=clip.rates[0]>0?{clip.rates[0],clip.rates[1]}:{}})
    }
    r.clips.locomotion=matched[:]
    if .Gestures in want {
        r.clips.gestures=make([]string,len(clips.gestures),call.allocator)
        for name,i in clips.gestures {r.clips.gestures[i]=strings.clone(name,call.allocator)}
    }
}

@(private)
locomotion_modes_failure :: proc(call:^api.Call,path:string) {
    authoring_failure(call,path,"Missing_Plugin","the Locomotion_Mode of the physics plugin","none","The project has no locomotion modes for motion matching",fix="Add the physics plugin to the project: its Character tells the .match the mode it moves in; or leave Locomotion out of want")
}
@(private)
locomotion_mode_names :: proc(modes:[]core.Name_Info) -> string {
    names:=make([dynamic]string,context.temp_allocator)
    for mode in modes {append(&names,mode.name)}
    return fmt.tprintf("Locomotion modes: %s",strings.join(names[:],", ",context.temp_allocator))
}
// The clips of each mode, its entries marked: walking: Idle, Walk; falling: Fall, Jump (entry).
// With shown, the count of each mode and its first clips.
@(private)
setup_locomotion_detail :: proc(clips:[]Setup_Clip,modes:[]core.Name_Info,shown:=max(int)) -> string {
    b:=strings.builder_make(context.temp_allocator)
    for mode in modes {
        count:=0
        for clip in clips {
            if i64(clip.mode)!=mode.value {continue}
            if count==0 {fmt.sbprintf(&b,"%s%s: ","; " if strings.builder_len(b)>0 else "",strings.to_lower(mode.name,context.temp_allocator))}
            count+=1
            if count>shown {continue}
            if count>1 {strings.write_string(&b,", ")}
            fmt.sbprintf(&b,"%s%s",clip.name," (entry)" if anim.clip_class_entry(clip.class,clip.loop) else "")
        }
        if count>shown {fmt.sbprintf(&b," and %d more",count-shown)}
    }
    return strings.to_string(b)
}
