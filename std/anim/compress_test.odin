package mirai_anim

import "base:runtime"
import cmath "core:math"
import "core:math/linalg"
import "core:testing"
import "core:time"
import "core:log"
import "core:mem"
import "core:slice"
import "mirai:std/jobs"
import math "mirai:std/math"

// The farthest a shell point of a chain of bones moves between the exact keys and the library,
// over `steps` times of the clip. Bone b has Position, Rotation and Scale tracks 3b..3b+2 and
// is the child of bone b-1.
@(private)
compress_chain_error :: proc(lib:^Library,clip:Clip,keys:[][]Keyframe,steps:int,shell:f32) -> (worst:f32) {
    tracks:=clip_tracks(lib,clip)
    duration:=clip_duration(lib,clip)
    for step in 0..=steps {
        time:=f32(step)/f32(steps)*duration
        exact,decoded:=math.TRANSFORM_IDENTITY,math.TRANSFORM_IDENTITY
        for b in 0..<len(tracks)/3 {
            local_exact:=math.Transform{track_evaluate(keys[3*b][:],.Position,time).xyz,linalg.normalize0(vec4_quat(track_evaluate(keys[3*b+1][:],.Rotation,time))),track_evaluate(keys[3*b+2][:],.Scale,time).xyz}
            local_decoded:=math.Transform{clip_evaluate(lib,tracks[3*b],time).xyz,linalg.normalize0(vec4_quat(clip_evaluate(lib,tracks[3*b+1],time))),clip_evaluate(lib,tracks[3*b+2],time).xyz}
            exact,decoded=math.transform_compose(exact,local_exact),math.transform_compose(decoded,local_decoded)
            for point in ([2]math.Vec3{{shell,0,0},{0,shell,0}}) {
                worst=max(worst,linalg.length(exact.position+math.quat_rotate(exact.rotation,point)-decoded.position-math.quat_rotate(decoded.rotation,point*decoded.scale/exact.scale)))
            }
        }
    }
    return
}

@(test)
compressed_chain_keeps_clip_data_and_moves_shell_points_within_precision :: proc(t:^testing.T) {
    BONES :: 4
    COUNT :: 61
    keys:[BONES*3][COUNT]Keyframe
    tracks:[BONES*3]Track_Desc
    slices:[BONES*3][]Keyframe
    for &track,i in tracks {
        b,property:=i/3,Property(i%3)
        track={target=u64(b+11),property=property,keys=keys[i][:]}
        slices[i]=keys[i][:]
        for &key,k in keys[i] {
            phase:=f32(k)/f32(COUNT-1);s,c:=cmath.sincos(phase*math.TAU+f32(b))
            key.time=phase*2
            switch property {
            case .Position:key.value={.3+s*.02*f32(b),.25,c*.01,0}
            case .Rotation:key.value=quat_vec4(math.quat_axis_angle(linalg.normalize(math.Vec3{1,f32(b),.5}),s*.9));if k%4==1 {key.value=-key.value}
            case .Scale:key.value={1,1,1,0}
            case .Float,.Vector:
            }
        }
    }
    lib:=make_library(t,keys=COUNT*BONES*3,tracks=BONES*3,clips=2,markers=2);defer library_destroy(&lib)
    clip,_:=clip_add(&lib,{name=73,loop=.Once,tracks=tracks[:],markers={{time=1.1,id=17},{time=.2,id=11}}})
    original:=clip_data(&lib,clip);lib.clips[1]=original;lib.clips[1].loop=.Loop;lib.clip_count=2
    parents:[BONES*3]i32
    for &parent,i in parents {parent=i32(i/3*3-3) if i>=3 else -1}
    stats,error:=library_compress(&lib,parents[:])
    testing.expect_value(t,error,Compress_Error.None)
    testing.expectf(t,stats.resident_bytes<stats.raw_bytes && stats.sampled_tracks==BONES*2 && stats.default_tracks==BONES,"%v",stats)
    compressed:=clip_data(&lib,clip)
    testing.expect(t,compressed.stream_bytes>0)
    compressed.stream,compressed.stream_bytes=0,0
    testing.expect_value(t,compressed,original)
    testing.expect(t,clip_data(&lib,2).loop==.Loop && clip_tracks(&lib,clip)[0]==clip_tracks(&lib,2)[0])
    testing.expect_value(t,clip_markers(&lib,clip)[0],Marker{time=.2,id=11})
    for track,i in clip_tracks(&lib,clip) {testing.expectf(t,track.encoding==.Sampled && track.target==u64(i/3+11),"track %d: %v",i,track)}
    bindings:[BONES]Bone_Tracks
    rest:[BONES]math.Transform
    for &binding,i in bindings {
        binding={3*i,3*i+1,3*i+2}
        rest[i]=math.TRANSFORM_IDENTITY
    }
    values:[BONES*3]math.Vec4
    local:[BONES*COUNT]math.Transform
    frames:=Frames{rate=30,bones=BONES,local=local[:]}
    testing.expect(t,!frames_sample_clip(&lib,clip,bindings[:],rest[:],nil,frames,values[:1]))
    if !testing.expect(t,frames_sample_clip(&lib,clip,bindings[:],rest[:],nil,frames,values[:])) {return}
    for frame in 0..<COUNT {
        expected:[BONES]math.Transform
        testing.expect(t,skeleton_sample(&lib,bindings[:],rest[:],f32(frame)/frames.rate,expected[:]))
        for pose,i in frames_pose(frames,frame) {
            testing.expect(t,pose.position==expected[i].position && pose.scale==expected[i].scale)
            testing.expect(t,abs(linalg.dot(pose.rotation,expected[i].rotation))>1-1e-6)
        }
    }
    saved:=context;context.allocator=runtime.nil_allocator();context.temp_allocator=runtime.nil_allocator()
    worst:=compress_chain_error(&lib,clip,slices[:],1200,COMPRESS_DEFAULT.shell)
    context=saved
    testing.expect(t,worst<=COMPRESS_DEFAULT.precision*1.05 && stats.error<=COMPRESS_DEFAULT.precision && worst>0)
    _,refused:=clip_add(&lib,{})
    testing.expect_value(t,refused,Clip_Error.Prepared)
    _,error=library_compress(&lib);testing.expect_value(t,error,Compress_Error.Prepared)
}

