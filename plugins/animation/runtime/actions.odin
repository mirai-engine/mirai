package anim

import "core:mem"
import "mirai:asset"
import "mirai:core"
import "mirai:host"
import "mirai:std/base"
import lib "mirai:std/anim"
import mm "mirai:std/math"
import "base:runtime"

// What a .character plays over its base, its locomotion or the clip of its Animation: an ordered
// stack of layers, each over the ones before it, and the actions play asks for by name. A layer
// plays by itself a clip or a space of the set (aim offsets), over a branch of the body or all of
// it, replacing or adding; an action plays its clip once in a layer, or over the whole body when
// it names none. Its sections are spans of its clip it names; the other spans of its clip are its
// windows.
ACTION_CAPACITY :: 512
ACTION_ROWS :: 512
ACTION_PASSES :: 128
STACK_LAYERS :: 12
// Slot 0 is the whole body, where an action without a layer plays; slot n, layer n-1 of the set.
STACK_SLOTS :: STACK_LAYERS+1
STACK_PARAMETERS :: STACK_LAYERS*4 // a weight and up to three axes per authored layer

Suppressed_Layer :: enum u8 {Locomotion,Layers,Aim,Look,Grounding,IK,Blend_Spaces}
Layer_Suppression :: bit_set[Suppressed_Layer;u8]
SUPPRESSIBLE_LAYERS :: ACTION_HIDES+Layer_Suppression{.Locomotion,.IK}
// What an action over the whole body hides while it plays, unless it keeps it.
ACTION_HIDES :: Layer_Suppression{.Layers,.Blend_Spaces,.Aim,.Look,.Grounding}
@(private)
NO_SUPPRESSION :: [Suppressed_Layer]f32{.Locomotion=1,.Layers=1,.Aim=1,.Look=1,.Grounding=1,.IK=1,
    .Blend_Spaces=1}

Layer_Mode :: enum u8 {Override,Additive}
Action_Cancel_Policy :: enum u8 {Allow,Finish_Section,Deny}
// Where the clip of an action starts when play names no section: at its start, at the time the
// base clip is at, or at the phase of its markers.
Action_Entry :: enum u8 {Start,Keep_Time,Match_Phase}
// What the time of an action counts.
Action_Clock :: enum u8 {
    Own,   // its entity's own time (core.Own_Pace), as the rest of its animation: slowed with it
    World, // the time of the world: it plays at its speed while its entity is slowed or sped up, as a clip whose play rate makes up for the dilation
}
// What an action does where it would end (its exit, or the end of its last section): Once ends it,
// Loop plays the span it is in again from its start (the clip from 0 without sections) and Hold
// keeps its last pose. Looping and holding ones play until a stop or another action takes their slot.
Action_Wrap :: enum u8 {Once,Loop,Hold}
// What the root motion of an action does to the body of its entity. With physics, animation_physics
// moves its Character by it on every tick the action plays, as a layered move of this mix.
Action_Body_Move :: enum u8 {
    None,     // only the pose and animation_root_delta have it
    Additive, // added to the velocity the locomotion of the body drives toward, which keeps its gravity and ground
    Override, // replaces that velocity on every axis, without gravity or ground
}
// The root motion of a tick that the actions of an entity which move its body give it: translation
// in the space of the entity, by the share of the root each one has, mirrored and warped with the
// root. The largest contribution decides the movement and collision policy.
Body_Motion :: struct {translation:mm.Vec3,move:Action_Body_Move,vertical,no_collide:bool}

// A layer of the stack. The parameter of its name (set) is its weight; the axes of its space are
// parameters too.
Stack_Layer :: struct {
    name:[64]u8 `mirai:"text"`,
    over:[LAYER_BRANCHES]Layer_Branch `mirai:"optional"`, // the branches of the body it moves, each fading in over its depth; none: the whole pose
    mode:Layer_Mode `mirai:"optional"`,
    curves:Curve_Blend `mirai:"optional"`,
    mesh_space:bool `mirai:"optional"`,     // its rotations go in the space of the rig: Override keeps the turn its clip gives them whatever the base turns above, Additive turns them about the axes of the rig
    weight:f32 `mirai:"optional,min=0,max=1"`, // until set gives it another
    fade:f32 `mirai:"optional,min=0,unit=s"`,  // seconds its weight takes to follow, and of a change of what it plays
    clip:[64]u8 `mirai:"text,optional,names=clip"`,    // what it plays while no action does; empty: nothing
    animation:base.Asset_Id `mirai:"optional"`, // of the clip; empty is the set's
    space:[32]u8 `mirai:"text,optional,names=space"`,   // instead of clip: the space of the set (aim offsets, additive poses) its axes sample
    aim:bool `mirai:"optional"`, // Aim suppression group for this layer
    speed:f32 `mirai:"optional"`,
    loop:bool `mirai:"optional"`,
    sync:bool `mirai:"optional"`,           // its clip keeps the phase of the base, by markers when both have them
    reference:f32 `mirai:"optional,min=0,unit=s"`,   // Additive: seconds into the reference clip whose pose it adds over
    reference_clip:[64]u8 `mirai:"text,optional,names=clip"`,   // Additive: that clip; empty: the one that plays
}
STACK_LAYER_DEFAULT :: Stack_Layer{weight=1,fade=.2,speed=1,loop=true}

Action_Definition :: struct {
    name:[64]u8 `mirai:"text"`,
    clip:[64]u8 `mirai:"text,names=clip"`,
    layer:[64]u8 `mirai:"text,optional,names=layer"`, // the layer of the set it plays in; empty: the whole body
    root_motion:Root_Motion_Policy `mirai:"optional"`,
    fade_in,fade_out:f32 `mirai:"optional,min=0,unit=s"`, // seconds the pose blends from the one shown when it starts and when it ends; 0 cuts
    weight:f32 `mirai:"optional,min=0,max=1"`,
    speed:f32 `mirai:"optional,min=0"`,
    priority:i16 `mirai:"optional"`,
    cancel:Action_Cancel_Policy `mirai:"optional"`,
    animation:base.Asset_Id `mirai:"optional"`, // of the clip; empty is the set's
    clock:Action_Clock `mirai:"optional"`,
    body_move:Action_Body_Move `mirai:"optional"`, // with root_motion: its root motion moves the body of its entity
    body_vertical:bool `mirai:"optional"`,         // with body_move: along the up of the body too; otherwise only across it
    no_collide:bool `mirai:"optional"`, // ghost the capsule during this body move
    entry:Action_Entry `mirai:"optional"`,
    exit:f32 `mirai:"optional,min=0,max=1"`,       // share of its clip at which it ends; one with sections ends with the last
    exit_marker:[64]u8 `mirai:"text,optional,names=marker"`,    // or the marker of its clip at which it ends
    wrap:Action_Wrap `mirai:"optional"`,
    mask:[32]u8 `mirai:"text,optional,names=mask"`, // in a layer: the mask of the set whose branches it moves in place of those of the layer
    yields:bool `mirai:"optional"`, // in a layer: an action of the whole body hides it, as it hides what the layer plays by itself (the pose of what a hand holds)
    // Whole body only. Each group named here stays active unless a span suppresses it.
    keep_layers:Layer_Suppression `mirai:"optional"`,
}
ACTION_DEFINITION_DEFAULT :: Action_Definition{weight=1,speed=1,fade_in=.1,fade_out=.1,exit=1}
// A section of an action: the span of its clip of that name; next, the section it goes on to.
Action_Section :: struct {action:u16,name:[64]u8 `mirai:"text,names=span"`,next:i16}
Action_Span_Suppression :: struct {
    action:u16,
    span:[64]u8 `mirai:"text,names=span"`,
    suppress_layers:Layer_Suppression,
}
Action_Profile :: struct {
    layers:[]Stack_Layer,
    actions:[]Action_Definition,
    sections:[]Action_Section,
    span_suppressions:[]Action_Span_Suppression,
    masks:[]Mask_Branch,
}

// The layer of the set an action plays in: its index, -1 for the whole body, and false for a
// name the set does not have.
action_layer_find :: proc(profile:Action_Profile,name:[64]u8) -> (index:int,ok:bool) {
    if name[0]==0 {return -1,true}
    for layer,i in profile.layers {if layer.name==name {return i,true}}
    return -1,false
}

