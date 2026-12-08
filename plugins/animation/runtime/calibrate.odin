package anim

import "base:runtime"
import "core:fmt"
import "core:math/linalg"
import "core:strings"
import "mirai:asset"
import "mirai:core"
import "mirai:std/base"
import lib "mirai:std/anim"
import mm "mirai:std/math"

// The defaults a .character takes from the body of its skeleton and the names of its clips: the
// head looks, each complete arm reaches, both feet stand on the ground, the stride warps to the
// speed of the body, the locomotion clips are those whose names say how they move, and gestures
// play over the upper body or one arm. animation.character.setup of the editor and content tools
// make their .character with these; a content tool calls character_calibrate:
//
//   skeleton,_:=asset.skeleton_view(&skeleton_file,&w.types)
//   clips,_:=asset.animation_view(&clip_file,&w.types)
//   set,ok:=anim.character_calibrate(skeleton,clips,library,&w.world,{"Wave","Point"})
//   if ok {content.document_write(&w,"characters/hero.character",set,anim.character_document)}

// m/s: a body slower than this stands, with the clips that do not travel.
CALIBRATE_STATIONARY_SPEED :: 0.15
// Each gesture plays over the upper body and over each arm.
CALIBRATE_GESTURES :: ACTION_CAPACITY/3

Calibrate_Part :: enum u8 {Look,Hand_Ik,Foot_Ik}
Calibrate_Parts :: bit_set[Calibrate_Part]
CALIBRATE_ALL :: Calibrate_Parts{.Look,.Hand_Ik,.Foot_Ik}

// The modifiers a body gives a pose, off until asked: look on the head, IK on each complete arm,
// grounding of both legs, by the labels of the body when the skeleton keeps it (@head).
Body_Calibration :: struct {
    pose:Pose_Profile,
    look:bool, // the body has a head
    arms:int,  // complete arms (shoulder, elbow, hand), each with its IK
    feet:bool, // the body has a pelvis and both legs (hip, knee, foot), grounded
}

// The body of a skeleton: the one it keeps, or the one its rest pose shows (detected). False when
// it keeps none and its rest pose does not compose.
calibrate_body :: proc(skeleton:asset.Skeleton_View,allocator:=context.allocator) -> (body:lib.Body_Map,detected,ok:bool) {
    if skeleton.body!=nil {return asset.skeleton_body_map(skeleton.bones,skeleton.body,skeleton.body_parts),false,true}
    body,ok=asset.skeleton_body_detect(skeleton.bones,lib.body_map_empty(),allocator)
    return body,true,ok
}

// Whether the body maps each part.
calibrate_mapped :: proc(body:lib.Body_Map,parts:..lib.Body_Part) -> bool {
    for part in parts {if body.bones[part]<0 {return false}}
    return true
}

