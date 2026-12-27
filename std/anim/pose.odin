package mirai_anim

import "core:math/linalg"
import "core:simd"
import math "mirai:std/math"

@(private)
Pose_F4 :: #simd[4]f32

// Adds a value and, in w, its weight.
@(private)
pose_accumulate_vector :: #force_inline proc "contextless" (sum:^math.Vec4,value:Pose_F4,weight:f32) {
    sum^=transmute(math.Vec4)(transmute(Pose_F4)sum^+simd.replace(value,3,1)*weight)
}

// A rotation of a clip that waits to be added with three more.
@(private)
Pose_Turn :: struct {bone:^Bone_Blend,value:math.Vec4}

// Adds the rotations to their bones, four at a time, each on the side of what its bone holds.
@(private)
pose_accumulate_turns :: proc "contextless" (turns:[]Pose_Turn,weight:f32) #no_bounds_check {
    apart:=len(turns)==4
    if apart {
        a,b,c,d:=turns[0].bone,turns[1].bone,turns[2].bone,turns[3].bone
        apart=a!=b && a!=c && a!=d && b!=c && b!=d && c!=d
    }
    if !apart {
        // A clip that turns a bone twice adds the second to what the first gave.
        for turn in turns {
            sum,value:=transmute(Pose_F4)turn.bone.rotation,transmute(Pose_F4)turn.value
            signed:= -weight if simd.reduce_add_ordered(sum*value)<0 else weight
            turn.bone.rotation=transmute(math.Vec4)(sum+value*signed)
            turn.bone.turned+=weight
        }
        return
    }
    sums,values:[4]Pose_F4=---,---
    for turn,i in turns {sums[i],values[i]=transmute(Pose_F4)turn.bone.rotation,transmute(Pose_F4)turn.value}
    x,y,z,w:=pose_transpose(sums[0]*values[0],sums[1]*values[1],sums[2]*values[2],sums[3]*values[3])
    signed:=simd.to_array(simd.select(simd.lanes_lt(x+y+z+w,Pose_F4(0)),Pose_F4(-weight),Pose_F4(weight)))
    for turn,i in turns {
        turn.bone.rotation=transmute(math.Vec4)(sums[i]+values[i]*signed[i])
        turn.bone.turned+=weight
    }
}

// Four vectors as four lanes of each component, and back.
@(private)
pose_transpose :: #force_inline proc "contextless" (a,b,c,d:Pose_F4) -> (x,y,z,w:Pose_F4) {
    ab,cd:=simd.shuffle(a,b,0,4,1,5),simd.shuffle(c,d,0,4,1,5)
    ef,gh:=simd.shuffle(a,b,2,6,3,7),simd.shuffle(c,d,2,6,3,7)
    return simd.shuffle(ab,cd,0,1,4,5),simd.shuffle(ab,cd,2,3,6,7),simd.shuffle(ef,gh,0,1,4,5),simd.shuffle(ef,gh,2,3,6,7)
}

// What a clip blends for a target instead of its tracks, on the channels it keeps: the root of a
// clip moved in place stays at its reference even while the clip fades out.
Pose_Lock :: struct {
    target:u64,
    position,rotation:bool,
    value:math.Transform,
}

// What the clips of a rig blend for each of its bones: the caller says once, by track of the
// library, which bone each track moves (library_track_bones). bones_blend keeps the weighted sum
// of each channel and its weight, so clips that do not move the same bones mix, and the caller
// mixes toward a base value by the weight when the total is below 1; bones_blend_additive keeps
// what additive clips put on top, a sum or for a rotation the product of their turns. A channel
// nothing gave has weight 0.
Bone_Blend :: struct {
    position,scale:math.Vec4, // w: the weight of the channel
    rotation:math.Vec4,
    turned:f32, // the weight of the rotation
}

// By track of the library, the bone of names its target is (the first of that name), -1 for a
// track that moves none: what bones_blend takes. False when out does not hold a place a track.
library_track_bones :: proc "contextless" (lib:^Library,names:[]u64,out:[]i32) -> bool {
    if lib==nil || lib.track_count<0 || lib.track_count>len(lib.tracks) || len(out)<lib.track_count {return false}
    for track,t in lib.tracks[:lib.track_count] {
        out[t]=-1
        if track.slot!=0 || u8(track.property)>u8(Property.Scale) {continue}
        for name,bone in names {if name==track.target {out[t]=i32(bone);break}}
    }
    return true
}

// The bone a track of the library moves, by track_bones: -1 for a track that moves none of `count`.
@(private)
track_bone :: #force_inline proc "contextless" (count:int,track_bones:[]i32,track:int) -> int {
    if track<0 || track>=len(track_bones) {return -1}
    bone:=int(track_bones[track])
    return bone if bone>=0 && bone<count else -1
}