@(test)
compressed_clip_is_measured_on_the_rest_pose_of_its_skeleton :: proc(t:^testing.T) {
    // Bones in centimeters under a root scaled to meters that the clip does not move.
    COUNT :: 61
    hips,leg:[COUNT]Keyframe
    hips_at:=[1]Keyframe{{value={0,100,0,0}}}
    leg_at:=[1]Keyframe{{value={0,-50,0,0}}}
    for k in 0..<COUNT {
        phase:=f32(k)/30;s:=cmath.sin(phase*5)
        hips[k]={time=phase,value=quat_vec4(math.quat_axis_angle({1,0,0},s*.6))}
        leg[k]={time=phase,value=quat_vec4(math.quat_axis_angle({1,0,0},s*s*.9))}
    }
    tracks:=[4]Track_Desc{{target=2,property=.Position,keys=hips_at[:]},{target=2,property=.Rotation,keys=hips[:]},{target=3,property=.Position,keys=leg_at[:]},{target=3,property=.Rotation,keys=leg[:]}}
    parents:=[4]i32{-1,-1,1,1}
    skeleton:=Skeleton{parents={-1,0,1},names={1,2,3},rest={{{},1,{.01,.01,.01}},{{0,100,0},1,{1,1,1}},{{0,-50,0},1,{1,1,1}}}}
    bytes:[2]int
    for with_skeleton,side in ([2]bool{false,true}) {
        lib:=make_library(t,keys=2*COUNT+2,tracks=4,clips=1,markers=0);defer library_destroy(&lib)
        clip,_:=clip_add(&lib,{tracks=tracks[:]})
        stats,error:=library_compress(&lib,parents[:],{skeleton} if with_skeleton else nil)
        testing.expect_value(t,error,Compress_Error.None)
        bytes[side]=stats.resident_bytes
        if !with_skeleton {continue}
        testing.expect(t,stats.error<=COMPRESS_DEFAULT.precision && stats.raw_tracks==0)
        worst:f32
        for step in 0..=600 {
            time:=f32(step)/300
            exact,decoded:=skeleton.rest[0],skeleton.rest[0]
            for b in 0..<2 {
                keys:=hips[:] if b==0 else leg[:]
                local:=skeleton.rest[b+1]
                exact=math.transform_compose(exact,{local.position,vec4_quat(track_evaluate(keys,.Rotation,time)),local.scale})
                decoded=math.transform_compose(decoded,{clip_evaluate(&lib,clip_tracks(&lib,clip)[2*b],time).xyz,vec4_quat(clip_evaluate(&lib,clip_tracks(&lib,clip)[2*b+1],time)),local.scale})
                for point in ([2]math.Vec3{{.03,0,0},{0,.03,0}}) {worst=max(worst,linalg.length(exact.position+math.quat_rotate(exact.rotation,point)-decoded.position-math.quat_rotate(decoded.rotation,point)))}
            }
        }
        testing.expectf(t,worst<=COMPRESS_DEFAULT.precision*1.05,"worst %v",worst)
    }
    // Measured in meters, the clip needs fewer bits than in the centimeters of its tracks.
    testing.expectf(t,bytes[1]<bytes[0],"%v",bytes)
}

@(test)
compressed_library_keeps_keys_that_samples_would_not_follow :: proc(t:^testing.T) {
    cubic:=[3]Keyframe{key(0,0,.Cubic_Spline),key(1,1,.Cubic_Spline),key(2,0,.Cubic_Spline)}
    for &key in cubic {key.tangents=true;key.in_slope={-2,0,0,0};key.out_slope={3,0,0,0}}
    eased:=[2]Keyframe{key(0,0),key(1,3,.Linear,.Back_Out)}
    step:=[3]Keyframe{key(0,1),key(1,3,.Step),key(2,2,.Step)}
    spline:=[3]Keyframe{rot_key(0,1,.Cubic),rot_key(1,math.quat_axis_angle({0,1,0},.4),.Cubic),rot_key(2,math.quat_axis_angle({0,1,0},.8),.Cubic)}
    // Linear keys off the grid of the others: the stream holds them as they are.
    off:=[4]Keyframe{key(0,0),key(.37,2),key(1.13,-1),key(2,4)}
    turn:=[3]Keyframe{rot_key(0,1),rot_key(.7,math.quat_axis_angle({0,1,0},2.5)),rot_key(1.9,math.quat_axis_angle({1,0,0},-1))}
    desc:=[6]Track_Desc{{property=.Float,keys=cubic[:]},{property=.Float,keys=eased[:]},{property=.Float,keys=step[:]},{target=3,property=.Rotation,keys=spline[:]},{target=4,property=.Position,keys=off[:]},{target=4,property=.Rotation,keys=turn[:]}}
    for &k in off {k.value={k.value.x,1-k.value.x,.5,0}}
    lib:=make_library(t);defer library_destroy(&lib)
    clip,_:=clip_add(&lib,{tracks=desc[:]})
    stats,error:=library_compress(&lib)
    testing.expect_value(t,error,Compress_Error.None)
    testing.expect_value(t,stats.raw_tracks,6)
    values:[6]math.Vec4
    for track,i in clip_tracks(&lib,clip) {
        testing.expect_value(t,track.encoding,Key_Encoding.Raw if i<4 else Key_Encoding.Sampled)
        for sample in 0..<101 {
            time:=f32(sample)/100*2
            testing.expect(t,clip_sample(&lib,clip,time,values[:]))
            testing.expect_value(t,clip_evaluate(&lib,track,time),track_evaluate(desc[i].keys,track.property,time))
            testing.expect_value(t,values[i],track_evaluate(desc[i].keys,track.property,time))
        }
    }
    testing.expect(t,lib.key_count==len(cubic)+len(eased)+len(step)+len(spline))
    testing.expect(t,track_keys(&lib,clip_tracks(&lib,clip)[0])[1].out_slope==cubic[1].out_slope)
}