// The modifiers of parts the body gives a pose, measured on its rest pose: the head looks along
// the facing of the body, elbows bend back and down, and each foot keeps its sole and toe above
// the ground as it rests. Its slices are from allocator (body_calibration_free); none without
// memory.
calibrate_pose :: proc(skeleton:asset.Skeleton_View,body:lib.Body_Map,parts:=CALIBRATE_ALL,allocator:=context.allocator) -> (c:Body_Calibration,error:runtime.Allocator_Error) {
    body:=calibrate_inside(body,len(skeleton.bones))
    world:=calibrate_rest(skeleton,context.temp_allocator) or_return
    up,forward:=calibrate_up(body),mm.FORWARD
    look:Look_Constraint
    arms:[2]IK_Constraint
    legs:[2]Grounded_Leg
    feet:Foot_Grounding
    if .Look in parts && calibrate_mapped(body,.Head) {
        head:=world[body.bones[.Head]]
        look=LOOK_CONSTRAINT_DEFAULT
        look.bone=calibrate_bone(skeleton,body,.Head)
        base.text_set(look.name[:],"@head")
        look.forward=mm.quat_rotate(conj(head.rotation),forward)
        look.up=mm.quat_rotate(conj(head.rotation),up)
        look.world_up,look.use_up=up,true
        look.max_angle=70*mm.RAD_PER_DEG
        look.enabled=false
        c.look=true
    }
    if .Hand_Ik in parts {
        for side in 0..<2 {
            limb:=[3]lib.Body_Part{.Shoulder_L,.Elbow_L,.Hand_L} if side==0 else {.Shoulder_R,.Elbow_R,.Hand_R}
            if !calibrate_mapped(body,..limb[:]) {continue}
            ik:=IK_CONSTRAINT_DEFAULT
            ik.root=calibrate_bone(skeleton,body,limb[0])
            ik.joint=calibrate_bone(skeleton,body,limb[1])
            ik.end=calibrate_bone(skeleton,body,limb[2])
            // A pole far behind and below the body.
            ik.pole=-forward*20-up*10
            ik.enabled=false
            arms[c.arms]=ik;c.arms+=1
        }
    }
    if .Foot_Ik in parts && calibrate_mapped(body,.Pelvis) {
        // Its legs and body are those of the body of the skeleton: their bones stay empty.
        feet=FOOT_GROUNDING_DEFAULT
        feet.up=up
        feet.max_rise=.15;feet.trace_above=.55;feet.trace_below=.9;feet.blend_time=.08
        count:=0
        for side in 0..<2 {
            limb:=[4]lib.Body_Part{.Hip_L,.Knee_L,.Foot_L,.Toe_L} if side==0 else {.Hip_R,.Knee_R,.Foot_R,.Toe_R}
            if !calibrate_mapped(body,limb[0],limb[1],limb[2]) {continue}
            leg:=GROUNDED_LEG_DEFAULT
            foot:=world[body.bones[limb[2]]]
            leg.foot_up=mm.quat_rotate(conj(foot.rotation),up)
            leg.sole_height=max(0,linalg.dot(foot.position,up))
            if body.bones[limb[3]]>=0 {leg.contact_offset=max(0,linalg.dot(world[body.bones[limb[3]]].position,up))}
            leg.pole_offset={};leg.max_distance=.55;leg.contact_height=.04
            legs[side]=leg;count+=1
        }
        c.feet=count==2
    }
    defer if error!=nil {body_calibration_free(&c,allocator)}
    if c.look {
        c.pose.look=make([]Look_Constraint,1,allocator) or_return
        c.pose.look[0]=look
    }
    if c.arms>0 {
        c.pose.ik=make([]IK_Constraint,c.arms,allocator) or_return
        copy(c.pose.ik,arms[:c.arms])
    }
    if c.feet {
        feet.legs=make([]Grounded_Leg,2,allocator) or_return
        copy(feet.legs,legs[:])
        c.pose.grounding=feet
    }
    return
}

body_calibration_free :: proc(c:^Body_Calibration,allocator:=context.allocator) {
    delete(c.pose.look,allocator);delete(c.pose.ik,allocator);delete(c.pose.grounding.legs,allocator)
    c^={}
}