// Adds every track of the player's clip that moves a bone, sampled at its time, with the weight
// of the player times `scale`. Rotations are aligned to the hemisphere of what the bone already
// holds, so opposite signs of one rotation agree.
bones_blend :: proc "contextless" (bones:[]Bone_Blend,track_bones:[]i32,lib:^Library,p:Player,scale:f32=1,lock:Pose_Lock={}) {
    if !clip_valid(lib,p.clip) {return}
    weight:=p.weight*scale
    if weight<=0 {return}
    first:=int(lib.clips[p.clip-1].first_track)
    reader:Clip_Reader=---
    clip_reader(&reader,lib,p.clip,player_time(lib,p))
    tracks:=clip_tracks(lib,p.clip)
    for clip_reader_fill(&reader) {
        turns:[4]Pose_Turn=---
        waiting:=0
        for value,k in reader.chunk[:reader.count] {
            i:=reader.slots[k]
            at:=track_bone(len(bones),track_bones,first+i)
            if at<0 {continue}
            value,bone,track:=value,&bones[at],&tracks[i]
            locked:=track.target==lock.target && track.slot==0
            #partial switch track.property {
            case .Position:
                if locked && lock.position {value.xyz=lock.value.position}
                pose_accumulate_vector(&bone.position,transmute(Pose_F4)value,weight)
            case .Rotation:
                if locked && lock.rotation {value=quat_vec4(lock.value.rotation)}
                turns[waiting]={bone,value};waiting+=1
                if waiting==len(turns) {pose_accumulate_turns(turns[:],weight);waiting=0}
            case .Scale:
                pose_accumulate_vector(&bone.scale,transmute(Pose_F4)value,weight)
            }
        }
        pose_accumulate_turns(turns[:waiting],weight)
    }
}
// The clips of the fader, each with its weight.
bones_fader_blend :: proc "contextless" (bones:[]Bone_Blend,track_bones:[]i32,lib:^Library,f:Fader) {
    f:=f
    bones_blend(bones,track_bones,lib,f.current,fader_current_weight(f))
    for o in f.outgoing[:f.outgoing_count] {bones_blend(bones,track_bones,lib,o.player,fade_out_weight(o))}
}

// Adds what an additive clip changes for each bone at the player's time from the pose at
// `reference` seconds of `from` (0: of the clip itself), with the weight of the player times
// `scale`, on top of what the other clips blend. A bone `from` does not move is measured from the
// clip itself at `reference`. references is the caller's room to pair each bone with its track of
// `from`: three places a bone. False, with nothing added, when `from` is given and it is short.
bones_blend_additive :: proc "contextless" (bones:[]Bone_Blend,track_bones:[]i32,lib:^Library,p:Player,reference:f32=0,scale:f32=1,from:Clip=0,references:[]i32=nil) -> bool {
    if !clip_valid(lib,p.clip) {return true}
    weight:=p.weight*scale
    if weight<=0 {return true}
    others:[]Track
    if from!=0 && clip_valid(lib,from) {
        if len(references)<len(bones)*3 {return false}
        others=clip_tracks(lib,from)
        paired:=references[:len(bones)*3]
        for &place in paired {place=0}
        start:=int(lib.clips[from-1].first_track)
        for other,j in others {
            if u8(other.property)>u8(Property.Scale) {continue}
            at:=track_bone(len(bones),track_bones,start+j)
            if at<0 {continue}
            place:=&paired[at*3+int(other.property)]
            if place^==0 {place^=i32(j+1)}
        }
    }
    first:=int(lib.clips[p.clip-1].first_track)
    reader:Clip_Reader=---
    clip_reader(&reader,lib,p.clip,player_time(lib,p))
    tracks:=clip_tracks(lib,p.clip)
    for {
        i,now,more:=clip_reader_next(&reader)
        if !more {break}
        at:=track_bone(len(bones),track_bones,first+i)
        if at<0 {continue}
        bone:=&bones[at]
        track:=tracks[i]
        if u8(track.property)>u8(Property.Scale) {continue}
        source:=track
        if others!=nil {
            if paired:=int(references[at*3+int(track.property)]);paired>0 {source=others[paired-1]}
        }
        rest:=clip_evaluate(lib,source,reference)
        #partial switch track.property {
        case .Position:
            pose_accumulate_vector(&bone.position,transmute(Pose_F4)now-transmute(Pose_F4)rest,weight)
        case .Rotation:
            turn:=math.quat_slerp(1,conj(vec4_quat(rest))*vec4_quat(now),weight)
            bone.rotation=quat_vec4((vec4_quat(bone.rotation) if bone.turned>0 else 1)*turn);bone.turned+=weight
        case .Scale:
            pose_accumulate_vector(&bone.scale,transmute(Pose_F4)now-transmute(Pose_F4)rest,weight)
        }
    }
    return true
}