@(test)
compressed_library_holds_still_tracks_in_one_sample_without_changing_duration :: proc(t:^testing.T) {
    constant:=[4]Keyframe{key(0,7),key(1,7),key(2,7),key(5,7)}
    line:=[6]Keyframe{key(0,0),key(1,2),key(2,4),key(3,6),key(4,8),key(5,10)}
    one:=[1]Keyframe{key(1,9)}
    lib:=make_library(t);defer library_destroy(&lib)
    clip,_:=clip_add(&lib,{tracks={{property=.Float,keys=constant[:]},{property=.Float,keys=line[:]},{property=.Float,keys=one[:]},{property=.Float}}})
    _,error:=library_compress(&lib);testing.expect_value(t,error,Compress_Error.None)
    tracks:=clip_tracks(&lib,clip)
    testing.expect(t,tracks[0].encoding==.Sampled && tracks[2].encoding==.Sampled && tracks[3].encoding==.Raw && tracks[3].count==0)
    kind,_:=stream_code(lib.streams[tracks[0].first:],0)
    testing.expect_value(t,kind,Stream_Kind.Constant)
    testing.expect_value(t,clip_duration(&lib,clip),f32(5))
    for sample in 0..<101 {
        time:=f32(sample)/20
        testing.expect_value(t,clip_evaluate(&lib,tracks[0],time).x,f32(7))
        testing.expect_value(t,clip_evaluate(&lib,tracks[2],time).x,f32(9))
        testing.expect(t,near(clip_evaluate(&lib,tracks[1],time).x,min(time*2,10),COMPRESS_DEFAULT.float_precision))
    }
}

@(test)
streams_load_into_another_library_and_reject_corrupt_bytes :: proc(t:^testing.T) {
    position,rotation:[80]Keyframe
    for k in 0..<len(position) {
        position[k]={time=f32(k)/30,value={cmath.sin(f32(k)*.3),f32(k)*.01,cmath.cos(f32(k)*.2),0}}
        rotation[k]={time=f32(k)/30,value=quat_vec4(math.quat_axis_angle(linalg.normalize(math.Vec3{1,2,f32(k)*.1}),f32(k)*.05))}
    }
    still:=[2]Keyframe{{time=0,value={0,0,0,1}},{time=1,value={0,0,0,1}}}
    lib:=make_library(t,keys=200,tracks=4,clips=1,markers=0);defer library_destroy(&lib)
    clip,_:=clip_add(&lib,{tracks={{target=5,property=.Position,keys=position[:]},{target=5,property=.Rotation,keys=rotation[:]},{target=6,property=.Rotation,keys=still[:]},{target=7,property=.Float}}})
    _,error:=library_compress(&lib);testing.expect_value(t,error,Compress_Error.None)
    data:=clip_data(&lib,clip)
    testing.expect(t,data.stream_bytes>0)
    stream:=make([]u8,data.stream_bytes);defer delete(stream)
    copy(stream,lib.streams[data.stream:][:data.stream_bytes])
    descs:[4]Track_Desc
    for track,i in clip_tracks(&lib,clip) {descs[i]={target=track.target,property=track.property,encoding=track.encoding}}
    testing.expect(t,descs[0].encoding==.Sampled && descs[1].encoding==.Sampled && descs[2].encoding==.Sampled && descs[3].encoding==.Raw)
    other:Library
    testing.expect(t,library_init(&other,{max_keys=1,max_tracks=8,max_clips=2,max_stream_bytes=len(stream)}))
    defer library_destroy(&other)
    loaded,added:=clip_add(&other,{tracks=descs[:],stream=stream})
    testing.expect_value(t,added,Clip_Error.None)
    testing.expect_value(t,clip_duration(&other,loaded),clip_duration(&lib,clip))
    values:[4]math.Vec4
    for sample in 0..<300 {
        time:=f32(sample)/100
        testing.expect(t,clip_sample(&other,loaded,time,values[:]))
        for track,i in clip_tracks(&other,loaded) {
            single:=clip_evaluate(&other,track,time)
            testing.expect_value(t,single,clip_evaluate(&lib,clip_tracks(&lib,clip)[i],time))
            testing.expect_value(t,values[i],single)
        }
    }
    // Every byte changed to every value: refused or still read inside the stream.
    h:=stream_load(Stream_Header,stream,0)
    for at in 0..<len(stream) {
        saved:=stream[at]
        for value in ([?]u8{0,1,7,31,32,33,200,255}) {
            stream[at]=value
            _,refused:=clip_add(&other,{tracks=descs[:],stream=stream})
            if refused==.None {
                // Accepted: it decodes without leaving the stream, whatever it holds.
                for sample in 0..<8 {_=clip_sample(&other,Clip(other.clip_count),f32(sample)*.4,values[:])}
                other.clip_count-=1;other.track_count-=4;other.stream_bytes-=len(stream)
            } else {testing.expect(t,refused==.Invalid || refused==.Full)}
        }
        stream[at]=saved
    }
    _,refused:=clip_add(&other,{tracks=descs[:],stream=stream[:len(stream)-1]});testing.expect_value(t,refused,Clip_Error.Invalid)
    _,refused=clip_add(&other,{tracks=descs[:3],stream=stream});testing.expect_value(t,refused,Clip_Error.Invalid)
    wrong:=descs;wrong[0].property=.Float
    _,refused=clip_add(&other,{tracks=wrong[:],stream=stream});testing.expect_value(t,refused,Clip_Error.Invalid)
    _,refused=clip_add(&other,{tracks=descs[:]});testing.expect_value(t,refused,Clip_Error.Invalid)
    rate:=h;rate.rate=-1
    bytes:=transmute([size_of(Stream_Header)]u8)rate
    copy(stream,bytes[:])
    _,refused=clip_add(&other,{tracks=descs[:],stream=stream});testing.expect_value(t,refused,Clip_Error.Invalid)
    infinite:=transmute([4]u8)u32(0x7f800000)
    copy(stream[h.ranges+12:],infinite[:])
    _,refused=clip_add(&other,{tracks=descs[:],stream=stream});testing.expect_value(t,refused,Clip_Error.Invalid)
}