action_profile_check :: proc(profile:Action_Profile) -> bool {
    if len(profile.actions)>ACTION_CAPACITY || len(profile.layers)>STACK_LAYERS || len(profile.sections)>ACTION_ROWS {return false}
    if len(profile.span_suppressions)>ACTION_ROWS || len(profile.masks)>MASK_ROWS {return false}
    for &row,i in profile.masks {
        if !blend_text_valid(row.mask[:],false) || row.bone=={} || !profile_bone(row.bone) || !profile_weight(row.base) {return false}
        branches:=1
        for &other in profile.masks[:i] {if other.mask==row.mask {branches+=1}}
        if branches>MASK_BRANCHES {return false}
    }
    for &rule,i in profile.span_suppressions {
        if int(rule.action)>=len(profile.actions) || !blend_text_valid(rule.span[:],false) ||
            rule.suppress_layers=={} || rule.suppress_layers-SUPPRESSIBLE_LAYERS!={} {return false}
        for prior in profile.span_suppressions[:i] {
            if prior.action==rule.action && prior.span==rule.span {return false}
        }
    }
    for &layer,i in profile.layers {
        if !blend_text_valid(layer.name[:],false) || !blend_text_valid(layer.clip[:],true) || !blend_text_valid(layer.reference_clip[:],true) || !blend_text_valid(layer.space[:],true) || layer.mode>max(Layer_Mode) || layer.curves>max(Curve_Blend) || !profile_weight(layer.weight) {return false}
        for branch in layer.over {if !profile_bone(branch.bone) {return false}}
        for number in ([?]f32{layer.fade,layer.reference}) {if !finite(number) || number<0 {return false}}
        if !finite(layer.speed) || layer.clip[0]!=0 && layer.space[0]!=0 || layer.sync && layer.clip[0]==0 || layer.animation!={} && layer.clip[0]==0 {return false}
        for previous in profile.layers[:i] {if previous.name==layer.name {return false}}
    }
    for &value,i in profile.actions {
        if !blend_text_valid(value.name[:],false) || !blend_text_valid(value.clip[:],false) || !blend_text_valid(value.layer[:],true) || !blend_text_valid(value.exit_marker[:],true) || value.root_motion>max(Root_Motion_Policy) || value.cancel>max(Action_Cancel_Policy) || value.entry>max(Action_Entry) || value.wrap>max(Action_Wrap) || !profile_weight(value.weight) || !finite(value.speed) || value.speed<=0 || value.clock>max(Action_Clock) || value.body_move>max(Action_Body_Move) || !finite(value.exit) || value.exit<=0 || value.exit>1 {return false}
        layer,found:=action_layer_find(profile,value.layer)
        if value.mask[0]!=0 && (layer<0 || mask_over(profile.masks,value.mask)=={}) {return false}
        if value.yields && layer<0 {return false}
        if !found || value.keep_layers-(ACTION_HIDES if layer<0 else {})!={} {return false}
        if value.root_motion!=.None && layer>=0 && (layer_over(profile.layers[layer].over)!={} || profile.layers[layer].mode!=.Override) {return false}
        if value.body_move!=.None && value.root_motion==.None || (value.body_vertical || value.no_collide) && value.body_move==.None {return false}
        for number in ([?]f32{value.fade_in,value.fade_out}) {if !finite(number) || number<0 {return false}}
        for previous in profile.actions[:i] {if previous.name==value.name {return false}}
    }
    for &section,i in profile.sections {
        if int(section.action)>=len(profile.actions) || !blend_text_valid(section.name[:],false) || section.next< -1 || int(section.next)>=len(profile.sections) {return false}
        if section.next>=0 && profile.sections[section.next].action!=section.action {return false}
        for previous in profile.sections[:i] {if previous.action==section.action && previous.name==section.name {return false}}
    }
    return true
}
// The branches of the mask of that name; none for one the set does not have.
mask_over :: proc(masks:[]Mask_Branch,name:[32]u8) -> (hashed:Layer_Over) {
    count:=0
    for row in masks {
        if row.mask!=name || count==len(hashed) {continue}
        hashed[count]={bone_ref_hash(row.bone),row.depth,row.base};count+=1
    }
    return
}
// The branches of a layer as its asks carry them.
layer_over :: proc(over:[LAYER_BRANCHES]Layer_Branch) -> (hashed:Layer_Over) {
    for branch,i in over {if hash:=bone_ref_hash(branch.bone);hash!=0 {hashed[i]={hash,branch.depth,0}}}
    return
}
action_profile_free :: proc(profile:^Action_Profile,allocator:=context.allocator) {delete(profile.layers,allocator);delete(profile.actions,allocator);delete(profile.sections,allocator);delete(profile.span_suppressions,allocator);delete(profile.masks,allocator);profile^={}}
@(private)
action_profile_clone :: proc(source:Action_Profile,allocator:mem.Allocator) -> (profile:Action_Profile,ok:bool) {
    profile.layers,ok=rows_clone(source.layers,allocator);if !ok {action_profile_free(&profile,allocator);return {},false}
    profile.actions,ok=rows_clone(source.actions,allocator);if !ok {action_profile_free(&profile,allocator);return {},false}
    profile.sections,ok=rows_clone(source.sections,allocator);if !ok {action_profile_free(&profile,allocator);return {},false}
    profile.span_suppressions,ok=rows_clone(source.span_suppressions,allocator)
    if !ok {action_profile_free(&profile,allocator);return {},false}
    profile.masks,ok=rows_clone(source.masks,allocator);if !ok {action_profile_free(&profile,allocator);return {},false}
    return profile,true
}
// What play, play_at, stop and set ask of the animation of an entity; animation_sample serves them.
// driven: at is the seconds since the action started that play_at gives, gone to without telling
// what it passes with seek.
Play_Request :: struct {entity:core.Entity,serial:u64,stop,driven,seek:bool,at:f32,action,section:[64]u8 `mirai:"text"`,next_clip:u64}
Action_Identity :: struct {entity:core.Entity,name,serial:u64,slot:u8}
Value_Request :: struct {entity:core.Entity,name:u64,value:f32}

// Plays the action named name of the .character of entity, from section when
// one is given; for an entity whose Animation plays a plain .anim (a prop, a
// weapon), its clip of that name, once from its start, and stop stops it. An action that plays in the slot it takes gives way when name has at least its
// priority and its cancel policy allows it; otherwise the request is refused with a problem of
// the entity. Naming a section of the action while it plays moves it there instead. What happens
// to it arrives in Animation_Events.
play :: proc(requests:^Animation_Requests,entity:core.Entity,name:string,section:string="",
    next_clip:string="") -> (serial:u64) {
    if requests==nil {return 0}
    if entity==core.NONE || name=="" || len(name)>=64 || len(section)>=64 ||
        len(next_clip)>=CLIP_CAPACITY {core.refuse(&requests.plays);return 0}
    value:=Play_Request{entity=entity,next_clip=base.name_hash(next_clip) if next_clip!="" else 0}
    base.text_set(value.action[:],name)
    base.text_set(value.section[:],section)
    if section!="" {value.serial=play_current(requests,value,name)}
    return play_offer(requests,value)
}

@(private)
play_offer :: proc(requests:^Animation_Requests,request:Play_Request) -> u64 {
    value:=request
    if value.serial==0 {
        if requests.play_serial==max(u64) {core.refuse(&requests.plays);return 0}
        requests.play_serial+=1
        value.serial=requests.play_serial
    }
    count:=len(requests.plays.items)
    core.offer(&requests.plays,value)
    return value.serial if len(requests.plays.items)>count else 0
}

@(private)
action_requested_serial :: proc(requests:^Animation_Requests,entity:core.Entity,name:u64) -> u64 {
    for active in requests.playing {
        if active.entity==entity && active.name==name {return active.serial}
    }
    return 0
}

// Plays the action named name of the .character of entity where a timeline drives it: seconds after
// it started, at its speed. Asked on every tick it follows that time instead of its own clock, so a
// cutscene that pauses, seeks or is scrubbed shows the pose of its time; one that does not play
// starts there, from its start whatever its entry. seek goes there without telling what it passes,
// as a seek of a clip does; going back is a seek. While it is not asked it plays on by itself.
play_at :: proc(requests:^Animation_Requests,entity:core.Entity,name:string,seconds:f32,
    seek:=false) -> (serial:u64) {
    if requests==nil {return 0}
    if entity==core.NONE || name=="" || len(name)>=64 || !finite(seconds) || seconds<0 {
        core.refuse(&requests.plays)
        return 0
    }
    value:=Play_Request{entity=entity,driven=true,seek=seek,at=seconds}
    base.text_set(value.action[:],name)
    value.serial=play_current(requests,value,name)
    return play_offer(requests,value)
}

@(private)
play_current :: proc(requests:^Animation_Requests,request:Play_Request,name:string) -> u64 {
    value:=request
    value.serial=action_requested_serial(requests,value.entity,base.name_hash(name))
    for &queued in requests.plays.items {
        if queued.entity!=value.entity {continue}
        if queued.stop {
            if (queued.serial==0 || queued.serial==value.serial) &&
                (queued.action[0]==0 || queued.action==value.action) {value.serial=0}
        } else if queued.action==value.action {value.serial=queued.serial}
    }
    return value.serial
}

// With a serial, an action that ended or was replaced is already stopped.
stop :: proc(requests:^Animation_Requests,entity:core.Entity,name:string="",serial:u64=0) {
    if requests==nil {return}
    if entity==core.NONE || len(name)>=64 || serial==0 && name=="" {
        core.refuse(&requests.plays)
        return
    }
    value:=Play_Request{entity=entity,stop=true,serial=serial}
    base.text_set(value.action[:],name)
    core.offer(&requests.plays,value)
}
// A .character parameter stays until set again. Chooser filters read the raw value.
// Layers clamp weights to 0..1 and spaces clamp coordinates to their axis ranges.
set :: proc(requests:^Animation_Requests,entity:core.Entity,name:string,value:f32) {
    if requests==nil {return}
    if entity==core.NONE || name=="" || len(name)>=64 || !finite(value) {core.refuse(&requests.values);return}
    core.offer(&requests.values,Value_Request{entity,base.name_hash(name),value})
}
// Turns the head Look operation toward target, by weight, over LOOK_FADE;
// 0 lets go, from where it looks.
look :: proc(requests:^Animation_Requests,entity:core.Entity,target:Spatial_Target,weight:f32=1,name:string="@head") {
    if requests==nil {return}
    modifier(requests,{rig=entity,kind=.Look,target=target,weight=weight,fade=LOOK_FADE,enabled=weight>0,goal=true},name)
}
LOOK_FADE :: .25 // seconds