// The layers and actions of gestures, clips that stay in place: each plays over the upper body,
// fading in along the spine so the waist does not break, and over each arm (Wave, Wave Arm_L,
// Wave Arm_R), from allocator. False for more than CALIBRATE_GESTURES or a body without a spine,
// or without memory (error).
calibrate_gestures :: proc(skeleton:asset.Skeleton_View,body:lib.Body_Map,gestures:[]string,allocator:=context.allocator) -> (actions:Action_Profile,ok:bool,error:runtime.Allocator_Error) {
    if len(gestures)>CALIBRATE_GESTURES {return}
    body:=calibrate_inside(body,len(skeleton.bones))
    parents:=make([]i32,len(skeleton.bones),context.temp_allocator) or_return
    for &bone,i in skeleton.bones {parents[i]=bone.parent}
    spine:[16]i32
    count,_:=lib.body_spine(parents,body,spine[:])
    if count==0 {return}
    over:=bone_ref(BODY_LABEL+"upper_body") if skeleton.body!=nil else bone_ref(base.text_get(skeleton.bones[spine[0]].path[:]))
    arm_l:=calibrate_bone(skeleton,body,.Clavicle_L if body.bones[.Clavicle_L]>=0 else .Shoulder_L)
    arm_r:=calibrate_bone(skeleton,body,.Clavicle_R if body.bones[.Clavicle_R]>=0 else .Shoulder_R)
    if skeleton.body!=nil {
        if arm_l.path[0]!=0 {arm_l=bone_ref(BODY_LABEL+"arm_l")}
        if arm_r.path[0]!=0 {arm_r=bone_ref(BODY_LABEL+"arm_r")}
    }
    layered:=1+int(arm_l.path[0]!=0)+int(arm_r.path[0]!=0)
    actions.layers=make([]Stack_Layer,layered,allocator) or_return
    defer if error!=nil {delete(actions.layers,allocator);actions={}}
    actions.actions=make([]Action_Definition,layered*len(gestures),allocator) or_return
    layer :: proc(out:^Stack_Layer,name:string,over:Bone_Ref,depth:int=0) {
        out^=STACK_LAYER_DEFAULT;out.over[0]={over,u8(clamp(depth,0,255))};base.text_set(out.name[:],name)
    }
    define :: proc(out:^Action_Definition,clip,layer:string,suffix:="") {
        out^=ACTION_DEFINITION_DEFAULT;out.fade_in,out.fade_out=.2,.25
        named:[len(out.name)]u8
        base.text_set(out.name[:],fmt.bprintf(named[:],"%s%s",clip,suffix));base.text_set(out.clip[:],clip);base.text_set(out.layer[:],layer)
    }
    at:=0
    layer(&actions.layers[at],"Upper_Body",over,count+1);at+=1
    if arm_l.path[0]!=0 {layer(&actions.layers[at],"Arm_L",arm_l);at+=1}
    if arm_r.path[0]!=0 {layer(&actions.layers[at],"Arm_R",arm_r)}
    at=0
    for clip in gestures {
        define(&actions.actions[at],clip,"Upper_Body");at+=1
        if arm_l.path[0]!=0 {define(&actions.actions[at],clip,"Arm_L"," Arm_L");at+=1}
        if arm_r.path[0]!=0 {define(&actions.actions[at],clip,"Arm_R"," Arm_R");at+=1}
    }
    return actions,true,nil
}

// Turns and stretches the legs of the body toward the velocity of its Character. False, with warp
// as it was, for a body without a pelvis and a complete leg.
calibrate_warp :: proc(body:lib.Body_Map,warp:^Pose_Warp_Profile) -> bool {
    if !calibrate_mapped(body,.Pelvis,.Hip_L,.Knee_L,.Foot_L) && !calibrate_mapped(body,.Pelvis,.Hip_R,.Knee_R,.Foot_R) {return false}
    warp.orientation,warp.stride=true,true;warp.max_angle=mm.PI*.4;warp.min_stride,warp.max_stride=.05,1.5
    return true
}

// The search of a locomotion: a loop keeps its phase and a body that does not move stands, since
// searching inside a loop every tick, or walking against a wall, would restart the same frames and
// freeze the legs.
calibrate_locomotion :: proc(info:^Match_Info) {
    info.keep_loop_phase,info.stationary_speed=true,CALIBRATE_STATIONARY_SPEED
}

// How a clip moves, by the words of its name.
Clip_Class :: enum u8 {None,Walking,Landing,Falling,Jumping,Swimming,Flying,Crouching,Sliding}
// The locomotion mode each class plays in, by its name in Locomotion_Mode.
CLIP_CLASS_MODES :: [Clip_Class]string{.None="",.Walking="walking",.Landing="walking",.Falling="falling",.Jumping="falling",.Swimming="swimming",.Flying="flying",.Crouching="crouching",.Sliding="sliding"}