@(private) Compress_Allocation_Failure :: struct {owner:runtime.Allocator,remaining:int}
@(private)
compress_failure_allocator :: proc(data:rawptr,mode:runtime.Allocator_Mode,size,alignment:int,old_memory:rawptr,old_size:int,loc:=#caller_location) -> ([]byte,runtime.Allocator_Error) {
    state:=(^Compress_Allocation_Failure)(data)
    if size>0 && (mode==.Alloc || mode==.Alloc_Non_Zeroed || mode==.Resize || mode==.Resize_Non_Zeroed) {if state.remaining==0 {return nil,.Out_Of_Memory};state.remaining-=1}
    return state.owner.procedure(state.owner.data,mode,size,alignment,old_memory,old_size,loc)
}

@(test)
compression_rolls_back_every_allocation_failure_and_rejects_hostile_data :: proc(t:^testing.T) {
    success:=false
    for budget in 0..<64 {
        failure:=Compress_Allocation_Failure{owner=context.allocator,remaining=32}
        lib:Library;testing.expect(t,library_init(&lib,{max_keys=8,max_tracks=2,max_clips=1,max_markers=1,allocator={compress_failure_allocator,&failure}}))
        clip,_:=clip_add(&lib,{tracks={{property=.Position,keys={{time=0,value={0,1,2,0}},{time=1,value={1,0,3,0}},{time=2,value={1,4,3,0}}}},{property=.Float,keys={key(0,0,.Cubic),key(1,3,.Cubic)}}},markers={{time=.5,id=19}}})
        old_keys,old_tracks:=raw_data(lib.keys),raw_data(lib.tracks);old_count:=lib.key_count
        failure.remaining=budget
        _,error:=library_compress(&lib)
        if error==.None {success=true;library_destroy(&lib);break}
        testing.expect_value(t,error,Compress_Error.Out_Of_Memory)
        testing.expect(t,raw_data(lib.keys)==old_keys && raw_data(lib.tracks)==old_tracks && lib.key_count==old_count && !lib.prepared && lib.streams==nil)
        testing.expect(t,near(clip_evaluate(&lib,clip_tracks(&lib,clip)[0],.5).x,.5))
        library_destroy(&lib)
    }
    testing.expect(t,success)
    lib:=make_library(t);defer library_destroy(&lib)
    clip_add(&lib,{tracks={{property=.Float,keys={key(0,0),key(1,1)}}}})
    original:=lib.keys[1];lib.keys[1].time=-.1
    _,error:=library_compress(&lib);testing.expect_value(t,error,Compress_Error.Invalid);testing.expect(t,!lib.prepared)
    lib.keys[1]=original;lib.keys[1].value.x=transmute(f32)u32(0x7f800000)
    _,error=library_compress(&lib);testing.expect_value(t,error,Compress_Error.Invalid)
    lib.keys[1]=original
    config:=COMPRESS_DEFAULT;config.precision=-1
    _,error=library_compress(&lib,config=config);testing.expect_value(t,error,Compress_Error.Invalid)
    _,error=library_compress(&lib,{5});testing.expect_value(t,error,Compress_Error.Invalid)
    _,error=library_compress(&lib,{-1,-1});testing.expect_value(t,error,Compress_Error.Invalid)
    // Two clips that share only some of their tracks would write them at once.
    clip_add(&lib,{tracks={{property=.Float,keys={key(0,0),key(1,1)}}}})
    whole:=lib.clips[1]
    lib.clips[1].first_track,lib.clips[1].track_count=0,2
    lib.clips[0].first_track=1
    _,error=library_compress(&lib);testing.expect(t,error==.Invalid && !lib.prepared)
    lib.clips[0].first_track,lib.clips[1]=0,whole
    config=COMPRESS_DEFAULT;config.float_precision=0
    _,error=library_compress(&lib,config=config);testing.expect_value(t,error,Compress_Error.None)
    testing.expect(t,clip_evaluate(&lib,clip_tracks(&lib,1)[0],.25).x==.25)
}