Action_Plan :: struct {
    asset:base.Asset_Id,revision:u64,profile:Action_Profile,
    animation:base.Asset_Id,           // of the clips of its set
    slots:[]u8,                 // by action: the slot it plays in
    layers:[STACK_LAYERS]Layer_Ask,    // by layer: what it asks for by itself, its clips named as its source names them
    layer_names:[STACK_LAYERS]u64,     // base.name_hash of the name of each layer: the parameter that is its weight
    names:[]Action_Names, // by action
    span_suppressions:[]u64,
    sections:[]u64,         // by section of the profile: base.name_hash of its name, the span of its clip
}
// The base.name_hash of the name, the clip and the exit marker (0: none) of an action, made once
// when its plan binds so that a tick compares names without hashing them.
Action_Names :: struct {name,clip,exit_marker:u64,over:Layer_Over}
Action_Playing :: struct {
    serial:u64,
    window_start,window_count:int,
    next_clip:u64,
    source:base.Asset_Id,
    action,section:i16,
    time:f32,
    active,starting,seeking,finishing,cancel_pending:bool,
    entering:bool,          // the next sample starts it at its section, from the span of its clip, and tells it
    late:f32,               // seconds of its clip it starts past its section: another end started it that much before
    generation:u32,         // of the clip for which its window room was prepared
    origin:f32,             // where its clip started, in origin_section
    origin_section:i16,
    elapsed:f32,            // seconds on the action's clock, before the clip speed
    driven,drive_seek:bool, // play_at asked it in this tick for drive seconds since it started
    drive:f32,
    player:lib.Player,
    from,to:f32,
    continuous:bool,
    speed,fade_out:f32,    // of its action, which a change of the actions asset does not take from a finishing slot
}
// heard: by slot, the tick of the last action Animation_Played told of an entity another end decides.
Action_State :: struct {
    entity:core.Entity,
    plan,content:i32,
    slots:[STACK_SLOTS]Action_Playing,
    heard,heard_serial,heard_section:[STACK_SLOTS]u64,
    heard_stop:[STACK_SLOTS]bool,
    seen:u64,
    retry:bool,
}
Action_Window :: struct {entity:core.Entity,slot:u8,name:u64} // zero name reserves a closed span
@(storage)
Action_Runtime :: struct {
    plans:[dynamic]Action_Plan,
    states:[dynamic]Action_State,
    windows:[dynamic]Action_Window,
    rows:[dynamic]i32,
    frame,serial:u64,
    animations_seen:core.Seen,
}
action_runtime_free :: proc(runtime:^Action_Runtime) {
    for &plan in runtime.plans {action_plan_free(&plan,runtime.plans.allocator)}
    delete(runtime.plans);delete(runtime.states);delete(runtime.windows);delete(runtime.rows)
    runtime^={}
}

// Plans are immutable for an asset revision. A history slot owns its own copies.
action_runtime_copy :: proc(dst,src:^Action_Runtime) -> bool {
    if dst==src {return true}
    if !program_array_reserve(&dst.states,len(src.states)) ||
        !program_array_reserve(&dst.windows,len(src.windows)) ||
        !program_array_reserve(&dst.rows,len(src.rows)) {return false}
    context.allocator=dst.plans.allocator if dst.plans.allocator.procedure!=nil else context.allocator
    find :: proc(plans:[]Action_Plan,plan:^Action_Plan,index:int) -> int {
        if index<len(plans) && plans[index].asset==plan.asset &&
            plans[index].revision==plan.revision {return index}
        for &known,i in plans {
            if known.asset==plan.asset && known.revision==plan.revision {return i}
        }
        return -1
    }
    // Stage all missing revisions before retiring or reordering any live plan.
    kept:=len(dst.plans)
    for &plan,i in src.plans {
        if find(dst.plans[:kept],&plan,i)>=0 {continue}
        next:Action_Plan
        if !core.value_copy(&next,&plan,type_info_of(Action_Plan)) ||
            append(&dst.plans,next)!=1 {
            action_plan_free(&next)
            for &added in dst.plans[kept:] {action_plan_free(&added)}
            base.truncate(&dst.plans,kept)
            return false
        }
    }
    for &plan,i in src.plans {
        found:=find(dst.plans[:],&plan,i)
        if found!=i {dst.plans[i],dst.plans[found]=dst.plans[found],dst.plans[i]}
    }
    for &old in dst.plans[len(src.plans):] {action_plan_free(&old)}
    base.truncate(&dst.plans,len(src.plans))
    if resize(&dst.states,len(src.states))!=nil ||
       resize(&dst.windows,len(src.windows))!=nil ||
       resize(&dst.rows,len(src.rows))!=nil {return false}
    copy(dst.states[:],src.states[:])
    copy(dst.windows[:],src.windows[:])
    copy(dst.rows[:],src.rows[:])
    dst.frame,dst.serial,dst.animations_seen=src.frame,src.serial,src.animations_seen
    return true
}

@(private)
action_plan_free :: proc(plan:^Action_Plan,allocator:=context.allocator) {
    action_profile_free(&plan.profile,allocator)
    delete(plan.slots,allocator);delete(plan.names,allocator);delete(plan.sections,allocator);delete(plan.span_suppressions,allocator)
    plan^={}
}

// A slot reserves its clip's spans together, so crossings never grow the pool.
@(private)
action_windows_size :: proc(runtime:^Action_Runtime,state:^Action_State,slot:^Action_Playing,
    count:int) -> bool {
    old:=slot.window_count
    if old==count {return true}
    end:=len(runtime.windows)
    at:=slot.window_start if old>0 else end
    size:=end-old+count
    if size>end && !program_array_resize(&runtime.windows,size) {return false}
    copy(runtime.windows[at+count:size],runtime.windows[at+old:end])
    if size<end {base.truncate(&runtime.windows,size)}
    for i:=at+count;i<size; {
        moved:=runtime.windows[i]
        owner:=&action_state(runtime,moved.entity).slots[moved.slot]
        owner.window_start=i
        i+=owner.window_count
    }
    slot.window_start,slot.window_count=at if count>0 else 0,count
    index:=u8(mem.ptr_sub(slot,&state.slots[0]))
    for i in old..<count {runtime.windows[at+i]={entity=state.entity,slot=index}}
    return true
}

@(private)
action_window_open :: proc(runtime:^Action_Runtime,slot:^Action_Playing,name:u64) -> bool {
    if slot.window_count==0 {return false}
    for &window in runtime.windows[slot.window_start:][:slot.window_count] {
        if window.name==name {return true}
    }
    return false
}