// The class of a clip by the words of its name (split at separators, case and digits, so a word
// starts a token: Walk_Fwd, JogStart, MM_Land): land, a fall or air loop, jump or takeoff, swim,
// fly, slide, crouch, and idle, stand, walk, jog, run or sprint. A start, stop, turn or pivot does
// not loop.
clip_class :: proc(name:string) -> (class:Clip_Class,loop:bool) {
    words:=make([dynamic]string,context.temp_allocator)
    start:=-1
    for i in 0..=len(name) {
        c:=name[i] if i<len(name) else 0
        letter:=c>='a' && c<='z' || c>='A' && c<='Z';digit:=c>='0' && c<='9'
        if start>=0 && (!letter && !digit || i>start && c>='A' && c<='Z' && name[i-1]>='a' && name[i-1]<='z' || i>start && digit!=(name[i-1]>='0' && name[i-1]<='9')) {
            append(&words,strings.to_lower(name[start:i],context.temp_allocator));start=-1
        }
        if start<0 && (letter || digit) {start=i}
    }
    has :: proc(words:[]string,prefixes:..string) -> bool {
        for word in words {for prefix in prefixes {if strings.has_prefix(word,prefix) {return true}}}
        return false
    }
    loop=!has(words[:],"start","stop","turn","pivot")
    takeoff:=strings.contains(strings.concatenate(words[:],context.temp_allocator),"takeoff")
    switch {
    case has(words[:],"land"): return .Landing,false
    case has(words[:],"fall","air") || has(words[:],"jump") && has(words[:],"loop"): return .Falling,true
    case has(words[:],"jump") || takeoff: return .Jumping,false
    case has(words[:],"swim"): return .Swimming,loop
    case has(words[:],"fly","flight","hover"): return .Flying,loop
    case has(words[:],"slid"): return .Sliding,loop
    case has(words[:],"crouch"): return .Crouching,loop
    case has(words[:],"idle","stand","breath","walk","jog","run","sprint"): return .Walking,loop
    }
    return .None,false
}

// Whether a clip of the class enters its mode (a landing, a jump, the start of a slide).
clip_class_entry :: proc(class:Clip_Class,loop:bool) -> bool {
    return class==.Landing || class==.Jumping || class==.Sliding && !loop
}

// The locomotion modes of the project: the names of Locomotion_Mode, the type of the physics
// plugin, found by its name in the World. Empty without that plugin.
locomotion_modes :: proc(info:^core.World_Info) -> []core.Name_Info {
    if info==nil {return nil}
    for &entry in info.named_types {if entry.name=="Locomotion_Mode" {return core.names_of(info,entry.type)}}
    return nil
}
// The value of a mode named name, in any case.
locomotion_mode_value :: proc(modes:[]core.Name_Info,name:string) -> (u16,bool) {
    if name=="" {return 0,false}
    for mode in modes {if strings.equal_fold(mode.name,name) && mode.value>=0 && mode.value<=31 {return u16(mode.value),true}}
    return 0,false
}
locomotion_mode_name :: proc(modes:[]core.Name_Info,value:u16) -> (string,bool) {
    for mode in modes {if mode.value==i64(value) {return mode.name,true}}
    return "",false
}