@(test)
compressed_random_curves_stay_within_precision_between_samples :: proc(t:^testing.T) {
    rng:=math.rng_make(419)
    ROUNDS :: #config(ANIM_COMPRESS_HOSTILE_ROUNDS,80)
    for round in 0..<ROUNDS {
        keys:[16]Keyframe
        property:=Property(round%5)
        for &key,i in keys {
            key.time=f32(i)*.13
            key.value={math.random_range(&rng,-3,3),math.random_range(&rng,-3,3),math.random_range(&rng,-3,3),math.random_range(&rng,-3,3)}
            if property==.Rotation {key.value=quat_vec4(math.quat_axis_angle({0,1,0},math.random_range(&rng,-3,3)))}
            if property==.Scale {key.value.xyz=linalg.abs(key.value.xyz)+.5}
        }
        lib:=make_library(t,keys=16,tracks=1,clips=1,markers=0)
        clip,_:=clip_add(&lib,{tracks={{property=property,keys=keys[:]}}})
        stats,error:=library_compress(&lib);testing.expect_value(t,error,Compress_Error.None)
        track:=clip_tracks(&lib,clip)[0]
        for sample in 0..<201 {
            time:=f32(sample)/200*keys[len(keys)-1].time;before:=track_evaluate(keys[:],property,time);after:=clip_evaluate(&lib,track,time)
            limit:=COMPRESS_DEFAULT.precision
            error:f32
            switch property {
            case .Position:error=linalg.length(after.xyz-before.xyz)
            case .Rotation:error=math.quat_angle(vec4_quat(linalg.normalize0(before)),vec4_quat(after))*COMPRESS_DEFAULT.shell
            case .Scale:ratio:=linalg.abs(after.xyz/before.xyz-1);error=max(ratio.x,ratio.y,ratio.z)*COMPRESS_DEFAULT.shell
            case .Float:error,limit=abs(after.x-before.x),COMPRESS_DEFAULT.float_precision
            case .Vector:error,limit=max(abs(after.x-before.x),abs(after.y-before.y),abs(after.z-before.z),abs(after.w-before.w)),COMPRESS_DEFAULT.vector_precision
            }
            testing.expectf(t,error<=limit*1.05,"%v round %d: %v over %v (measured %v)",property,round,error,limit,stats.error)
        }
        library_destroy(&lib)
    }
}

@(test)
deltas_follow_the_decoded_base_and_keep_absolute_curves :: proc(t:^testing.T) {
    N :: 121
    keys:[2][4][N]Keyframe
    for k in 0..<N {
        time:=f32(k)/60
        s,c:=cmath.sincos(time*3)
        q:=math.quat_axis_angle({0,1,0},s*.8)
        for side in 0..<2 {
            d:=f32(side)
            keys[side][0][k]={time=time,value={s+.125*d,c*.2,0,0}}
            keys[side][1][k]={time=time,value=quat_vec4(q*math.quat_axis_angle({1,0,0},d*.25))}
            keys[side][2][k]={time=time,value={(1+s*.15)*(1+.25*d),1,1,0}}
            keys[side][3][k]={time=time,value={c*d,0,0,0}}
        }
    }
    bytes:[2]int
    for delta,i in ([2]bool{false,true}) {
        lib:=make_library(t,keys=8*N,tracks=8,clips=2,markers=0);defer library_destroy(&lib)
        for side in 0..<2 {
            tracks:[4]Track_Desc
            for &track,j in tracks {track={property=Property(j),target=1,keys=keys[side][j][:]}}
            clip_add(&lib,{tracks=tracks[:]})
        }
        refs:=[2]Clip{0,1}
        stats,err:=library_compress(&lib,bases=refs[:] if delta else nil)
        if !testing.expect_value(t,err,Compress_Error.None) {return}
        bytes[i]=int(lib.clips[1].stream_bytes)
        if !delta {continue}
        tracks:=clip_tracks(&lib,2)
        testing.expect(t,tracks[0].base_clip==1 && tracks[1].base_clip==1 && tracks[2].base_clip==1 && tracks[3].base_clip==0)
        worst:f32
        valid:=true
        saved:=context;context.allocator=runtime.nil_allocator();context.temp_allocator=runtime.nil_allocator()
        for j in 0..=480 {
            time:=f32(j)/240
            values,exact:[4]math.Vec4
            valid &&=clip_sample(&lib,2,time,values[:])
            for track,k in tracks {
                exact[k]=track_evaluate(keys[1][k][:],track.property,time)
                valid &&=values[k]==clip_evaluate(&lib,track,time)
            }
            expected:=math.Transform{exact[0].xyz,vec4_quat(exact[1]),exact[2].xyz}
            actual:=math.Transform{values[0].xyz,vec4_quat(values[1]),values[2].xyz}
            worst=max(worst,compress_points(expected,actual,COMPRESS_DEFAULT.shell))
            valid &&=abs(values[3].x-exact[3].x)<=COMPRESS_DEFAULT.float_precision
        }
        context=saved
        log.infof("variant %d -> %d stream bytes, worst shell %.8f",bytes[0],bytes[1],worst)
        testing.expectf(t,valid && worst<=COMPRESS_DEFAULT.precision && stats.error<=COMPRESS_DEFAULT.precision,"%v, %v, %v",valid,worst,stats)
        testing.expect(t,bytes[1]*2<bytes[0])
    }
}

