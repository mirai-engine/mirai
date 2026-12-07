package anim

import "core:fmt"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import "mirai:std/base"
import lib "mirai:std/anim"
import mm "mirai:std/math"

// A figure of 21 bones standing on the ground, facing -Z, and a bone that is no part of its body.
@(private="file")
calibrate_test_figure :: proc() -> []asset.Skeleton_Bone {
    Row :: struct {name:string,parent:i32,at:[3]f32}
    rows:=[?]Row{
        {"root",-1,{}},{"pelvis",0,{0,1,0}},{"spine_01",1,{0,1.2,0}},{"neck_01",2,{0,1.5,0}},{"head",3,{0,1.6,0}},
        {"clavicle_l",2,{-.05,1.45,0}},{"upperarm_l",5,{-.2,1.45,0}},{"lowerarm_l",6,{-.45,1.45,.02}},{"hand_l",7,{-.7,1.45,0}},
        {"clavicle_r",2,{.05,1.45,0}},{"upperarm_r",9,{.2,1.45,0}},{"lowerarm_r",10,{.45,1.45,.02}},{"hand_r",11,{.7,1.45,0}},
        {"thigh_l",1,{-.1,.95,0}},{"calf_l",13,{-.1,.5,-.02}},{"foot_l",14,{-.1,.08,0}},{"ball_l",15,{-.1,.02,-.12}},
        {"thigh_r",1,{.1,.95,0}},{"calf_r",17,{.1,.5,-.02}},{"foot_r",18,{.1,.08,0}},{"ball_r",19,{.1,.02,-.12}},
        {"ik_hand_root",0,{}},
    }
    bones:=make([]asset.Skeleton_Bone,len(rows),context.temp_allocator)
    for row,i in rows {
        bone:=&bones[i]
        base.text_set(bone.name[:],row.name)
        path:=row.name if row.parent<0 else fmt.tprintf("%s/%s",base.text_get(bones[row.parent].path[:]),row.name)
        base.text_set(bone.path[:],path);bone.target=base.name_hash(path)
        bone.parent=row.parent;bone.rotation=1;bone.scale={1,1,1}
        bone.translation=row.at-(rows[row.parent].at if row.parent>=0 else {})
    }
    return bones
}

// The figure as its skeleton keeps it: with its body (stored), or without (found from its rest pose).
@(private="file")
calibrate_test_view :: proc(t:^testing.T,stored:bool) -> asset.Skeleton_View {
    bones:=calibrate_test_figure()
    view:=asset.Skeleton_View{bones=bones}
    if !stored {return view}
    map_,detected:=asset.skeleton_body_detect(bones,lib.body_map_empty())
    testing.expect(t,detected)
    body:=new(asset.Skeleton_Body,context.temp_allocator)
    rows:=new([len(lib.Body_Part)]asset.Skeleton_Body_Part,context.temp_allocator)
    count,_:=asset.skeleton_body_rows(bones,map_,body,rows)
    view.body,view.body_parts=body,rows[:count]
    return view
}

@(private="file")
calibrate_near :: proc(a,b:mm.Vec3,tolerance:f32) -> bool {return abs(a.x-b.x)<=tolerance && abs(a.y-b.y)<=tolerance && abs(a.z-b.z)<=tolerance}

@(test)
clip_class_reads_the_words_of_the_name_of_a_clip :: proc(t:^testing.T) {
    cases:=[?]struct {name:string,class:Clip_Class,loop:bool}{
        {"Idle",.Walking,true},{"MM_Walk_Fwd",.Walking,true},{"JogStart",.Walking,false},{"Sprint_Turn_180",.Walking,false},{"running",.Walking,true},
        {"Fall_Loop",.Falling,true},{"InAir",.Falling,true},{"Jump_Loop",.Falling,true},{"Jump_Start",.Jumping,false},{"TakeOff",.Jumping,false},
        {"Jump",.Jumping,false},{"Land",.Landing,false},{"Jump_Land",.Landing,false},{"Swim_Idle",.Swimming,true},{"Fly",.Flying,true},
        {"Crouch_Idle",.Crouching,true},{"Crouch_NE",.Crouching,true},{"CrouchWalk_Fwd",.Crouching,true},{"Slide_Start",.Sliding,false},
        {"KneeSliding",.Sliding,true},{"Slide_Loop",.Sliding,true},
        {"Chair_Sit",.None,false},{"Stairs_Up",.None,false},{"Wave",.None,false},
    }
    for c in cases {
        class,loop:=clip_class(c.name)
        testing.expectf(t,class==c.class && (class==.None || loop==c.loop),"%s: %v loop %v",c.name,class,loop)
    }
    testing.expect(t,clip_class_entry(.Landing,false) && clip_class_entry(.Sliding,false) && !clip_class_entry(.Sliding,true) && !clip_class_entry(.Walking,true))
}