// What bones_blend gave a channel of a bone: its weighted average, normalized for a rotation, and
// the weight that blended it. False for a channel no clip gave.
bone_position :: #force_inline proc "contextless" (bone:Bone_Blend) -> (value:math.Vec3,weight:f32,ok:bool) {
    if !(bone.position.w>0) {return}
    return bone.position.xyz/bone.position.w,bone.position.w,true
}
bone_rotation :: #force_inline proc "contextless" (bone:Bone_Blend) -> (value:math.Quat,weight:f32,ok:bool) {
    if !(bone.turned>0) {return 1,0,false}
    return linalg.normalize0(vec4_quat(bone.rotation)),bone.turned,true
}
bone_scale :: #force_inline proc "contextless" (bone:Bone_Blend) -> (value:math.Vec3,weight:f32,ok:bool) {
    if !(bone.scale.w>0) {return}
    return bone.scale.xyz/bone.scale.w,bone.scale.w,true
}
// What bones_blend_additive gave a channel of a bone: the change to put on top.
bone_added_position :: #force_inline proc "contextless" (bone:Bone_Blend) -> (change:math.Vec3,ok:bool) {return bone.position.xyz,bone.position.w>0}
bone_added_rotation :: #force_inline proc "contextless" (bone:Bone_Blend) -> (change:math.Quat,ok:bool) {
    if !(bone.turned>0) {return 1,false}
    return linalg.normalize0(vec4_quat(bone.rotation)),true
}
bone_added_scale :: #force_inline proc "contextless" (bone:Bone_Blend) -> (change:math.Vec3,ok:bool) {return bone.scale.xyz,bone.scale.w>0}

// The local transforms of the bones from what bones_blend gave them, four bones at a time: each
// channel a bone holds goes from rest toward its blended value by the weight that blended it, at
// most 1, times share; the others keep rest. False, with nothing written, when rest or out do not
// hold a place a bone.
bones_transforms :: proc "contextless" (bones:[]Bone_Blend,rest,out:[]math.Transform,share:f32=1) -> bool #no_bounds_check {
    n:=len(bones)
    if len(rest)<n || len(out)<n {return false}
    whole:=n&~3
    for i:=0;i<whole;i+=4 {pose_transforms_4((^[4]Bone_Blend)(&bones[i]),(^[4]math.Transform)(&rest[i]),(^[4]math.Transform)(&out[i]),share)}
    if whole<n {
        last:[4]Bone_Blend
        values:[4]math.Transform
        copy(last[:],bones[whole:n]);copy(values[:],rest[whole:n])
        pose_transforms_4(&last,&values,&values,share)
        copy(out[whole:n],values[:])
    }
    return true
}

// A rotation blended by this much or more shows whole, so the weights of a fade that add up to a
// roundoff under 1 do not turn it again from rest: at most 3e-6 radians.
@(private)
POSE_WHOLE :: 1-1e-6

// rest and out may be the same.
@(private)
pose_transforms_4 :: proc "contextless" (bones:^[4]Bone_Blend,rest,out:^[4]math.Transform,share:f32) {
    F :: Pose_F4
    turns:[4]F=---
    for &bone,i in bones {turns[i]=transmute(F)bone.rotation}
    x,y,z,w:=pose_transpose(turns[0],turns[1],turns[2],turns[3])
    length:=x*x+y*y+z*z+w*w
    inverse:=simd.select(simd.lanes_gt(length,F(0)),F(1)/simd.sqrt(length),F(0))
    turns[0],turns[1],turns[2],turns[3]=pose_transpose(x*inverse,y*inverse,z*inverse,w*inverse)
    positions,scales:[4]F=---,---
    for value,i in rest {
        positions[i]=transmute(F)math.Vec4{value.position.x,value.position.y,value.position.z,0}
        scales[i]=transmute(F)math.Vec4{value.scale.x,value.scale.y,value.scale.z,0}
    }
    pose_vectors_4({transmute(F)bones[0].position,transmute(F)bones[1].position,transmute(F)bones[2].position,transmute(F)bones[3].position},&positions,share)
    pose_vectors_4({transmute(F)bones[0].scale,transmute(F)bones[1].scale,transmute(F)bones[2].scale,transmute(F)bones[3].scale},&scales,share)
    for &bone,i in bones {
        amount:=math.saturate(bone.turned)*share if bone.turned>0 else 0
        rotation:=rest[i].rotation
        if amount>=POSE_WHOLE {rotation=vec4_quat(transmute(math.Vec4)turns[i])} else if amount>0 {
            rotation=math.quat_slerp(rotation,vec4_quat(transmute(math.Vec4)turns[i]),amount)
        }
        out[i]={(transmute(math.Vec4)positions[i]).xyz,rotation,(transmute(math.Vec4)scales[i]).xyz}
    }
}