@(test)
segment_tiers_interpolate_survivors_and_restore_the_original_bits :: proc(t:^testing.T) {
    N :: 120
    TRACKS :: 32
    keys:[TRACKS][N]Keyframe
    tracks:[TRACKS]Track_Desc
    for &track,i in tracks {
        track={target=u64(i+1),property=Property(i%5),keys=keys[i][:]}
        for &key,k in keys[i] {
            key.time=f32(k)/60
            s,c:=cmath.sincos(key.time*3+f32(i))
            #partial switch track.property {
            case .Rotation:key.value=quat_vec4(math.quat_axis_angle({0,1,0},s))
            case .Scale:key.value={1+s*.1,1+c*.1,1,0}
            case .Float:key.value={s,0,0,0}
            case .Vector:key.value={s,c,s*.5,c*.2}
            case .Position:key.value={s,c,s*.5,0}
            }
        }
    }
    sizes:[Segment_Tier]int
    errors:[Segment_Tier]f32
    for tier in Segment_Tier {
        lib:=make_library(t,keys=N*TRACKS,tracks=TRACKS,clips=2,markers=0);defer library_destroy(&lib)
        clip_add(&lib,{tracks=tracks[:]})
        lib.clips[1]=lib.clips[0];lib.clip_count=2
        stats,err:=library_compress(&lib)
        if !testing.expect_value(t,err,Compress_Error.None) {return}
        original:=lib.stream_bytes
        samples:[N*2][TRACKS]math.Vec4
        for &sample,j in samples {testing.expect(t,clip_sample(&lib,1,f32(j)/120,sample[:]))}
        bulk,build:=segment_database_build(&lib,int(tier),tier)
        if !testing.expect_value(t,build,Compress_Error.None) {return}
        defer delete(bulk)
        head,total:=segment_database_bytes(&lib)
        sizes[tier]=total
        testing.expect(t,head*2<original && total==head+len(bulk) && library_resident_bytes(&lib)<stats.resident_bytes)
        valid:=true
        db:=lib.database
        saved:=context;context.allocator=runtime.nil_allocator();context.temp_allocator=runtime.nil_allocator()
        last:=-1
        for sample,j in samples {
            time:=f32(j)/120
            id:=segment_at(&lib,2,time)
            if last!=id {
                for slot in 0..<int(tier) {
                    level:=Segment_Tier(slot+1)
                    offset,size:=segment_page(db,id,level)
                    valid &&=size>0 && segment_load(db,id,level,slot,bulk[offset:][:size])
                }
                last=id
            }
            values:[TRACKS]math.Vec4
            valid &&=clip_sample(&lib,2,time,values[:])
            for v,k in values {
                if tier==.Full {valid &&=v==sample[k]}
                if k<5 {valid &&=v==clip_evaluate(&lib,lib.tracks[k],time)}
            }
            before:=track_evaluate(keys[0][:],.Position,time)
            errors[tier]=max(errors[tier],linalg.length(before.xyz-values[0].xyz))
        }
        for slot in 0..<int(tier) {valid &&=segment_evict(db,slot)}
        context=saved
        resident,_:=segment_database_bytes(&lib)
        testing.expectf(t,valid && resident==head,"tier %v, %v",tier,errors)
        log.infof("%v: stream %d, head %d, bulk %d, total %d, allocated %d -> %d, worst position %.8f",tier,original,head,len(bulk),total,stats.resident_bytes,library_resident_bytes(&lib),errors[tier])
    }
    testing.expect(t,sizes[.Endpoints]<sizes[.Quarter] && sizes[.Quarter]<sizes[.Half] && sizes[.Half]<sizes[.Full])
    testing.expect(t,errors[.Endpoints]<.14 && errors[.Quarter]<.01 && errors[.Half]<.002 && errors[.Full]<=COMPRESS_DEFAULT.precision)
}

@(test)
animated_deltas_measure_the_scaled_skeleton_and_keep_singular_scale_keys :: proc(t:^testing.T) {
    N :: 61
    keys:[2][3][N]Keyframe
    lib:=make_library(t,keys=N*6,tracks=6,clips=2,markers=0);defer library_destroy(&lib)
    for side in 0..<2 {
        for k in 0..<N {
            time:=f32(k)/30
            s,c:=cmath.sincos(time*3)
            d:=f32(side)*c
            keys[side][0][k]={time=time,value={s+d*.05,.04*d,c,0}}
            keys[side][1][k]={time=time,value=quat_vec4(math.quat_axis_angle({0,1,0},s+.1*d))}
            keys[side][2][k]={time=time,value={time+f32(side),1,1,0}}
        }
        tracks:[3]Track_Desc
        for &track,i in tracks {track={target=2,property=Property(i),keys=keys[side][i][:]}}
        clip_add(&lib,{tracks=tracks[:]})
    }
    skeleton:=Skeleton{parents={-1,0},names={1,2},rest={{{},1,{3,3,3}},math.TRANSFORM_IDENTITY}}
    stats,err:=library_compress(&lib,skeletons={skeleton,skeleton},bases={0,1})
    if !testing.expect_value(t,err,Compress_Error.None) {return}
    tracks:=clip_tracks(&lib,2)
    testing.expect(t,tracks[0].base_clip==1 && tracks[2].base_clip==0)
    worst:f32
    for j in 0..=240 {
        time:=f32(j)/120
        actual,expected:[3]math.Vec4
        testing.expect(t,clip_sample(&lib,2,time,actual[:]))
        for track,i in tracks {expected[i]=track_evaluate(keys[1][i][:],track.property,time)}
        a:=math.transform_compose(skeleton.rest[0],{actual[0].xyz,vec4_quat(actual[1]),actual[2].xyz})
        b:=math.transform_compose(skeleton.rest[0],{expected[0].xyz,vec4_quat(expected[1]),expected[2].xyz})
        worst=max(worst,compress_points(b,a,COMPRESS_DEFAULT.shell))
    }
    testing.expectf(t,worst<=COMPRESS_DEFAULT.precision && stats.error<=COMPRESS_DEFAULT.precision,"%v measured, %v",worst,stats)
}

// The clips of a library with two skeletons, a long chain, variants of a base (one before a clip
// of its own), a loop that shares its tracks, curves, keys that stay as Keyframes and an empty clip.
@(private="file")
compress_mixed_library :: proc(t:^testing.T) -> (lib:Library,ok:bool) {
    N :: 46
    CHAIN :: 30
    ok=testing.expect(t,library_init(&lib,{max_keys=8*(CHAIN+3)*N,max_tracks=8*(CHAIN+3),max_clips=8,allocator=runtime.heap_allocator()}))
    if !ok {return}
    keys:=make([][N]Keyframe,CHAIN+3,context.temp_allocator)
    for c in 0..<6 {
        bones:=CHAIN if c!=3 else 3
        tracks:=make([dynamic]Track_Desc,context.temp_allocator)
        samples:=N-7*c
        for b in 0..<bones {
            for &key,k in keys[b][:samples] {
                time:=f32(k)/30
                // Clips 1 and 4 are variants of clip 0.
                same:=c==1 || c==4
                s:=cmath.sin(time*(3+f32(0 if same else c))+f32(b)*.4)
                turn:=math.quat_axis_angle(linalg.normalize(math.Vec3{1,f32(b%3),.5}),s*.3)
                if same {turn=turn*math.quat_axis_angle({0,0,1},.02*f32(c)*time)}
                key={time=time,value=quat_vec4(turn)}
            }
            append(&tracks,Track_Desc{target=u64(b+1),property=.Rotation,keys=keys[b][:samples]})
        }
        for property,i in ([3]Property{.Position,.Float,.Scale}) {
            for &key,k in keys[CHAIN+i][:samples] {
                s,co:=cmath.sincos(f32(k)/30*4)
                key={time=f32(k)/30,value={1+s*.2,1+co*.1,1,0}}
                if property==.Float {key.value.yzw=0;key.interpolation=.Step if k%5==0 else .Linear}
            }
            append(&tracks,Track_Desc{target=1 if property!=.Float else 99,property=property,keys=keys[CHAIN+i][:samples]})
        }
        added,_:=clip_add(&lib,{name=u64(c+1),tracks=tracks[:]})
        ok&&=testing.expect(t,added!=0)
    }
    empty,_:=clip_add(&lib,{name=7})
    lib.clips[7]=lib.clips[2];lib.clips[7].loop=.Loop;lib.clip_count=8
    return lib,ok && empty==7
}