// The pose of a body measured on its rest pose: the head looks along the facing, each arm reaches,
// and each foot keeps its sole and toe above the ground. A skeleton that keeps its body is named by
// its labels; one without, by the paths of its bones.
@(test)
calibrate_pose_measures_look_arms_and_feet_on_the_rest_pose :: proc(t:^testing.T) {
    for stored in ([2]bool{false,true}) {
        view:=calibrate_test_view(t,stored)
        body,detected,found:=calibrate_body(view,context.temp_allocator)
        if !testing.expect(t,found && detected!=stored) {return}
        c,_:=calibrate_pose(view,body,CALIBRATE_ALL,context.temp_allocator)
        testing.expect(t,c.look && c.arms==2 && c.feet && len(c.pose.look)==1 && len(c.pose.ik)==2 && len(c.pose.grounding.legs)==2)
        if !c.look || c.arms!=2 || !c.feet {continue}
        head,hand:=base.text_get(c.pose.look[0].bone.path[:]),base.text_get(c.pose.ik[0].end.path[:])
        testing.expectf(t,head==("@head" if stored else "root/pelvis/spine_01/neck_01/head"),"head %s",head)
        testing.expectf(t,hand==("@hand_l" if stored else "root/pelvis/spine_01/clavicle_l/upperarm_l/lowerarm_l/hand_l"),"hand %s",hand)
        look:=c.pose.look[0]
        testing.expect(t,!look.enabled && look.use_up && abs(look.max_angle-70*mm.RAD_PER_DEG)<1e-5)
        testing.expectf(t,calibrate_near(look.forward,mm.FORWARD,1e-4) && calibrate_near(look.up,{0,1,0},1e-4),"look %v %v",look.forward,look.up)
        testing.expect(t,!c.pose.ik[0].enabled && !c.pose.ik[1].enabled && c.pose.ik[0].pole.y<0)
        for leg in c.pose.grounding.legs {
            testing.expectf(t,abs(leg.sole_height-.08)<1e-4 && abs(leg.contact_offset-.02)<1e-4 && calibrate_near(leg.foot_up,{0,1,0},1e-4),"leg %v",leg)
            // The body names its legs.
            testing.expect(t,leg.foot=={})
        }
        testing.expect(t,pose_profile_check(c.pose))
    }
    // Only what is asked; a body without legs is not grounded.
    view:=calibrate_test_view(t,false)
    body,_,_:=calibrate_body(view,context.temp_allocator)
    c,_:=calibrate_pose(view,body,{.Look},context.temp_allocator)
    testing.expect(t,c.look && c.arms==0 && !c.feet && len(c.pose.ik)==0 && len(c.pose.grounding.legs)==0)
    body.bones[.Foot_R]=-1
    c,_=calibrate_pose(view,body,CALIBRATE_ALL,context.temp_allocator)
    testing.expect(t,!c.feet && len(c.pose.grounding.legs)==0 && c.arms==2)
    // A body of another skeleton: what it maps past these bones is no part.
    body.bones[.Head],body.bones[.Hand_L]=500,i32(len(view.bones))
    c,_=calibrate_pose(view,body,CALIBRATE_ALL,context.temp_allocator)
    testing.expect(t,!c.look && c.arms==1)
}

@(test)
calibrate_gestures_play_over_the_upper_body_and_each_arm :: proc(t:^testing.T) {
    view:=calibrate_test_view(t,true)
    body,_,_:=calibrate_body(view,context.temp_allocator)
    actions,ok,_:=calibrate_gestures(view,body,{"Wave","Point"},context.temp_allocator)
    if !testing.expect(t,ok && len(actions.layers)==3 && len(actions.actions)==6) {return}
    testing.expect(t,base.text_get(actions.layers[0].over[0].bone.path[:])=="@upper_body" && actions.layers[0].over[0].depth>1)
    testing.expect(t,base.text_get(actions.layers[1].over[0].bone.path[:])=="@arm_l" && base.text_get(actions.layers[2].over[0].bone.path[:])=="@arm_r")
    testing.expect(t,base.text_get(actions.actions[1].name[:])=="Wave Arm_L" && base.text_get(actions.actions[1].clip[:])=="Wave" && base.text_get(actions.actions[1].layer[:])=="Arm_L")
    testing.expect(t,action_profile_check(actions))
    many:=make([]string,CALIBRATE_GESTURES+1,context.temp_allocator)
    for &name,i in many {name=fmt.tprintf("Wave_%d",i)}
    _,ok,_=calibrate_gestures(view,body,many,context.temp_allocator)
    testing.expect(t,!ok,"more gestures than a .character takes")
    body.bones[.Neck],body.bones[.Head]=-1,-1
    _,ok,_=calibrate_gestures(view,body,{"Wave"},context.temp_allocator)
    testing.expect(t,!ok,"a body without a spine")
}