// An action started, stopped or moved to a section by the end that decides its entity: base.name_hash
// of its name and section, and the tick it was asked at. A replica takes it at the tick it is shown
// at (core.tick_shown), as its pose; one heard within CLIP_RECENT tells what it passed since.
Action_Started :: struct {action,section,tick,next_clip,serial:u64,stop:bool}
// What the end that decides an entity asked of its actions, by slot of its stack: the other ends
// play each from the tick it was asked, so what a mind or a server plays reaches every player.
@(component,life="runtime",replicated,description="The actions the end that decides this entity started on it, by layer: the others play each from the tick it started.")
Animation_Played :: struct {slots:[STACK_SLOTS]Action_Started `mirai:"readonly,hidden"`}
@(private)
action_state :: proc(runtime:^Action_Runtime,entity:core.Entity) -> ^Action_State {
    if runtime==nil || entity==core.NONE {return nil}
    index:=core.entity_index(entity);if index>=len(runtime.rows) {return nil}
    row:=int(runtime.rows[index])-1
    if row<0 || row>=len(runtime.states) || runtime.states[row].entity!=entity {return nil}
    return &runtime.states[row]
}
// The plan of the .character of an entity; nil while it has none loaded.
@(private)
action_plan :: proc(runtime:^Action_Runtime,entity:core.Entity) -> ^Action_Plan {
    state:=action_state(runtime,entity)
    if state==nil || state.plan<0 || int(state.plan)>=len(runtime.plans) {return nil}
    return &runtime.plans[state.plan]
}
// What the layers and the actions of a set resolve to once, when its plan takes it.
@(private)
action_plan_bind :: proc(plan:^Action_Plan,set:Character_Set) -> bool {
    if !binding_size(&plan.slots,len(plan.profile.actions)) ||
        !binding_size(&plan.names,len(plan.profile.actions)) ||
        !binding_size(&plan.span_suppressions,len(plan.profile.span_suppressions)) ||
        !binding_size(&plan.sections,len(plan.profile.sections)) {return false}
    plan.animation=set.info.animation
    plan.layers,plan.layer_names={},{}
    for &layer,i in plan.profile.layers {
        plan.layer_names[i]=base.name_hash(base.text_get(layer.name[:]))
        plan.layers[i]={
            group=.Aim if layer.aim else .Blend_Spaces if layer.space[0]!=0 else .Layers,
            clip=base.name_hash(base.text_get(layer.clip[:])) if layer.clip[0]!=0 else 0,over=layer_over(layer.over),weight=layer.weight,speed=layer.speed,fade=layer.fade,loop=layer.loop,sync=layer.sync,
            mode=layer.mode,reference=layer.reference,reference_clip=base.name_hash(base.text_get(layer.reference_clip[:])) if layer.reference_clip[0]!=0 else 0,curves=layer.curves,mesh_space=layer.mesh_space,space=u8(character_space(set,layer.space)+1) if layer.space[0]!=0 else 0,
        }
    }
    for &value,i in plan.profile.actions {
        if layer,found:=action_layer_find(plan.profile,value.layer);found {plan.slots[i]=u8(layer+1)}
        plan.names[i]={name=base.name_hash(base.text_get(value.name[:])),clip=base.name_hash(base.text_get(value.clip[:])),over=mask_over(plan.profile.masks,value.mask) if value.mask[0]!=0 else {}}
        if value.exit_marker[0]!=0 {plan.names[i].exit_marker=base.name_hash(base.text_get(value.exit_marker[:]))}
    }
    for &rule,i in plan.profile.span_suppressions {
        plan.span_suppressions[i]=base.name_hash(base.text_get(rule.span[:]))
    }
    for &section,i in plan.profile.sections {plan.sections[i]=base.name_hash(base.text_get(section.name[:]))}
    return true
}
// Whether section k of the profile of plan is one of action, whose span is a section and not a
// window.
@(private)
action_section_named :: proc "contextless" (plan:^Action_Plan,action:i16,name:u64) -> bool {
    for &section,k in plan.profile.sections {if int(section.action)==int(action) && plan.sections[k]==name {return true}}
    return false
}
// The name of the layer of a slot of the stack of an entity, for a message.
@(private)
stack_slot_name :: proc(runtime:^Action_Runtime,entity:core.Entity,slot:int) -> string {
    plan:=action_plan(runtime,entity)
    if slot<=0 || plan==nil || slot>len(plan.profile.layers) {return "the whole body"}
    return base.text_get(plan.profile.layers[slot-1].name[:])
}
// A parameter the .character of an entity declares, for a tool: the weight of a layer, or an axis
// of the space of one with its range, at the value set gave it or the one it has by itself.
Stack_Parameter_Info :: struct {name:[64]u8 `mirai:"text"`,value,min,max:f32,axis:bool}
stack_parameters :: proc(runtime:core.Ref(Action_Runtime),characters:core.Ref(Character_Assets),playback:core.Ref(Playback),entity:core.Entity,out:[]Stack_Parameter_Info) -> (count:int) {
    plan:=action_plan(runtime.ptr,entity);if plan==nil {return}
    content:^Character_Content
    if characters.ptr!=nil {for &value in characters.contents {if value.id==plan.asset && value.valid {content=&value}}}
    state:=constraint_playing(playback,entity)
    value_of :: proc(state:^Playing,name:u64,fallback:f32) -> f32 {
        if state!=nil && state.stack!=nil {
            if value,given:=stack_parameter(state.stack.parameters[:],name,mark_used=false);given {return value}
        }
        return fallback
    }
    for &layer,i in plan.profile.layers {
        if count<len(out) {out[count]={name=layer.name,value=mm.saturate(value_of(state,plan.layer_names[i],layer.weight)),min=0,max=1};count+=1}
    }
    if content==nil {return}
    measures:=state.program.match.chooser_query.measures if state!=nil else {}
    params:=state.stack.parameters[:] if state!=nil && state.stack!=nil else nil
    for &ready,i in content.spaces {
        axes:=space_axes(content.set.spaces[i])
        for &axis,a in axes {
            if axis.name[0]==0 {continue}
            if count>=len(out) {return}
            row:=Stack_Parameter_Info{value=clamp(parameter_value(params,ready.axis_names[a],measures,mark_used=false),axis.min,axis.max),min=axis.min,max=axis.max,axis=true}
            copy(row.name[:],axis.name[:])
            listed:=false
            for &other in out[:count] {listed||=other.axis && other.name==row.name}
            if !listed {out[count]=row;count+=1}
        }
    }
    return
}

action_serial :: proc(runtime:core.Ref(Action_Runtime),entity:core.Entity,name:string) ->
    (serial:u64,ok:bool) {
    plan:=action_plan(runtime.ptr,entity)
    if plan==nil || name=="" {return}
    index:=action_named(plan,base.name_hash(name))
    if index<0 {return}
    slot:=&action_state(runtime.ptr,entity).slots[plan.slots[index]]
    if !slot.active || slot.finishing || int(slot.action)!=index {return}
    return slot.serial,slot.serial!=0
}

// Whether the action named name plays on the entity, from the tick it is asked for until it ends or is
// interrupted: its time in its clip, in seconds, and the base.name_hash of its
// section (0 without sections), as Animation_Event gives them.
action_playing :: proc(runtime:core.Ref(Action_Runtime),entity:core.Entity,name:string) -> (time:f32,section:u64,ok:bool) {
    state:=action_state(runtime.ptr,entity);if state==nil || state.plan<0 || int(state.plan)>=len(runtime.plans) {return}
    plan:=&runtime.plans[state.plan];profile:=plan.profile
    for slot in state.slots {
        if !slot.active || slot.finishing || slot.action<0 || int(slot.action)>=len(profile.actions) || base.text_get(profile.actions[slot.action].name[:])!=name {continue}
        if slot.section>=0 && int(slot.section)<len(profile.sections) {section=plan.sections[slot.section]}
        return slot.time,section,true
    }
    return
}
// The span named name of clip handle of content: where it starts and ends. False for a clip that
// has none.
@(private)
clip_span :: proc(content:^host.Content_Animation,handle:lib.Clip,name:u64) -> (start,end:f32,ok:bool) {
    if content==nil || !lib.clip_valid(&content.lib,handle) {return}
    for marker in lib.clip_markers(&content.lib,handle) {
        if marker.duration>0 && int(marker.id)<len(content.markers) && content.markers[marker.id].name==name {return marker.time,marker.time+marker.duration,true}
    }
    return
}
// The span of a section of an action on the clip it plays.
@(private)
section_span :: proc(plan:^Action_Plan,content:^host.Content_Animation,handle:lib.Clip,section:int) -> (start,end:f32,ok:bool) {
    if plan==nil || section<0 || section>=len(plan.profile.sections) {return}
    return clip_span(content,handle,plan.sections[section])
}
// name: of the span for Span_Begin and Span_End; otherwise the section the action is in.
@(private)
action_emit :: proc(runtime:^Action_Runtime,state:^Action_State,slot:^Action_Playing,kind:Animation_Event_Kind,time:f32,playback:^Playback,events:^Animation_Events,problems:^core.Problems,span:u64=0) {
    if runtime==nil || state==nil || slot==nil || playback==nil || events==nil || state.plan<0 || int(state.plan)>=len(runtime.plans) {return}
    plan:=&runtime.plans[state.plan];profile:=plan.profile
    if slot.action<0 || int(slot.action)>=len(profile.actions) {return}
    value:=profile.actions[slot.action];named:=plan.names[slot.action];name:=span
    if span==0 && slot.section>=0 && int(slot.section)<len(profile.sections) {name=plan.sections[slot.section]}
    if !event_push(playback,events,Animation_Event{entity=state.entity,kind=kind,serial=slot.serial,action=named.name,name=name,
        clip=named.clip,animation=slot.source,time=time,weight=value.weight}) {
        core.report(problems,state.entity,"animation.events_lost","a %v event of action '%s' was lost: memory ran out, or the animations of the world gave more events in this tick than fit in Animation_Events; free memory, or play fewer actions in one tick, with fewer windows and sections",kind,base.text_get(value.name[:]))
    }
}
// The windows of an action are the spans of its clip that are not its sections: their begin and
// end between from and to, in the clip handle of content. leave ends those it is inside of.
@(private)
action_windows :: proc(runtime:^Action_Runtime,state:^Action_State,slot:^Action_Playing,content:^host.Content_Animation,handle:lib.Clip,from,to:f32,playback:^Playback,events:^Animation_Events,problems:^core.Problems,enter:bool=false,leave:bool=false) {
    if slot.window_count==0 {return}
    windows:=runtime.windows[slot.window_start:][:slot.window_count]
    if leave {
        for &window in windows {
            if window.name==0 {continue}
            action_emit(runtime,state,slot,.Span_End,to,playback,events,problems,window.name)
            window.name=0
        }
        return
    }
    if content==nil || !lib.clip_valid(&content.lib,handle) {return}
    plan:=&runtime.plans[state.plan]
    for marker in lib.clip_markers(&content.lib,handle) {
        if marker.duration<=0 || int(marker.id)>=len(content.markers) {continue}
        name:=content.markers[marker.id].name
        if action_section_named(plan,slot.action,name) {continue}
        start,end:=marker.time,marker.time+marker.duration
        open:=-1;free:=-1
        for value,k in windows {if value.name==name {open=k};if value.name==0 && free<0 {free=k}}
        if open<0 && free>=0 && (enter && from>=start && from<end || start>from && start<=to || enter && start==from) {
            windows[free].name=name;open=free;action_emit(runtime,state,slot,.Span_Begin,max(from,start),playback,events,problems,name)
        }
        if open>=0 && to>=end {windows[open].name=0;action_emit(runtime,state,slot,.Span_End,min(to,end),playback,events,problems,name)}
    }
}
// Ends the action of a slot; one that has not started playing yet ends without a word.
@(private)
action_end :: proc(runtime:^Action_Runtime,state:^Action_State,slot:^Action_Playing,interrupted:bool,playback:^Playback,events:^Animation_Events,problems:^core.Problems) {
    if !(slot.entering && slot.starting) {action_windows(runtime,state,slot,nil,0,slot.time,slot.time,playback,events,problems,leave=true);action_emit(runtime,state,slot,.Interrupted if interrupted else .Ended,slot.time,playback,events,problems)}
    action_windows_size(runtime,state,slot,0)
    slot.finishing=true;slot.cancel_pending=false
    if interrupted {slot.continuous=false}
}
@(private)
actions_interrupt :: proc(runtime:^Action_Runtime,state:^Action_State,playback:^Playback,events:^Animation_Events,problems:^core.Problems) {
    for &slot in state.slots {
        if slot.active && !slot.finishing {
            action_end(runtime,state,&slot,true,playback,events,problems)
        } else if slot.window_count>0 {action_windows_size(runtime,state,&slot,0)}
    }
}