// The weighted sums of four positions or scales, over the rest values holds and into it.
@(private)
pose_vectors_4 :: #force_inline proc "contextless" (sums:[4]Pose_F4,values:^[4]Pose_F4,share:f32) {
    F :: Pose_F4
    x,y,z,w:=pose_transpose(sums[0],sums[1],sums[2],sums[3])
    held:=simd.lanes_gt(w,F(0))
    amount:=simd.select(held,simd.min(w,F(1))*F(share),F(0))
    if simd.reduce_max(amount)<=0 {return}
    inverse:=F(1)/simd.select(held,w,F(1))
    rx,ry,rz,_:=pose_transpose(values[0],values[1],values[2],values[3])
    moved,whole:=simd.lanes_gt(amount,F(0)),simd.lanes_ge(amount,F(1))
    x,y,z=x*inverse,y*inverse,z*inverse
    x=simd.select(moved,simd.select(whole,x,rx+(x-rx)*amount),rx)
    y=simd.select(moved,simd.select(whole,y,ry+(y-ry)*amount),ry)
    z=simd.select(moved,simd.select(whole,z,rz+(z-rz)*amount),rz)
    values[0],values[1],values[2],values[3]=pose_transpose(x,y,z,F(0))
}

// Clips that fade out at once besides the one fading in.
FADER_OUTGOING :: 3

// A clip that fades out from the weight it had when it was replaced.
Fade_Out :: struct {
    player:Player,
    weight,duration,elapsed:f32,
    ease:math.Ease,
}

// A clip that fades in while the ones it replaced fade out, each over the fade
// it was given. A fade begun during others keeps them going: the pose does not
// jump when a clip starts, however often. Plain data.
Fader :: struct {
    current:Player,
    duration,elapsed:f32, // of the fade in of current
    ease:math.Ease,
    outgoing:[FADER_OUTGOING]Fade_Out, // newest first
    outgoing_count:int,
}

// Starts a clip. With a fade and a clip already playing, the one playing
// fades out over that time from the weight it has now, and the ones that were
// already fading go on; when they are more than FADER_OUTGOING the faintest
// leaves. Without a fade it cuts.
fader_play :: proc "contextless" (f:^Fader,clip:Clip,speed:f32=1,fade:f32=0,ease:math.Ease=.Linear) {
    if fade>0 && f.current.clip!=0 {
        leaving:=Fade_Out{player=f.current,weight=fader_current_weight(f^),duration=fade,ease=ease}
        if f.outgoing_count==FADER_OUTGOING {
            faintest:=0
            for i in 1..<f.outgoing_count {
                if fade_out_weight(f.outgoing[i])<fade_out_weight(f.outgoing[faintest]) {faintest=i}
            }
            copy(f.outgoing[faintest:],f.outgoing[faintest+1:f.outgoing_count])
            f.outgoing_count-=1
        }
        copy(f.outgoing[1:],f.outgoing[:f.outgoing_count])
        f.outgoing[0]=leaving
        f.outgoing_count+=1
    } else {
        f.outgoing_count=0
    }
    f.current=player_make(clip,speed)
    f.duration=max(fade,0);f.elapsed=0;f.ease=ease
}
fader_fading :: #force_inline proc "contextless" (f:Fader) -> bool {return f.outgoing_count>0}
// The weight of `current`: from 0 to 1 over its fade, 1 without one.
fader_current_weight :: proc "contextless" (f:Fader) -> f32 {
    if f.outgoing_count==0 || f.duration<=0 {return 1}
    return math.ease_apply(f.ease,math.saturate(f.elapsed/f.duration))
}
fade_out_weight :: proc "contextless" (o:Fade_Out) -> f32 {
    if o.duration<=0 {return 0}
    return o.weight*(1-math.ease_apply(o.ease,math.saturate(o.elapsed/o.duration)))
}
// Moves the clips of a fade. The one coming in tells its events, from its first instant; those leaving
// tell none, so a step two of them share sounds once.
fader_advance :: proc "contextless" (lib:^Library,f:^Fader,dt:f32,events:[]Event) -> (written,dropped:int) {
    if f==nil || !anim_finite(dt) {return}
    f.elapsed+=dt
    written,dropped=player_advance(lib,&f.current,dt,events)
    kept:=0
    for &o in f.outgoing[:f.outgoing_count] {
        player_advance(lib,&o.player,dt,nil)
        o.elapsed+=dt
        if o.elapsed<o.duration {
            f.outgoing[kept]=o
            kept+=1
        }
    }
    f.outgoing_count=kept
    return
}