Calibrate_Test_Mode :: distinct u16

// A .character from a skeleton and the names of its clips: locomotion by the modes of the project,
// entries marked, the warping of the stride, the modifiers of the body and the gestures asked for.
@(test)
character_calibrate_makes_a_valid_set_from_a_skeleton_and_the_names_of_its_clips :: proc(t:^testing.T) {
    view:=calibrate_test_view(t,true)
    clips:=make([]asset.Animation_Clip,5,context.temp_allocator)
    for name,i in ([5]string{"Idle","Walk_Fwd","Jump_Land","Wave","Sit"}) {base.text_set(clips[i].name[:],name)}
    library:=base.Asset_Id{9,9}
    info:core.World_Info
    types:=[1]core.Named_Type_Info{{type=Calibrate_Test_Mode,name="Locomotion_Mode"}}
    names:=[4]core.Name_Info{}
    for name,i in ([4]string{"FALLING","WALKING","FLYING","SWIMMING"}) {names[i]={type=Calibrate_Test_Mode,value=i64(i),name=name}}
    info.named_types,info.names=types[:],names[:]

    set,ok:=character_calibrate(view,{clips=clips},library,&info,{"Wave"},context.temp_allocator)
    if !testing.expect(t,ok) {return}
    testing.expect(t,set.info.animation==library && len(set.pose.look)==1 && len(set.pose.ik)==2 && len(set.pose.grounding.legs)==2)
    if testing.expect_value(t,len(set.match.clips),3) {
        idle,walk,land:=set.match.clips[0],set.match.clips[1],set.match.clips[2]
        testing.expect(t,base.text_get(idle.clip[:])=="Idle" && idle.modes==1<<1 && idle.loop && !idle.entry && idle.speed==0)
        testing.expect(t,base.text_get(walk.clip[:])=="Walk_Fwd" && walk.loop)
        testing.expect(t,base.text_get(land.clip[:])=="Jump_Land" && land.modes==1<<1 && land.entry && !land.loop)
    }
    testing.expect(t,set.match.info.keep_loop_phase && set.match.info.stationary_speed==CALIBRATE_STATIONARY_SPEED)
    testing.expect(t,set.motion.warp.stride && set.motion.warp.orientation)
    testing.expect(t,len(set.actions.actions)==3 && base.text_get(set.actions.actions[0].clip[:])=="Wave")
    // It is the document of a .character as written and read back.
    asset_types:asset.Types;asset.types_init(&asset_types);defer asset.types_destroy(&asset_types)
    doc:asset.Document
    if testing.expect_value(t,character_document(&doc,&asset_types,{5,5},set,context.temp_allocator),asset.Error.None) {
        bytes,_:=asset.document_bytes(&doc,context.temp_allocator)
        asset.document_destroy(&doc)
        file:asset.Asset
        if testing.expect_value(t,asset.asset_open(&file,bytes,context.temp_allocator),asset.Error.None) {
            read,error:=character_view(&file,&asset_types)
            testing.expect(t,error==.None && len(read.match.clips)==3 && len(read.pose.grounding.legs)==2 && base.text_get(read.pose.look[0].bone.path[:])=="@head")
            asset.asset_close(&file)
        }
    }

    // Without the modes of the physics plugin it has no locomotion; a gesture it lacks is refused.
    set,ok=character_calibrate(view,{clips=clips},library,nil,nil,context.temp_allocator)
    testing.expect(t,ok && len(set.match.clips)==0 && len(set.actions.actions)==0 && len(set.pose.ik)==2)
    _,ok=character_calibrate(view,{clips=clips},library,&info,{"Nod"},context.temp_allocator)
    testing.expect(t,!ok)
}