@(test)
clips_compressed_at_once_give_the_bytes_of_one_after_another :: proc(t:^testing.T) {
    testing.set_fail_timeout(t,60*time.Second)
    CHAIN :: 30
    chain_parents:[CHAIN]i32;chain_names:[CHAIN]u64;chain_rest:[CHAIN]math.Transform
    for i in 0..<CHAIN {chain_parents[i],chain_names[i],chain_rest[i]=i32(i)-1,u64(i+1),{{0,.2,0},1,{1,1,1}}}
    long:=Skeleton{chain_parents[:],chain_names[:],chain_rest[:]}
    short:=Skeleton{chain_parents[:3],chain_names[:3],chain_rest[:3]}
    short_rest:=[3]math.Transform{{{},1,{2,2,2}},{{1,0,0},1,{1,1,1}},{{0,0,1},1,{1,1,1}}}
    short.rest=short_rest[:]
    skeletons:=[8]Skeleton{long,long,long,short,long,{},{},long}
    refs:=[8]Clip{0,1,0,0,1,0,0,0}
    for bases,with in ([2][]Clip{nil,refs[:]}) {
        alone,made:=compress_mixed_library(t);defer library_destroy(&alone)
        if !made {return}
        expected,error:=library_compress(&alone,skeletons=skeletons[:],bases=bases)
        if !testing.expect_value(t,error,Compress_Error.None) {return}
        testing.expect(t,alone.key_count>0 && expected.sampled_tracks>0 && alone.clips[1].deltas==(with==1) && alone.clips[7].stream==alone.clips[2].stream)
        for threads in ([?]int{0,1,2,7}) {
            system:jobs.Job_System
            if !testing.expect(t,jobs.system_init(&system,{threads=threads,allocator=runtime.heap_allocator()})) {return}
            defer jobs.system_destroy(&system)
            for _ in 0..<3 {
                lib,again:=compress_mixed_library(t);defer library_destroy(&lib)
                if !again {return}
                stats,failed:=library_compress(&lib,skeletons=skeletons[:],bases=bases,worker={system=&system,worker=jobs.OWNER})
                testing.expect_value(t,failed,Compress_Error.None)
                testing.expect_value(t,stats,expected)
                same:=slice.equal(lib.streams,alone.streams) && mem.compare(slice.to_bytes(lib.keys),slice.to_bytes(alone.keys))==0
                same&&=slice.equal(lib.tracks[:lib.track_count],alone.tracks[:alone.track_count]) && slice.equal(lib.clips[:lib.clip_count],alone.clips[:alone.clip_count])
                testing.expectf(t,same,"%d threads, bases %v",threads,bases)
            }
        }
    }
}

@(test)
compressed_half_turns_use_fixed_axes_and_one_stride_before_database_split :: proc(t:^testing.T) {
    N :: 19
    keys:[4][N]Keyframe
    descs:[4]Track_Desc
    for &desc,i in descs {
        desc={target=u64(i+1),property=.Rotation if i<3 else .Position,keys=keys[i][:]}
        for &key,k in keys[i] {
            key.time=f32(k)/30
            if i==3 {key.value.x=key.time;continue}
            axis:math.Vec3
            axis[i]=1
            key.value=quat_vec4(math.quat_axis_angle(axis,math.PI+(key.time-.3)*.8))
            if k%2==1 {key.value=-key.value}
        }
    }
    lib:=make_library(t,keys=N*4,tracks=4,clips=1,markers=0)
    defer library_destroy(&lib)
    clip,added:=clip_add(&lib,{tracks=descs[:]})
    if !testing.expect_value(t,added,Clip_Error.None) {return}
    stats,err:=library_compress(&lib)
    if !testing.expect_value(t,err,Compress_Error.None) {return}
    if !testing.expectf(t,stats.sampled_tracks==4 && stats.error<=COMPRESS_DEFAULT.precision,"%v",stats) {return}
    tracks:=clip_tracks(&lib,clip)
    data:=clip_stream(&lib,clip_data(&lib,clip))
    h:=stream_load(Stream_Header,data,0)
    if !testing.expect_value(t,h.segments,u32(1)) {return}
    row:=stream_row(data,h,0)
    testing.expect_value(t,row.bits,h.table+4)
    testing.expect_value(t,row.samples,row.bits+h.animated)
    for i in 0..<3 {testing.expect_value(t,data[int(row.bits)+i]>>6,u8(i+1))}
    _,valid:=stream_check(data,tracks)
    testing.expect(t,valid)
    for cut in 0..<int(h.bytes) {
        if _,ok:=stream_check(data[:cut],tracks,0);ok {testing.expectf(t,false,"cut %d",cut);break}
    }
    saved:=data[row.bits]
    for code in ([4]u8{0,24,31,255}) {
        data[row.bits]=code
        _,ok:=stream_check(data,tracks)
        testing.expect(t,!ok)
    }
    data[row.bits]=saved
    for at in ([]int{int(h.table),int(row.bits)+3}) {
        data[at]~=64
        _,ok:=stream_check(data,tracks)
        testing.expect(t,!ok)
        data[at]~=64
    }
    samples:[N*2][4]math.Vec4
    for &sample,k in samples {
        at:=f32(k)/60
        testing.expect(t,clip_sample(&lib,clip,at,sample[:]))
        for track,i in tracks {testing.expect_value(t,sample[i],clip_evaluate(&lib,track,at))}
    }
    bulk,split:=segment_database_build(&lib,3,.Full)
    if !testing.expect_value(t,split,Compress_Error.None) {return}
    defer delete(bulk)
    id:=segment_at(&lib,clip,.2)
    if !testing.expect_value(t,id,0) {return}
    for slot in 0..<3 {
        tier:=Segment_Tier(slot+1)
        at,n:=segment_page(lib.database,id,tier)
        testing.expect(t,n>0 && segment_load(lib.database,id,tier,slot,bulk[at:][:n]))
    }
    for sample,k in samples {
        loaded:[4]math.Vec4
        testing.expect(t,clip_sample(&lib,clip,f32(k)/60,loaded[:]))
        testing.expect_value(t,loaded,sample)
    }
}