// The .character of a skeleton and the clips of an .anim (animation, the view of library): the
// modifiers of its body, the clips whose names say how they move as its locomotion in the modes
// of info (speeds measured when it loads), the warping of its stride, and gestures, clips of the
// library named by the caller, over the upper body and each arm. False for a skeleton without a
// body, more locomotion clips or gestures than a .character takes, a gesture the library does not
// have, a body without a spine for gestures, or without memory. The slices are from allocator
// (character_calibrate_free).
character_calibrate :: proc(skeleton:asset.Skeleton_View,animation:asset.Animation_View,library:base.Asset_Id,info:^core.World_Info,gestures:[]string=nil,allocator:=context.allocator) -> (set:Character_Set,ok:bool) {
    body,_:=calibrate_body(skeleton,context.temp_allocator) or_return
    for gesture in gestures {
        found:=false
        for &clip in animation.clips {found||=base.text_get(clip.name[:])==gesture}
        if !found {return}
    }
    modes:=locomotion_modes(info)
    // The mode of each clip of the library, -1 for one that does not move the body.
    mode_of :: proc(modes:[]core.Name_Info,clip:^asset.Animation_Clip) -> (mode:int,class:Clip_Class,loop:bool) {
        class,loop=clip_class(base.text_get(clip.name[:]))
        names:=CLIP_CLASS_MODES
        value,known:=locomotion_mode_value(modes,names[class])
        return int(value) if known else -1,class,loop
    }
    count:=0
    for &clip in animation.clips {if mode,_,_:=mode_of(modes,&clip);mode>=0 {count+=1}}
    if count>MATCH_CLIPS {return}
    set=character_set_make(library)
    defer if !ok {character_calibrate_free(&set,allocator)}
    calibrated,error:=calibrate_pose(skeleton,body,CALIBRATE_ALL,allocator)
    if error!=nil {return}
    set.pose=calibrated.pose
    if count>0 && calibrate_mapped(body,.Foot_L,.Foot_R,.Pelvis) {
        clips,taken:=make([]Match_Source,count,allocator)
        if taken!=nil {return}
        set.match.clips=clips
        at:=0
        for &clip in animation.clips {
            mode,class,loop:=mode_of(modes,&clip)
            if mode<0 {continue}
            clips[at]={clip=clip.name,modes=u32(1)<<uint(mode),loop=loop,entry=clip_class_entry(class,loop)}
            at+=1
        }
        calibrate_locomotion(&set.match.info)
        calibrate_warp(body,&set.motion.warp)
    }
    if len(gestures)>0 {
        actions,spined,taken:=calibrate_gestures(skeleton,body,gestures,allocator)
        if !spined || taken!=nil {return}
        set.actions=actions
    }
    ok=character_check(set)
    return
}

// Frees what character_calibrate took for a set.
character_calibrate_free :: proc(set:^Character_Set,allocator:=context.allocator) {
    delete(set.pose.look,allocator);delete(set.pose.ik,allocator);delete(set.pose.grounding.legs,allocator)
    delete(set.match.clips,allocator);delete(set.actions.layers,allocator);delete(set.actions.actions,allocator)
    set^={}
}

// The reference of a part of the body: its label when the skeleton keeps its body, which the rig
// then follows, else the path of its bone; empty for a part the body does not map.
@(private="file")
calibrate_bone :: proc(skeleton:asset.Skeleton_View,body:lib.Body_Map,part:lib.Body_Part) -> (ref:Bone_Ref) {
    index:=body.bones[part]
    if index<0 {return}
    if skeleton.body!=nil {
        names:=lib.BODY_PART_NAMES
        at:=copy(ref.path[:],BODY_LABEL)
        copy(ref.path[at:],names[part])
        return
    }
    base.text_set(ref.path[:],base.text_get(skeleton.bones[index].path[:]))
    return
}

// The body with the parts it maps past the bones of the skeleton left unmapped.
@(private="file")
calibrate_inside :: proc(body:lib.Body_Map,bones:int) -> lib.Body_Map {
    body:=body
    for &bone in body.bones {if int(bone)>=bones {bone=-1}}
    return body
}

@(private="file")
calibrate_up :: proc(body:lib.Body_Map) -> mm.Vec3 {return body.up if lib.body_up_valid(body.up) else {0,1,0}}

// The rest pose of the skeleton in its space.
@(private="file")
calibrate_rest :: proc(skeleton:asset.Skeleton_View,allocator:=context.temp_allocator) -> (world:[]mm.Transform,error:runtime.Allocator_Error) {
    rest:=make([]mm.Transform,len(skeleton.bones),allocator) or_return
    parents:=make([]i32,len(skeleton.bones),allocator) or_return
    for &bone,i in skeleton.bones {rest[i],parents[i]={bone.translation,bone.rotation,bone.scale},bone.parent}
    world=make([]mm.Transform,len(rest),allocator) or_return
    lib.pose_world(parents,rest,world)
    return
}