@(private)
actions_discover :: proc(runtime:^Action_Runtime,animations:^core.Table(Animation,$A),playback:^Playback,events:^Animation_Events,assets:^host.Assets,problems:^core.Problems) -> bool {
    // Kept only when the entities found have their room: without it they are looked for again.
    seen:=runtime.animations_seen
    c:=core.changes(animations,&seen)
    changed:=seen!=runtime.animations_seen
    added,rows:=0,len(runtime.rows)
    counted:=c
    for i in core.each_changed(animations,&counted) {
        if animation_character(assets,animations.values[i])=={} {continue}
        index:=core.entity_index(core.entity_at(animations,i));rows=max(rows,index+1)
        slot:=int(runtime.rows[index])-1 if index<len(runtime.rows) else -1
        if slot<0 || slot>=len(runtime.states) || core.entity_index(runtime.states[slot].entity)!=index {added+=1}
    }
    if !changed {return true}
    if !program_array_reserve(&runtime.states,len(runtime.states)+added) || !program_array_resize(&runtime.rows,rows) {memory_problem(problems,core.NONE,"the entities that play actions, so no action plays");return false}
    for i in core.each_changed(animations,&c) {
        if animation_character(assets,animations.values[i])=={} {continue}
        entity:=core.entity_at(animations,i);index:=core.entity_index(entity);slot:=int(runtime.rows[index])-1
        if slot>=0 && slot<len(runtime.states) && core.entity_index(runtime.states[slot].entity)==index {
            if runtime.states[slot].entity==entity {continue}
            state:=&runtime.states[slot];actions_interrupt(runtime,state,playback,events,problems)
            state^=Action_State{entity=entity,plan=-1}
        } else {slot=len(runtime.states);append(&runtime.states,Action_State{entity=entity,plan=-1})}
        runtime.rows[index]=i32(slot+1)
    }
    runtime.animations_seen=seen
    return true
}

// Plays, moves to section or stops action index of state, by the priority and cancel policy of
// what its slot plays, unless forced: another end decided it. late: seconds of its clip it starts
// past its section. False, with a problem of the entity, when it is refused.
@(private)
action_ask :: proc(runtime:^Action_Runtime,state:^Action_State,index,section:int,stop:bool,late:f32,forced:bool,playback:^Playback,events:^Animation_Events,problems:^core.Problems,serial:u64=0) -> bool {
    plan:=&runtime.plans[state.plan];profile:=plan.profile
    definition:=profile.actions[index];slot:=&state.slots[plan.slots[index]]
    name:=base.text_get(definition.name[:])
    playing:=slot.active && !slot.finishing && int(slot.action)==index
    if stop {
        if serial!=0 && (!playing || slot.serial!=serial) {return false}
        if !playing {
            if !forced {core.report(problems,state.entity,"animation.action_idle","a stop of action '%s' was refused: it is not playing",name)}
            return false
        }
        switch definition.cancel if !forced else Action_Cancel_Policy.Allow {
        case .Allow:action_end(runtime,state,slot,true,playback,events,problems)
        case .Finish_Section:slot.cancel_pending=true
        case .Deny:core.report(problems,state.entity,"animation.action_cancel","action '%s' cannot be stopped: its cancel policy is Deny; let it end, or give it Allow or Finish_Section",name);return false
        }
        return true
    }
    // A section asked of the action while it plays moves it there: its span starts it in the
    // next sample, which tells the section and the windows it enters.
    if playing && section>=0 && (!forced || serial==0 || serial==slot.serial) {
        action_windows(runtime,state,slot,nil,0,slot.time,slot.time,playback,events,problems,leave=true)
        slot.section,slot.seeking,slot.entering,slot.late=i16(section),true,true,late
        return true
    }
    serial:=serial
    if serial==0 {
        if runtime.serial==max(u64) {return false}
        serial=runtime.serial+1
    }
    if slot.active && !slot.finishing {
        current:=profile.actions[slot.action]
        if !forced && (definition.priority<current.priority || current.cancel!=.Allow) {
            core.report(problems,state.entity,"animation.action_busy","action '%s' cannot interrupt '%s': its priority is lower or '%s' does not let itself be cancelled; raise its priority, or wait for the Ended event of the other",name,base.text_get(current.name[:]),base.text_get(current.name[:]))
            return false
        }
        action_end(runtime,state,slot,true,playback,events,problems)
    }
    section:=section
    if section<0 {for value,i in profile.sections {if int(value.action)==index {section=i;break}}}
    runtime.serial=max(runtime.serial,serial)
    slot^=Action_Playing{serial=serial,active=true,starting=true,seeking=true,entering=true,late=late,action=i16(index),section=i16(section),speed=definition.speed,fade_out=definition.fade_out}
    return true
}

@(private)
actions_sources_pending :: proc(state:^Action_State,description:Animation,playback:^Playback,
    sources:^Source_Assets,app:^host.App,characters:^Character_Assets,
    problems:^core.Problems) -> bool {
    if state.retry || sources==nil {return state.retry}
    playing:=state_get(playback,state.entity)
    if playing==nil {
        memory_problem(problems,state.entity,"its actions")
        state.retry=true
        return true
    }
    prior:=playing.source_plan
    if row:=rig_find(playback,state.entity);row>=0 {playing.rig=playback.rigs[row].skeleton}
    _,error:=animation_content(sources,app,playing,description,characters)
    playing.source_plan=prior
    state.retry=error==.Pending
    return state.retry
}

@(private)
action_drive :: proc(runtime:^Action_Runtime,state:^Action_State,index:int,at:f32,seek:bool,
    playback:^Playback,events:^Animation_Events,problems:^core.Problems,
    serial:u64=0,restart:=false) {
    plan:=&runtime.plans[state.plan]
    slot:=&state.slots[plan.slots[index]]
    if restart || !slot.active || slot.finishing || int(slot.action)!=index {
        if !action_ask(runtime,state,index,-1,false,0,false,playback,events,problems,serial) {return}
    }
    slot.driven,slot.drive_seek,slot.drive=true,seek,at
}