@(test)
four_wide_rotation_mix_matches_each_pair_of_omitted_axes :: proc(t:^testing.T) {
    a,b:Stream_Rotations
    left,right:[16]u8
    a.rates,b.rates=left[:],right[:]
    terms:=stream_terms(.36)
    expected,actual:[16]math.Vec4
    for &v,k in expected {
        left[k],right[k]=u8(k%4)<<6|13,u8(k/4)<<6|11
        a.x[k],a.y[k],a.z[k]=.22,-.34,.07
        b.x[k],b.y[k],b.z[k]=.19,-.29,.12
        p:=stream_swap(stream_quat({a.x[k],a.y[k],a.z[k],0}),left[k]>>6)
        q:=stream_swap(stream_quat({b.x[k],b.y[k],b.z[k],0}),right[k]>>6)
        v=stream_rotation_mix(p,q,terms)
    }
    for n in 13..=16 {
        actual={}
        stream_mix_rotations(actual[:n],&a,&b,n,terms)
        for v,k in actual {testing.expect_value(t,v,expected[k] if k<n else math.Vec4{})}
    }
}

@(test)
compressed_holds_share_one_object_space_error_budget :: proc(t:^testing.T) {
    keys:[21]Keyframe
    for &key,k in keys {key={time=f32(k)/30,value={.00008*f32(k)/20,0,0,0}}}
    descs:[3]Track_Desc
    for &d,i in descs {d={target=u64(i+1),property=.Position,keys=keys[:]}}
    lib:=make_library(t,keys=len(keys)*len(descs),tracks=len(descs),clips=1,markers=0)
    defer library_destroy(&lib)
    clip,added:=clip_add(&lib,{tracks=descs[:]})
    if !testing.expect_value(t,added,Clip_Error.None) {return}
    stats,err:=library_compress(&lib,{-1,0,1})
    if !testing.expect_value(t,err,Compress_Error.None) {return}
    testing.expectf(t,stats.error<=COMPRESS_DEFAULT.precision && stats.sampled_tracks>0,"%v",stats)
    for step in 0..=80 {
        values:[3]math.Vec4
        at:=f32(step)/120
        testing.expect(t,clip_sample(&lib,clip,at,values[:]))
        x:=track_evaluate(keys[:],.Position,at).x
        delta:=f32(0)
        for v in values {
            delta+=v.x-x
            testing.expect(t,abs(delta)<=COMPRESS_DEFAULT.precision)
        }
    }
}

@(test)
compressed_segment_seams_match_the_error_measured_at_playback_times :: proc(t:^testing.T) {
    keys:[49]Keyframe
    for &key,k in keys {
        key.time=f32(k)/30
        key.value=quat_vec4(math.quat_axis_angle({1,0,0},f32(k)*math.PI/48))
    }
    lib:=make_library(t,keys=len(keys),tracks=1,clips=1,markers=0)
    defer library_destroy(&lib)
    clip,added:=clip_add(&lib,{tracks={{target=1,property=.Rotation,keys=keys[:]}}})
    if !testing.expect_value(t,added,Clip_Error.None) {return}
    stats,err:=library_compress(&lib)
    if !testing.expect_value(t,err,Compress_Error.None) {return}
    data:=clip_stream(&lib,clip_data(&lib,clip))
    h:=stream_load(Stream_Header,data,0)
    if !testing.expect(t,h.segments>=2) {return}
    first,last:=stream_row(data,h,0),stream_row(data,h,int(h.segments)-1)
    testing.expect_value(t,data[first.bits]>>6,u8(0))
    testing.expect_value(t,data[last.bits]>>6,u8(1))
    w:=Compress_Work{samples=int(h.count),rate=h.rate,duration=h.duration}
    worst:=f32(0)
    for j in 0..=COMPRESS_SUBDIVISIONS*(w.samples-1) {
        at:=compress_time(&w,j)
        values:[1]math.Vec4
        testing.expect(t,clip_sample(&lib,clip,at,values[:]))
        testing.expect_value(t,values[0],clip_evaluate(&lib,lib.tracks[0],at))
        exact,loaded:=math.TRANSFORM_IDENTITY,math.TRANSFORM_IDENTITY
        exact.rotation=vec4_quat(linalg.normalize0(track_evaluate(keys[:],.Rotation,at)))
        loaded.rotation=vec4_quat(values[0])
        worst=max(worst,compress_points(exact,loaded,COMPRESS_DEFAULT.shell))
    }
    testing.expect(t,worst<=COMPRESS_DEFAULT.precision)
    testing.expect_value(t,worst,stats.error)
}
