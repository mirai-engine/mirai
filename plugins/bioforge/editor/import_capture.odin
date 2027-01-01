package bioforge_editor

import "core:fmt"
import "core:math/linalg"
import "core:strconv"
import "core:strings"
import "mirai:asset"
import "mirai:std/anim"
import "mirai:std/base"
import mm "mirai:std/math"
import s "mirai:std/serial"

Capture_Error :: enum {
    None, Read, Too_Large, Invalid, Version, Unknown, Time, Out_Of_Memory, Animation, Verify, Write,
}

CAPTURE_MAX_BYTES :: 128<<20
CAPTURE_MAX_FRAMES :: 36000
// First 20 in hm08 bake order. MediaPipe includes _neutral instead of ARKit tongueOut.
CAPTURE_MORPHS :: [?]string{
    "eyeBlinkLeft","eyeBlinkRight","eyeWideLeft","eyeWideRight","browDownLeft",
    "browDownRight","browInnerUp","mouthSmileLeft","mouthSmileRight","mouthFrownLeft",
    "mouthFrownRight","jawOpen","mouthFunnel","mouthPucker","mouthStretchLeft",
    "mouthStretchRight","cheekPuff","noseSneerLeft","noseSneerRight","lipUpperUp",
    "mouthUpperUpLeft","mouthUpperUpRight","browOuterUpLeft","browOuterUpRight",
    "cheekSquintLeft","cheekSquintRight","eyeLookDownLeft","eyeLookDownRight",
    "eyeLookInLeft","eyeLookInRight","eyeLookOutLeft","eyeLookOutRight",
    "eyeLookUpLeft","eyeLookUpRight","eyeSquintLeft","eyeSquintRight","jawForward",
    "jawLeft","jawRight","mouthClose","mouthDimpleLeft","mouthDimpleRight","mouthLeft",
    "mouthLowerDownLeft","mouthLowerDownRight","mouthPressLeft","mouthPressRight",
    "mouthRight","mouthRollLower","mouthRollUpper","mouthShrugLower","mouthShrugUpper",
    "tongueOut","_neutral",
}
CAPTURE_BONES :: [?]string{
    "head","jaw","eye_l","eye_r","spine_01","spine_02","spine_03","neck_01",
    "upperarm_l","upperarm_r","lowerarm_l","lowerarm_r","thigh_l","thigh_r","calf_l","calf_r",
}
Capture_Frame :: struct {
    time:f32,
    weights:[len(CAPTURE_MORPHS)]f32,
    rotations:[len(CAPTURE_BONES)]mm.Quat,
}
Capture :: struct {
    frames:[dynamic]Capture_Frame,
    fps:f32,
    neutral:int,
    morphs,bones:u64,
}

capture_number :: proc(r:^s.Text_Reader,lo,hi:f32) -> (f32,Capture_Error) {
    token,ok:=s.text_number(r)
    if !ok || len(token)>64 {return 0,.Invalid}
    digits:=token
    if digits[0]=='-' {digits=digits[1:]}
    if len(digits)>1 && digits[0]=='0' && digits[1]>='0' && digits[1]<='9' {return 0,.Invalid}
    v,valid:=strconv.parse_f64(token)
    if !valid || !(v>=f64(lo) && v<=f64(hi)) {return 0,.Invalid}
    return f32(v),.None
}

capture_vector :: proc(r:^s.Text_Reader,v:[]f32,limit:f32) -> Capture_Error {
    if !s.text_expect(r,'[') {return .Invalid}
    for &x,i in v {
        if i>0 && !s.text_expect(r,',') {return .Invalid}
        x=capture_number(r,-limit,limit) or_return
    }
    if !s.text_expect(r,']') {return .Invalid}
    return .None
}

capture_field :: proc(r:^s.Text_Reader,names:[]string,seen:^u64) -> (int,Capture_Error) {
    if seen^!=0 && !s.text_expect(r,',') {return 0,.Invalid}
    name,ok:=s.text_string(r)
    if !ok || !s.text_expect(r,':') {return 0,.Invalid}
    for field,i in names {
        if name!=field {continue}
        bit:=u64(1)<<uint(i)
        if seen^&bit!=0 {return 0,.Invalid}
        seen^|=bit
        return i,.None
    }
    return 0,.Unknown
}