// Loads the set of each entity and serves the plays and stops asked for: which action takes
// which slot, by priority and cancel policy.
actions_prepare :: proc(runtime:^Action_Runtime,requests:^Animation_Requests,characters:^Character_Assets,animations:^core.Table(Animation,.Read),playback:^Playback,events:^Animation_Events,app:^host.App,remotes:^core.Table(core.Remote,.Read),played:^core.Table(Animation_Played),time:core.Time,problems:^core.Problems,sources:^Source_Assets=nil,saved:^core.Table(Action_Progress)=nil,
    synced:^core.Table(Synced_Rig,.Read)=nil,paces:^core.Table(core.Own_Pace,.Read)=nil,
    clock:=core.CLOCK_DEFAULT,shown:^core.Table(core.Pose_Target,.Read)=nil,
    parents:^core.Table(core.Parent,.Read)=nil) -> bool {
    allocator:=app.allocator
    context.allocator=allocator;runtime.frame+=1
    if !actions_discover(runtime,animations,playback,events,app.assets,problems) {return false}
    for &state in runtime.states {
        state.retry=false
        row:=core.row_of(animations,state.entity);if row<0 {continue}
        id:=animation_character(app.assets,animations.values[row])
        if id=={} {for &slot in state.slots {if slot.active {state.seen=runtime.frame;if !slot.finishing {action_end(runtime,&state,&slot,true,playback,events,problems)}}};continue}
        state.seen=runtime.frame
        content:=character_content(characters,app.assets,allocator,id,&state.content)
        if content==nil {
            row=int(state.content)-1
            state.retry=row<0 || row>=len(characters.contents) || characters.contents[row].id!=id || characters.contents[row].checked==0
            if !state.retry {actions_interrupt(runtime,&state,playback,events,problems);state.plan=-1}
            continue
        }
        plan:=int(state.plan)
        if plan<0 || plan>=len(runtime.plans) || runtime.plans[plan].asset!=content.id {plan=-1;for value,j in runtime.plans {if value.asset==content.id {plan=j;break}}}
        if plan<0 || runtime.plans[plan].revision!=content.revision {
            plan_allocator:=runtime.plans.allocator
            if plan_allocator.procedure==nil {plan_allocator=allocator}
            context.allocator=plan_allocator
            next:=Action_Plan{asset=content.id,revision=content.revision}
            copy,ok:=action_profile_clone(content.set.actions,plan_allocator)
            next.profile=copy
            if !ok || !action_plan_bind(&next,content.set) ||
                plan<0 && append(&runtime.plans,next)!=1 {
                action_plan_free(&next,plan_allocator)
                memory_problem(problems,state.entity,"its actions");state.retry=true;continue
            }
            if plan<0 {
                plan=len(runtime.plans)-1
            } else {
                for &previous in runtime.states {
                    if int(previous.plan)==plan {actions_interrupt(runtime,&previous,playback,events,problems)}
                }
                action_plan_free(&runtime.plans[plan],plan_allocator)
                runtime.plans[plan]=next
            }
        }
        if state.plan!=i32(plan) {actions_interrupt(runtime,&state,playback,events,problems);state.plan=i32(plan)}
    }
    if time.playing && saved!=nil {
        runtime.serial=max(runtime.serial,requests.play_serial,action_saved_serial(core.read(saved)))
        action_progress_resume(runtime,saved,animations,problems)
    }
    requests.play_serial=max(requests.play_serial,runtime.serial)
    pending:=0
    for request in requests.plays.items {
        request:=request
        name:=base.text_get(request.action[:]);verb:="stop" if request.stop else "play"
        state:=action_state(runtime,request.entity)
        if state!=nil && state.retry {requests.plays.items[pending]=request;pending+=1;continue}
        row:=core.row_of(animations,request.entity)
        if row>=0 && !request.driven && animation_character(app.assets,animations.values[row])=={} {
            // Check the serial when the command runs, after earlier and pending plays.
            command:=Animation_Command{entity=request.entity,serial=request.serial,fade=-1,weight=1}
            if request.stop {
                command.command=.Stop
                if name!="" && request.serial!=0 {command.clip=base.name_hash(name)}
            } else {
                command.command,command.clip,command.restart=.Play,base.name_hash(name),true
                command.speed,command.loop,command.next_clip=1,false,request.next_clip
            }
            core.offer(&requests.timeline,command)
            continue
        }
        if request.stop && request.serial!=0 {
            plan:=action_plan(runtime,request.entity)
            if row<0 || plan==nil {continue}
            matched:=false
            for &slot in state.slots {
                if !slot.active || slot.finishing || slot.serial!=request.serial {continue}
                actual:=plan.profile.actions[slot.action].name
                if request.action[0]!=0 && request.action!=actual {continue}
                request.action=actual
                matched=true
                break
            }
            if !matched {continue}
        }
        if row<0 || animation_character(app.assets,animations.values[row])=={} {
            core.report(problems,request.entity,"animation.action_owner","a %s of action '%s' was asked of this entity, and it has no Animation that plays a .character; set Animation.asset to one, or ask the entity that has it",verb,name)
            continue
        }
        if state==nil || state.seen!=runtime.frame || state.plan<0 || int(state.plan)>=len(runtime.plans) {
            core.report(problems,request.entity,"animation.action_unloaded","a %s of action '%s' was refused: the .character of this entity is not loaded; another problem of this entity says why",verb,name)
            continue
        }
        if actions_sources_pending(state,animations.values[row],playback,sources,app,characters,
            problems) {requests.plays.items[pending]=request;pending+=1;continue}
        plan:=&runtime.plans[state.plan];profile:=plan.profile;index:=-1
        for value,i in profile.actions {if value.name==request.action {index=i;break}}
        if index<0 {
            core.report(problems,request.entity,"animation.action_missing","a %s of action '%s' was refused: the .character of this entity has no action with that name; name one of its actions (animation.inspect lists them), or add it with animation.action.set",verb,name)
            continue
        }
        // A driven play is each end's own: its driver runs on every end.
        if request.driven {
            action_drive(runtime,state,index,request.at,request.seek,playback,events,problems,
                request.serial)
            continue
        }
        section:=-1
        if request.section!=([64]u8{}) {
            for value,i in profile.sections {if int(value.action)==index && value.name==request.section {section=i;break}}
            if section<0 {
                core.report(problems,request.entity,"animation.action_section","a %s of action '%s' asks for section '%s', which it does not have; name one of its sections, or none",verb,name,base.text_get(request.section[:]))
                continue
            }
        }
        if !action_ask(runtime,state,index,section,request.stop,0,false,playback,events,problems,request.serial) {continue}
        if !request.stop {state.slots[plan.slots[index]].next_clip=request.next_clip}
        if !time.playing || !core.owned(remotes,request.entity) {continue}
        // What the end that decides the entity asks, the others play from the same tick.
        layer:=plan.slots[index]
        started:=Action_Started{action=plan.names[index].name,tick=time.tick,stop=request.stop,
            serial=state.slots[layer].serial,next_clip=request.next_clip,
            section=plan.sections[section] if section>=0 else 0}
        if record:=core.staged(played,request.entity);record!=nil {
            record.slots[layer]=started
        } else {
            initial:Animation_Played
            initial.slots[layer]=started
            if !core.add(played,request.entity,initial) {
                memory_problem(problems,request.entity,"its replicated action")
            }
        }
    }
    // An entity another end decides plays what that end asked, as far into it as that end was at
    // the tick the entity is shown at.
    for &state in runtime.states {
        if !time.playing || state.retry || state.seen!=runtime.frame || state.plan<0 || int(state.plan)>=len(runtime.plans) || core.owned(remotes,state.entity) {continue}
        record,found:=core.get(played,state.entity);if !found {continue}
        plan:=&runtime.plans[state.plan]
        tick:=core.tick_shown(shown,parents,state.entity,time)
        for started,slot in record.slots {
            if started.tick==state.heard[slot] && started.serial==state.heard_serial[slot] &&
                started.section==state.heard_section[slot] && started.stop==state.heard_stop[slot] {continue}
            description,exists:=core.get(animations,state.entity)
            if !exists || actions_sources_pending(&state,description,playback,sources,app,characters,
                problems) {break}
            state.heard[slot],state.heard_section[slot]=started.tick,started.section
            state.heard_serial[slot],state.heard_stop[slot]=started.serial,started.stop
            index:=action_named(plan,started.action)
            section:=action_section_index(plan,index,started.section)
            if index<0 || int(plan.slots[index])!=slot {continue}
            if action_ask(runtime,&state,index,section,started.stop,
                f32(tick-min(tick,started.tick))*time.dt,
                true,playback,events,problems,started.serial) && !started.stop {
                state.slots[slot].next_clip=started.next_clip
            }
        }
    }
    if time.playing && synced!=nil && core.count(synced)>0 {
        runtime.serial=max(runtime.serial,requests.play_serial)
        actions_sync(runtime,synced,animations,playback,events,requests,paces,clock,time,
            sources,app,characters,problems)
    }
    requests.play_serial=max(requests.play_serial,runtime.serial)
    clear(&requests.playing)
    kept:=0
    for &state,i in runtime.states {
        index:=core.entity_index(state.entity)
        if state.seen!=runtime.frame {
            actions_interrupt(runtime,&state,playback,events,problems)
            if index<len(runtime.rows) && runtime.rows[index]==i32(i+1) {runtime.rows[index]=0}
            continue
        }
        if state.plan>=0 {
            plan:=&runtime.plans[state.plan]
            for &slot,k in state.slots {
                if !slot.active || slot.finishing {continue}
                identity:=Action_Identity{state.entity,plan.names[slot.action].name,slot.serial,u8(k)}
                if append(&requests.playing,identity)!=1 {
                    memory_problem(problems,state.entity,"its active action serials")
                    break
                }
            }
        }
        if kept!=i {runtime.states[kept]=state};runtime.rows[index]=i32(kept+1);kept+=1
    }
    base.truncate(&requests.plays.items,pending)
    base.truncate(&runtime.states,kept)
    return true
}

// What each layer of the stack of an entity asks for by itself in this tick, into its asked: its
// clip or its space, at the weight its parameter gives it. The actions that play ask over it. An
// entity that plays its clip alone has no stack; one that plays more makes it here. False when
// memory ran out for it.
@(private)
stack_asks :: proc(runtime:^Action_Runtime,state:^Playing,animation:Animation,content:^host.Content_Animation) -> bool {
    plan:=action_plan(runtime,state.entity)
    count:=len(plan.profile.layers)+1 if plan!=nil && content!=nil else 0
    stack:=state.stack
    if stack==nil {
        if count==0 {return true}
        if stack=stack_make(state);stack==nil {return false}
    }
    clips:=0
    for &c,i in stack.clips {
        if c.active {clips=i+1} else if !stack.inertia.state.active {c.selection.asset={}}
    }
    if clips>0 || stack.inertia.state.active {count=max(count,clips,int(stack.slots))}
    if count<int(stack.slots) {for &layer in stack.layers[count:stack.slots] {layer={}}}
    stack.blend={}
    if count==0 && stack.slots==0 {return true}
    stack.slots=u8(count)
    mem.zero_slice(stack.asked[:])
    // The root motion of a layer counts from where its clip is now.
    for &layer in stack.layers[:stack.slots] {layer.from,layer.carried=layer.time if layer.space!=0 else layer.player.time,ROOT_DELTA_DEFAULT}
    if plan==nil || content==nil {return true}
    for &layer,i in plan.profile.layers {
        ask:=plan.layers[i]
        if value,given:=stack_parameter(stack.parameters[:],plan.layer_names[i]);given {ask.weight=mm.saturate(value)}
        source:=source_effective(layer.animation,plan.animation,animation.library)
        if ask.clip!=0 {ask.clip=source_clip_name(content.id,source,ask.clip)}
        if ask.reference_clip!=0 {ask.reference_clip=source_clip_name(content.id,source,ask.reference_clip)}
        stack.asked[i+1]=ask
    }
    return true
}