capture_frame :: proc(r:^s.Text_Reader,c:^Capture,f:^Capture_Frame) -> Capture_Error {
    fields:=[]string{"time","head_rot_deg","jaw_open","eye_look_l","eye_look_r",
                     "blendshapes","body_rotations"}
    if !s.text_expect(r,'{') {return .Invalid}
    seen,morphs,bones:u64
    morph_names,bone_names:=CAPTURE_MORPHS,CAPTURE_BONES
    jaw:f32
    for !s.text_accept(r,'}') {
        i:=capture_field(r,fields,&seen) or_return
        switch i {
        case 0: f.time=capture_number(r,0,86400) or_return
        case 2: jaw=capture_number(r,0,1) or_return
        case 1,3,4:
            angles:mm.Vec3
            capture_vector(r,angles[:i==1?3:2],360) or_return
            f.rotations[i==1?0:i-1]=mm.quat_from_euler(angles*(3.14159265/180))
        case 5,6:
            if !s.text_expect(r,'{') {return .Invalid}
            for !s.text_accept(r,'}') {
                if i==5 {
                    j:=capture_field(r,morph_names[:],&morphs) or_return
                    f.weights[j]=capture_number(r,0,1) or_return
                } else {
                    j:=capture_field(r,bone_names[:],&bones) or_return
                    if j<4 {return .Invalid}
                    v:mm.Vec4
                    capture_vector(r,v[:],1) or_return
                    if abs(linalg.dot(v,v)-1)>.01 {return .Invalid}
                    f.rotations[j]=linalg.normalize(quaternion(x=v.x,y=v.y,z=v.z,w=v.w))
                }
            }
        }
    }
    if seen&63!=63 || morphs==0 {return .Invalid}
    if len(c.frames)>0 && bones!=c.bones {return .Invalid}
    c.bones=bones
    c.morphs|=morphs
    // Android may send jaw_open alone, or an independent morph and joint drive.
    if morphs&(1<<11)==0 {f.weights[11]=jaw}
    if morphs&(1<<19)==0 {f.weights[19]=(f.weights[20]+f.weights[21])*.5}
    f.rotations[1]=mm.quat_axis_angle({1,0,0},-jaw*.49)
    return .None
}

// The caller owns the returned frames. No strings borrow the source buffer.
bfcap_parse :: proc(text:string) -> (out:Capture,err:Capture_Error) {
    if len(text)>CAPTURE_MAX_BYTES {return {},.Too_Large}
    r:s.Text_Reader
    s.text_reader_init(&r,text)
    defer s.text_reader_destroy(&r)
    c:Capture
    defer if err!=.None {delete(c.frames)}
    fields:=[]string{"bfcap_version","fps","source","neutral_frame","frames"}
    seen:u64
    if !s.text_expect(&r,'{') {return {},.Invalid}
    for !s.text_accept(&r,'}') {
        i:=capture_field(&r,fields,&seen) or_return
        switch i {
        case 0,3:
            token,ok:=s.text_number(&r)
            if !ok || len(token)>10 || len(token)>1 && token[0]=='0' {return {},.Invalid}
            n,valid:=strconv.parse_uint(token,10)
            if !valid {return {},.Invalid}
            if i==0 && n!=1 {return {},.Version}
            if i==3 {c.neutral=int(n)}
        case 1: c.fps=capture_number(&r,1,240) or_return
        case 2:
            source,ok:=s.text_string(&r)
            if !ok || source!="android_mediapipe" {return {},.Invalid}
        case 4:
            if !s.text_expect(&r,'[') {return {},.Invalid}
            for !s.text_accept(&r,']') {
                n:=len(c.frames)
                if n>=CAPTURE_MAX_FRAMES {return {},.Too_Large}
                if n>0 && !s.text_expect(&r,',') {return {},.Invalid}
                f:Capture_Frame
                capture_frame(&r,&c,&f) or_return
                if n>0 && f.time-c.frames[n-1].time<.0001 {return {},.Time}
                if _,e:=append(&c.frames,f);e!=nil {return {},.Out_Of_Memory}
            }
        }
    }
    if seen!=31 || !s.text_end(&r) || r.offset!=len(text) ||
       len(c.frames)<2 || c.neutral>=len(c.frames) {return {},.Invalid}
    return c,.None
}

One_Euro :: struct {raw,value,speed:f32}

// dt in seconds. A 1 Hz derivative filter raises the signal cutoff with motion.
one_euro_smooth :: proc(f:^One_Euro,x,dt:f32) -> f32 {
    if dt<=0 {f^={raw=x,value=x};return x}
    step:=6.2831853*dt
    f.speed+=((x-f.raw)/dt-f.speed)*step/(1+step)
    f.raw=x
    gain:=step*(1+14*abs(f.speed))
    f.value+=(x-f.value)*gain/(1+gain)
    return f.value
}

capture_keys :: proc(c:^Capture,index:int,rotation:bool,keys:[]anim.Keyframe) {
    rest:=&c.frames[c.neutral]
    filters:[4]One_Euro
    previous:mm.Vec4
    for &frame,i in c.frames {
        dt:f32
        if i>0 && i!=c.neutral {dt=frame.time-c.frames[i-1].time}
        v:mm.Vec4
        if rotation {
            q:=frame.rotations[index]*conj(rest.rotations[index])
            v={q.x,q.y,q.z,q.w}
            if index==1 && q.x>0 {v={0,0,0,1}}
            if linalg.dot(previous,v)<0 {v=-v}
            for &x,j in v {x=one_euro_smooth(&filters[j],x,dt)}
            v=linalg.normalize(v)
            previous=v
        } else {
            x:=clamp(frame.weights[index]-rest.weights[index],0,1)
            v.x=one_euro_smooth(&filters[0],x,dt)
        }
        keys[i]={time=frame.time-c.frames[0].time,value=v}
    }
}

import_android_capture_anim :: proc(input,output:string,id:base.Asset_Id,
                                    skeleton:=base.Asset_Id{}) -> Capture_Error {
    if id=={} || !strings.has_suffix(output,".anim") || input==output {return .Invalid}
    file,e:=base.file_open_read(input)
    if e!=.None {return .Read}
    defer base.file_close(file)
    size,ok:=base.file_size(file)
    if !ok || size<=0 {return .Read}
    if size>CAPTURE_MAX_BYTES {return .Too_Large}
    data:=make([]u8,int(size))
    if data==nil {return .Out_Of_Memory}
    defer delete(data)
    if !base.file_read_at(file,0,data) {return .Read}
    c:=bfcap_parse(string(data)) or_return
    defer delete(c.frames)
    tracks:[len(CAPTURE_MORPHS)+len(CAPTURE_BONES)]asset.Animation_Track_Desc
    indices:[len(tracks)]int
    count:=0
    for name,i in CAPTURE_MORPHS {
        if i>=20 && c.morphs&(u64(1)<<uint(i))==0 {continue}
        tracks[count]={target=fmt.tprintf("/@morph/%s",name),property=.Float}
        indices[count]=i
        count+=1
    }
    for name,i in CAPTURE_BONES {
        if i>=4 && c.bones&(u64(1)<<uint(i))==0 {continue}
        tracks[count]={target=name,property=.Rotation}
        indices[count]=i
        count+=1
    }
    n:=len(c.frames)
    keys:=make([]anim.Keyframe,n*count)
    if keys==nil {return .Out_Of_Memory}
    defer delete(keys)
    for &track,i in tracks[:count] {
        track.keys=keys[i*n:][:n]
        capture_keys(&c,indices[i],track.property==.Rotation,track.keys)
    }
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    doc:asset.Document
    clips:=[]asset.Animation_Clip_Desc{{name="capture",tracks=tracks[:count],skeleton=skeleton}}
    if asset.animation_document(&doc,&types,{id=id,clips=clips})!=.None {return .Animation}
    defer asset.document_destroy(&doc)
    bytes,written:=asset.document_bytes(&doc)
    if written!=.None {return .Animation}
    defer delete(bytes)
    a:asset.Asset
    if asset.asset_open(&a,bytes)!=.None {return .Verify}
    defer asset.asset_close(&a)
    if asset.verify(&a,&types,output)!="" {return .Verify}
    if base.file_write_atomic(output,bytes)!=.None {return .Write}
    return .None
}