// The time of its clip an action that names no section ends at: its exit marker, or the share
// of its clip its exit says.
@(private)
action_exit :: proc(content:^host.Content_Animation,handle:lib.Clip,definition:^Action_Definition,names:Action_Names,duration:f32) -> f32 {
    if name:=names.exit_marker;name!=0 {
        for marker in lib.clip_markers(&content.lib,handle) {
            if int(marker.id)<len(content.markers) && content.markers[marker.id].name==name && marker.time>0 {return min(marker.time,duration)}
        }
    }
    return duration*definition.exit
}

// dt is the entity's own time. A drive or a saved elapsed time is already on the action clock.
actions_sample :: proc(runtime:^Action_Runtime,state:^Playing,animation:Animation,dt:f32,problems:^core.Problems,content:^host.Content_Animation,playback:^Playback,events:^Animation_Events,pace:f32) {
    if !finite(dt) || dt<0 {return}
    active:=action_state(runtime,state.entity);if active==nil {return}
    planned:=active.plan>=0 && int(active.plan)<len(runtime.plans)
    plan:=&runtime.plans[active.plan] if planned else nil
    profile:=plan.profile if planned else {}
    stack:=state.stack
    if content==nil || stack==nil {actions_interrupt(runtime,active,playback,events,problems);return}
    for &slot,i in active.slots {
        if !slot.active {continue}
        driven:=slot.driven;slot.driven=false
        // A driven play sought or sent back tells nothing of this tick, as a seek of a clip.
        silent:=len(events.items) if driven && (slot.drive_seek || slot.drive<slot.elapsed) else -1
        if !planned && !slot.finishing {action_end(runtime,active,&slot,true,playback,events,problems)}
        layer:=&stack.layers[i]
        // A finishing slot hands its layer back to what it plays by itself, which blends from the
        // action over its fade out whatever its actions asset has become.
        if slot.finishing {
            action_hand_back(stack,i,&slot,slot.fade_out)
            continue
        }
        // The action takes its slot from the clip a command played there.
        if c:=&stack.clips[i];c.active {
            if c.life.clip!=0 {clip_lifecycle(playback,events,&c.life,.Interrupted,c.life.time,problems)}
            c^={}
        }
        definition:=&profile.actions[slot.action]
        speed:=definition.speed
        action_dt:=dt
        slot.speed=speed
        if definition.clock==.World && finite(pace) && pace>0 {
            action_dt/=pace
            slot.speed/=pace // the layer and motion warp still sample in entity time
        }
        cause:string
        slot.continuous=true
        source:=source_effective(definition.animation,runtime.plans[active.plan].animation,animation.library)
        slot.source=source
        // The layer keeps its mode and its reference, and its branches unless the action has its own; the action gives the clip.
        standing:=stack.asked[i]
        asked:=standing
        if over:=plan.names[slot.action].over;over!={} {asked.over=over}
        asked.clip,asked.space,asked.weight,asked.speed,asked.fade,asked.loop,asked.sync=source_clip_name(content.id,source,plan.names[slot.action].clip),0,definition.weight,0,definition.fade_in,false,false
        asked.action,asked.yields,asked.suppress_layers=true,definition.yields,ACTION_HIDES-definition.keep_layers if i==0 else {}
        handle:=lib.clip_find(&content.lib,asked.clip)
        duration:=lib.clip_duration(&content.lib,handle)
        // A play asked in this tick starts at the span of its section, and tells it started.
        entered,recent:=slot.entering,false
        if entered {
            if start,_,spanned:=section_span(plan,content,handle,int(slot.section));spanned {slot.time=start}
        }
        valid:=true
        if handle==0 {valid,cause=false,"its clip is not in the animation it plays"} else if asked.mode==.Additive && asked.reference_clip==0 && asked.reference>duration {valid,cause=false,"the reference of its layer is past the end of its clip"}
        if definition.root_motion!=.None && valid {
            // The stack has one root: an action moves the root bone of its base.
            root:=clip_root(content,handle)
            if !(root.translation || root.rotation) || root.bone==0 || bone_find(state,root.bone)<0 {valid,cause=false,"it has root motion and its clip has none, or its root bone is not in this rig"} else if (state.root.translation || state.root.rotation) && state.root.bone!=root.bone {valid,cause=false,"its root bone is not the one the base of the Animation moves"}
        }
        for &section,k in profile.sections {
            if section.action!=u16(slot.action) {continue}
            if _,end,ok:=section_span(plan,content,handle,k);!ok || end>duration {valid,cause=false,"its clip has no span for a section of it, or the span ends past the end of the clip"}
        }
        if !valid {
            core.report(problems,state.entity,"animation.action_clip","action '%s' stopped: %s; fix the action with animation.action.set",base.text_get(definition.name[:]),cause)
            action_end(runtime,active,&slot,true,playback,events,problems)
            action_hand_back(stack,i,&slot,definition.fade_out)
            continue
        }
        count:=0
        for marker in lib.clip_markers(&content.lib,handle) {if marker.duration>0 {count+=1}}
        if slot.starting || slot.player.clip!=handle || slot.generation!=content.generation ||
            slot.window_count!=count {
            // Keep surviving names together so a smaller span table cannot drop an open window.
            windows:=runtime.windows[slot.window_start:][:slot.window_count]
            kept:=0
            for &window in windows {
                if window.name==0 {continue}
                name:=window.name
                window.name=0
                if start,end,exists:=clip_span(content,handle,name);
                    exists && start<=slot.time && slot.time<end {
                    windows[kept].name=name
                    kept+=1
                } else {
                    action_emit(runtime,active,&slot,.Span_End,slot.time,playback,events,problems,name)
                }
            }
            if !action_windows_size(runtime,active,&slot,count) {
                memory_problem(problems,state.entity,"the open spans of its action")
                action_end(runtime,active,&slot,true,playback,events,problems)
                action_hand_back(stack,i,&slot,definition.fade_out)
                continue
            }
            slot.generation=content.generation
            if !slot.seeking {
                action_windows(runtime,active,&slot,content,handle,slot.time,slot.time,
                    playback,events,problems,enter=true)
            }
        }
        layer.root_motion=definition.root_motion
        if slot.starting && slot.section<0 && !driven {
            // Where its clip starts, by the clip the base plays.
            switch definition.entry {
            case .Start:
            case .Keep_Time: slot.time=clamp(state.time,0,duration)
            case .Match_Phase: if phase,phased:=lib.sync_phase(&content.lib,state.fader.current);phased && state.clip>=0 {if time,ok:=lib.sync_time(&content.lib,handle,phase);ok {slot.time=clamp(time,0,duration)}}
            }
        }
        if entered {
            if slot.starting {action_emit(runtime,active,&slot,.Started,slot.time,playback,events,problems)}
            slot.entering=false
            if slot.starting {slot.origin,slot.origin_section,slot.elapsed=slot.time,slot.section,slot.late}
            asked_at:=slot.time
            recent=slot.late>0 && slot.late<CLIP_RECENT
            slot.time=min(slot.time+slot.late*speed,duration);slot.late=0
            if slot.section>=0 {action_emit(runtime,active,&slot,.Section,slot.time,playback,events,problems)}
            if recent {
                // Heard as it happens, it tells what it passed since it was asked.
                to:=slot.time
                if _,end,spanned:=section_span(plan,content,handle,int(slot.section));spanned {to=min(to,end)}
                action_windows(runtime,active,&slot,content,handle,asked_at,to,playback,events,problems,true)
                passed:=lib.player_make(handle,speed)
                passed.time=asked_at
                batch:[EVENT_BATCH]lib.Event
                written,dropped:=lib.player_advance(&content.lib,&passed,(to-asked_at)/speed,batch[:])
                for &event in batch[:written] {event.fraction=0}
                emit_events(playback,events,state.entity,content,batch[:written],dropped,problems,
                    definition.weight*animation.weight,u32(i+1),0,animation,plan.names[slot.action].name,slot.serial)
            }
            action_windows(runtime,active,&slot,content,handle,slot.time,slot.time,playback,events,problems,true)
        }
        if slot.starting || layer.clip!=asked.clip {
            stack_blend(stack,i,definition.fade_in)
            layer.player=lib.player_make(handle,speed)
            layer.clip,layer.space,layer.leaf_count,layer.from=asked.clip,0,0,0;slot.starting=false
        }
        current:=&layer.player
        if slot.seeking {
            current.time,layer.from=slot.time,slot.time
            current.fresh,current.done,slot.seeking=entered && !recent,false,false
            if !entered {
                // A resumed action is already inside its windows. Rebuild them silently
                // so the next crossing closes them once and the root starts here.
                action_windows(runtime,active,&slot,content,handle,slot.time,slot.time,playback,nil,problems,true)
            }
        }
        current.speed=slot.speed
        slot.player=current^;slot.from=slot.time
        remaining:=action_dt if animation.playing else 0
        if driven {
            // Forward it plays to the time asked; sought or back it starts over and goes there.
            if silent>=0 {
                action_windows(runtime,active,&slot,nil,0,slot.time,slot.time,playback,events,problems,leave=true)
                slot.time,slot.section,slot.elapsed=slot.origin,slot.origin_section,0
                current.time,current.fresh,current.done=slot.time,true,false
            }
            remaining=slot.drive-slot.elapsed
        }
        exit:=action_exit(content,handle,definition,plan.names[slot.action],duration)
        event_weight:=definition.weight*animation.weight
        action_name:=plan.names[slot.action].name
        event_span,event_elapsed:=remaining,f32(0)
        for pass in 0..<ACTION_PASSES {
            end:=exit
            if slot.section>=0 {_,end,_=section_span(plan,content,handle,int(slot.section))}
            step:=min(remaining,max(end-slot.time,0)/speed)
            from:=slot.time;current.time=from;current.speed=speed;current.done=false
            batch:[EVENT_BATCH]lib.Event;written,dropped:=lib.player_advance(&content.lib,current,step,batch[:])
            for &event in batch[:written] {event.fraction=mm.saturate((event_elapsed+event.fraction*step)/event_span) if event_span>0 else 0}
            emit_events(playback,events,state.entity,content,batch[:written],dropped,problems,event_weight,u32(i+1),0,animation,action_name,slot.serial)
            slot.time=current.time;action_windows(runtime,active,&slot,content,handle,from,slot.time,playback,events,problems)
            remaining-=step
            event_elapsed+=step
            slot.elapsed+=step
            if slot.time<end || remaining<=0 && slot.time<end {break}
            next:=profile.sections[slot.section].next if slot.section>=0 else -1
            if !slot.cancel_pending && next<0 && definition.wrap!=.Once {
                // It holds its last pose, or plays its span again, a span without length held.
                next=slot.section
                start:=f32(0)
                if next>=0 {start,_,_=section_span(plan,content,handle,int(next))}
                if definition.wrap==.Hold || start>=end {break}
            } else if slot.cancel_pending || next<0 {
                if !slot.cancel_pending && slot.next_clip!=0 && silent<0 {
                    selection:=Clip_Selection{clip=slot.next_clip,asset=source,
                        fade=definition.fade_out,weight=definition.weight}
                    if clip_handle(content,selection)!=0 {
                        stack.clips[i]={selection=selection,speed=definition.speed,playing=true,
                            active=true,restart=true,waits=true}
                    } else {
                        core.report(problems,state.entity,"animation.action_clip",
                            "the action's next clip is missing from its animation; name a clip in the same source")
                    }
                }
                action_end(runtime,active,&slot,slot.cancel_pending,playback,events,problems)
                break
            }
            action_windows(runtime,active,&slot,nil,0,slot.time,slot.time,playback,events,problems,leave=true)
            next_start:=f32(0)
            if next>=0 {next_start,_,_=section_span(plan,content,handle,int(next))}
            // The root motion before a jump is kept, and what follows counts from where it lands.
            if next_start!=slot.time {
                slot.continuous=false
                if root:=clip_root(content,handle);layer.root_motion!=.None && (root.translation || root.rotation) {
                    moved,turned:=lib.clip_root_motion(&content.lib,current.clip,bone_target(state,root.bone),layer.from,slot.time)
                    layer.carried.translation+=mm.quat_rotate(layer.carried.rotation,moved);layer.carried.rotation*=turned
                }
                layer.from=next_start
            }
            slot.section=next;slot.time=next_start;current.time=slot.time;current.fresh=true;current.done=false
            if next>=0 {action_emit(runtime,active,&slot,.Section,slot.time,playback,events,problems)}
            action_windows(runtime,active,&slot,content,handle,slot.time,slot.time,playback,events,problems,true)
            if remaining<=0 {break}
            if pass+1==ACTION_PASSES {
                core.report(problems,state.entity,"animation.action_sections","action '%s' crossed %d sections in one tick and was stopped: its sections loop without length between them; give them length",base.text_get(definition.name[:]),ACTION_PASSES)
                action_end(runtime,active,&slot,true,playback,events,problems)
            }
        }
        // Where the driver said, without what the steps of its sections round off.
        if driven && !slot.finishing {slot.elapsed=slot.drive}
        if silent>=0 {
            base.truncate(&events.items,silent)
            slot.from,slot.continuous,layer.from,layer.carried=slot.time,false,slot.time,ROOT_DELTA_DEFAULT
            // Sought past its end it is over: nothing of it shows.
            if slot.finishing {asked.weight,asked.fade=0,0;stack_blend(stack,i,0)}
        }
        // One that ends in this tick plays its last part at its weight, and hands its layer back in the next.
        current.speed=0
        slot.to=slot.time
        // A held pose, pause or seek owns no movement after its last advancing sample.
        layer.body=definition.body_move if event_elapsed>0 && silent<0 else .None
        layer.body_vertical,layer.no_collide=definition.body_vertical,definition.no_collide
        for &rule,k in profile.span_suppressions {
            if rule.action!=u16(slot.action) {continue}
            name:=plan.span_suppressions[k]
            suppress:=slot.section>=0 && plan.sections[slot.section]==name ||
                action_window_open(runtime,&slot,name)
            // The last sample owns the endpoint even though action_end closed its windows.
            if slot.finishing && !suppress {
                start,end,exists:=clip_span(content,handle,name)
                suppress=exists && !action_section_named(plan,slot.action,name) &&
                    start<=slot.time && slot.time<=end
            }
            if suppress {
                asked.suppress_layers|=rule.suppress_layers
            }
        }
        stack.asked[i]=asked
    }
}
actions_layer_finish :: proc(runtime:^Action_Runtime,state:^Playing) {
    active:=action_state(runtime,state.entity);if active==nil || state.stack==nil {return}
    layers:=&state.stack.layers
    for slot,i in active.slots {if slot.active && layers[i].player.clip==slot.player.clip {layers[i].player.speed=slot.speed}}
}
// Hands slot i of a stack, whose action ended, back to what its layer plays by itself:
// what shows of the action blends from it over fade seconds, and the layer moves the root no more.
@(private)
action_hand_back :: proc(stack:^Stack_Playing,i:int,slot:^Action_Playing,fade:f32) {
    asked,layer:=&stack.asked[i],&stack.layers[i]
    asked.fade=fade
    if asked.clip==0 && asked.space==0 {asked.weight=0}
    if layer.weight>0 && layer.player.clip==slot.player.clip {stack_blend(stack,i,fade)}
    layer.root_motion,layer.body,layer.body_vertical,layer.no_collide=.None,.None,false,false
}
// Suppression follows the same play weight and fade times as the action that asks for it.
@(private)
Action_Suppression :: struct {
    from:[Suppressed_Layer]f32,
    flags:Layer_Suppression,
    weight,elapsed,fade:f32,
}

@(private)
suppression_amount :: proc "contextless" (s:^Action_Suppression,kind:Suppressed_Layer) -> f32 {
    weight:=s.weight if kind in s.flags else 0
    return mm.lerp(s.from[kind],weight,s.elapsed/s.fade) if s.elapsed<s.fade else weight
}

@(private)
suppression_advance :: proc "contextless" (stack:^Stack_Playing,weight,dt:f32) {
    if stack==nil {return}
    stack.suppression=NO_SUPPRESSION
    for &s,i in stack.suppressions {
        asked:=&stack.asked[i]
        target:=asked.weight*mm.saturate(weight) if asked.suppress_layers!={} else 0
        if s.flags!=asked.suppress_layers || s.weight!=target {
            for kind in Suppressed_Layer {s.from[kind]=suppression_amount(&s,kind)}
            s.flags,s.weight,s.elapsed,s.fade=asked.suppress_layers,target,0,asked.fade
        }
        s.elapsed=min(s.elapsed+dt,s.fade)
        for kind in Suppressed_Layer {stack.suppression[kind]*=1-suppression_amount(&s,kind)}
    }
}

@(private)
suppression_share :: #force_inline proc "contextless" (state:^Playing,kind:Suppressed_Layer) -> f32 {
    return state.stack.suppression[kind] if state.stack!=nil else 1
}

@(private)
layer_share :: #force_inline proc "contextless" (stack:^Stack_Playing,slot:int) -> f32 {
    asked:=&stack.asked[slot]
    if asked.action && !asked.yields || stack.clips[slot].active {return stack.layers[slot].weight}
    return stack.layers[slot].weight*stack.suppression[asked.group]
}

// The clock of the action that plays in the layer leading, which has share of the root of state;
// none for a layer without one.
action_clock :: proc(runtime:^Action_Runtime,state:^Playing,content:^host.Content_Animation,leading:int,share:f32) -> (clock:Motion_Clock) {
    active:=action_state(runtime,state.entity)
    if active==nil || state.stack==nil || leading<0 || leading>=STACK_SLOTS || !active.slots[leading].active {return}
    slot:=active.slots[leading]
    root:=clip_root(content,slot.player.clip);root.in_place=state.stack.layers[leading].root_motion==.In_Place
    return {player=slot.player,serial=slot.serial,from=slot.from,to=slot.to,root=root,weight=share,active=slot.continuous && state.stack.layers[leading].root_motion!=.None}
}
// Frees the slots whose action has left its layer.
actions_finish :: proc(runtime:^Action_Runtime,playback:^Playback,dt:f32) {
    if !finite(dt) || dt<0 {return}
    for &active in runtime.states {
        state:=constraint_playing(core.ref(playback),active.entity)
        if state==nil {continue}
        actions_layer_finish(runtime,state)
        for &slot,i in active.slots {
            if !slot.active || !slot.finishing {continue}
            layer:=state.stack.layers[i] if state.stack!=nil else Layer_Playing{}
            if !(layer.weight>0 && layer.player.clip==slot.player.clip) {slot={}}
        }
    }
}
