package asset

import "core:fmt"
import "core:mem"
import "core:strconv"
import "core:strings"
import anim "mirai:std/anim"
import "mirai:std/base"
import "mirai:std/jobs"
import mm "mirai:std/math"
import "mirai:std/serial"

// .anim: clips that move named things over time.
//
//   clips     Animation_Clip: its name and where its tracks and markers are
//   tracks    Animation_Track: what it moves, by name, and where its keys or samples are
//   keys      anim.Keyframe, those of a track in time order
//   markers   Animation_Marker: a named moment of a clip, or a named span of it, of the entity
//             that plays it or of another one it names
//   streams   bulk: the stream of each clip that has one (anim.Stream_Header), with
//             anim.STREAM_PADDING bytes after the last
//
// The asset of a project keeps every track as its keys, which the editor edits. A cooked one
// (animation_cooked_document, for a shipped game) keeps the streams library_compress makes.
//
// A track names the entity it moves below the one that plays the clip; an
// empty target is that entity itself. A clip names the .skeleton it plays on,
// if any: its rest pose holds what the clip does not move, and compression
// measures the error on it. How a clip repeats belongs to whoever
// plays it. A morph target's weight is the target "<path>/@morph/<target>".
// A Float or Vector track whose target is "<path>/@field/<Component>.<field>"
// writes that field of that component of the entity at path: a light's
// intensity, a camera's field of view, any number, vector, color or flag.

ANIMATION_VERSION :: 8
ANIMATION_NAME_CAPACITY :: 64
// The path of a node or bone below the entity that plays, with its zero: a
// track target, a skeleton bone, a root bone.
NODE_PATH_CAPACITY :: 512
ANIMATION_INLINE_PATH :: 96
ANIMATION_MAX_CLIPS :: 1024
ANIMATION_MAX_TRACKS :: 262144
ANIMATION_MAX_KEYS :: 1<<24
ANIMATION_MAX_MARKERS :: 1<<20
ANIMATION_STREAMS_ALIGNMENT :: 8
ANIMATION_MORPH_PATH :: "/@morph/"
ANIMATION_FIELD_PATH :: "@field/"
ANIMATION_FIELD_CAPACITY :: 128

Animation_Clip :: struct {
    name:[ANIMATION_NAME_CAPACITY]u8 `mirai:"text"`,
    first_track,track_count:u32,
    first_marker,marker_count:u32,
    root:Animation_Root,
    skeleton:base.Asset_Id,
    stream,stream_bytes:u32, // its stream in streams; 0 bytes: none
    base_clip:anim.Clip, // cooked local deltas relative to an earlier clip, zero for absolute
}
Animation_Root :: struct {
    bone:[NODE_PATH_CAPACITY]u8 `mirai:"text"`,
    translation,rotation:bool,
}
Animation_Track :: struct {
    target:[NODE_PATH_CAPACITY]u8 `mirai:"text"`,
    property:anim.Property,
    slot:u8,
    encoding:anim.Key_Encoding,
    first_key,key_count:u32, // a sampled track is in its clip's stream and has none
}
// A span is a marker with a duration: the sections and windows of an action and the warp windows
// of a character name the spans of their clips. A marker with a target is on the entity the
// tracks of that target move: a camera or an actor of a cinematic.
Animation_Marker :: struct {
    time:f32,
    name:[ANIMATION_NAME_CAPACITY]u8 `mirai:"text"`,
    duration:f32, // 0: a moment
    target:[NODE_PATH_CAPACITY]u8 `mirai:"text"`, // empty: none
}

// The parts of a track target that drives a field, "<path>/@field/<Component>.<field>" or, for
// the entity that plays the clip, "@field/<Component>.<field>": the path of the entity, the name of
// the component and the path of the field inside it. "@field/<Component>" alone names a component
// without fields (Hidden), which the track gives and takes: field is then empty. False for any
// other target.
animation_field_target :: proc "contextless" (target:string) -> (node,component,field:string,ok:bool) {
    at:=-1
    for i:=len(target)-len(ANIMATION_FIELD_PATH);i>=0;i-=1 {
        if target[i:][:len(ANIMATION_FIELD_PATH)]==ANIMATION_FIELD_PATH && (i==0 || target[i-1]=='/') {at=i;break}
    }
    if at<0 {return}
    named:=target[at+len(ANIMATION_FIELD_PATH):]
    dot:=-1
    for i in 0..<len(named) {if named[i]=='.' {dot=i;break}}
    if dot<0 {
        if named=="" || len(named)>=ANIMATION_NAME_CAPACITY {return}
        return target[:max(at-1,0)],named,"",true
    }
    if dot==0 || dot==len(named)-1 || dot>=ANIMATION_NAME_CAPACITY || len(named)-dot-1>=ANIMATION_FIELD_CAPACITY {return}
    return target[:max(at-1,0)],named[:dot],named[dot+1:],true
}

Animation_Track_Desc :: struct {
    target:string,
    property:anim.Property,
    slot:u8,
    keys:[]anim.Keyframe,
}
Animation_Marker_Desc :: struct {time:f32,name:string,duration:f32,target:string}
Animation_Clip_Desc :: struct {
    name:string,
    tracks:[]Animation_Track_Desc,
    markers:[]Animation_Marker_Desc,
    root:Animation_Root,
    skeleton:base.Asset_Id,
}
Animation_Desc :: struct {
    id:base.Asset_Id,
    owner:base.Asset_Id, // the asset it is a part of: the prefab of the import that made it
    clips:[]Animation_Clip_Desc,
    source:^Import_Info,
}

Animation_View :: struct {
    clips:[]Animation_Clip,
    tracks:[]Animation_Track,
    keys:[]anim.Keyframe,
    markers:[]Animation_Marker,
    streams:[]u8,
    source:^Import_Info,
}

animation_document :: proc(doc:^Document,types:^Types,desc:Animation_Desc,allocator:=context.allocator) -> Error {
    if len(desc.clips)>ANIMATION_MAX_CLIPS {return .Invalid}
    track_count,key_count,marker_count:=0,0,0
    for clip in desc.clips {
        if len(clip.tracks)>ANIMATION_MAX_TRACKS-track_count || len(clip.markers)>ANIMATION_MAX_MARKERS-marker_count {return .Invalid}
        track_count+=len(clip.tracks);marker_count+=len(clip.markers)
        for track in clip.tracks {
            if len(track.keys)>ANIMATION_MAX_KEYS-key_count {return .Invalid}
            key_count+=len(track.keys)
        }
    }
    clips:=make([dynamic]Animation_Clip,context.temp_allocator)
    tracks:=make([dynamic]Animation_Track,context.temp_allocator)
    keys:=make([dynamic]anim.Keyframe,context.temp_allocator)
    markers:=make([dynamic]Animation_Marker,context.temp_allocator)
    for clip in desc.clips {
        if len(clip.name)==0 || len(clip.name)>=ANIMATION_NAME_CAPACITY {return .Invalid}
        row:=Animation_Clip{first_track=u32(len(tracks)),track_count=u32(len(clip.tracks)),first_marker=u32(len(markers)),marker_count=u32(len(clip.markers))}
        row.root,row.skeleton=clip.root,clip.skeleton
        text_set(row.name[:],clip.name)
        append(&clips,row)
        for track in clip.tracks {
            if len(track.target)>=NODE_PATH_CAPACITY {return .Invalid}
            stored:=Animation_Track{property=track.property,slot=track.slot,first_key=u32(len(keys)),key_count=u32(len(track.keys))}
            text_set(stored.target[:],track.target)
            append(&tracks,stored)
            append(&keys,..track.keys)
        }
        for marker in clip.markers {
            if len(marker.name)==0 || len(marker.name)>=ANIMATION_NAME_CAPACITY || len(marker.target)>=NODE_PATH_CAPACITY {return .Invalid}
            stored:=Animation_Marker{time=marker.time,duration=marker.duration}
            text_set(stored.name[:],marker.name);text_set(stored.target[:],marker.target)
            append(&markers,stored)
        }
    }
    view:=Animation_View{clips=clips[:],tracks=tracks[:],keys=keys[:],markers=markers[:]}
    if !animation_check(view) {return .Invalid}
    document_init(doc,KIND_ANIMATION,desc.id,allocator)
    doc.owner=desc.owner
    doc.kind_version=ANIMATION_VERSION
    error:=animation_tables(doc,types,view,desc)
    if error!=.None {document_destroy(doc)}
    return error
}

@(private="file")
animation_tables :: proc(doc:^Document,types:^Types,view:Animation_View,desc:Animation_Desc) -> Error {
    document_put(doc,types,"clips",view.clips,{}) or_return
    document_put(doc,types,"tracks",view.tracks,{}) or_return
    document_put(doc,types,"keys",view.keys,{}) or_return
    document_put(doc,types,"markers",view.markers,{}) or_return
    document_put(doc,types,"streams",view.streams,{.Bulk},ANIMATION_STREAMS_ALIGNMENT) or_return
    return import_put(doc,types,desc.source)
}

animation_save :: proc(path:string,types:^Types,desc:Animation_Desc,allocator:=context.allocator) -> Error {
    doc:Document
    animation_document(&doc,types,desc,allocator) or_return
    defer document_destroy(&doc)
    return document_save(&doc,path)
}

animation_view :: proc(a:^Asset,types:^Types) -> (view:Animation_View,error:Error) {
    kind_check(a,KIND_ANIMATION,ANIMATION_VERSION) or_return
    view.clips=table_rows(a,types,"clips",Animation_Clip) or_return
    view.tracks=table_rows(a,types,"tracks",Animation_Track) or_return
    view.keys=table_rows(a,types,"keys",anim.Keyframe) or_return
    view.markers=table_rows(a,types,"markers",Animation_Marker) or_return
    view.streams=table_rows(a,types,"streams",u8) or_return
    view.source=import_info(a,types) or_return
    if !animation_check(view) {return {},.Corrupt}
    return view,.None
}

// Every range inside its table, the keys of a track in time order, numbers
// finite and names ended and, for clips, different from each other, and the
// stream of a clip consistent with its tracks and inside streams.
animation_check :: proc(view:Animation_View) -> bool {
    if len(view.clips)>ANIMATION_MAX_CLIPS || len(view.tracks)>ANIMATION_MAX_TRACKS || len(view.keys)>ANIMATION_MAX_KEYS || len(view.markers)>ANIMATION_MAX_MARKERS {return false}
    for &clip,i in view.clips {
        if !text_valid(clip.name[:]) || clip.name[0]==0 {return false}
        if !text_valid(clip.root.bone[:]) {return false}
        if u64(clip.first_track)+u64(clip.track_count)>u64(len(view.tracks)) {return false}
        if u64(clip.first_marker)+u64(clip.marker_count)>u64(len(view.markers)) {return false}
        for &other in view.clips[:i] {
            if other.name==clip.name {return false}
        }
        tracks:=view.tracks[clip.first_track:][:clip.track_count]
        if clip.base_clip!=0 {
            if int(clip.base_clip)>i || clip.stream_bytes==0 {return false}
            ref:=view.clips[clip.base_clip-1]
            if ref.base_clip!=0 || ref.track_count!=clip.track_count || ref.skeleton!=clip.skeleton {return false}
            sampled:=false
            for &track,t in tracks {
                other:=&view.tracks[int(ref.first_track)+t]
                if track.target!=other.target || track.property!=other.property || track.slot!=other.slot {return false}
                sampled ||= track.encoding==.Sampled
            }
            if !sampled {return false}
        }
        if clip.stream_bytes==0 {
            for &track in tracks {if track.encoding!=.Raw {return false}}
            continue
        }
        if u64(clip.stream)+u64(clip.stream_bytes)+anim.STREAM_PADDING>u64(len(view.streams)) {return false}
        if bytes,ok:=anim.stream_check(view.streams[clip.stream:],tracks);!ok || bytes!=int(clip.stream_bytes) {return false}
    }
    for &track in view.tracks {
        if !text_valid(track.target[:]) || track.property>max(anim.Property) || track.encoding>max(anim.Key_Encoding) {return false}
        if track.encoding==.Sampled {
            if track.key_count!=0 || track.first_key!=0 {return false}
            continue
        }
        if u64(track.first_key)+u64(track.key_count)>u64(len(view.keys)) {return false}
        keys:=view.keys[track.first_key:][:track.key_count]
        for key,k in keys {
            if !finite(key.time,key.value[0],key.value[1],key.value[2],key.value[3]) || key.time<0 {return false}
            if key.ease>max(type_of(key.ease)) || key.interpolation>max(anim.Interpolation) {return false}
            if !finite(key.in_slope.x,key.in_slope.y,key.in_slope.z,key.in_slope.w,key.out_slope.x,key.out_slope.y,key.out_slope.z,key.out_slope.w) {return false}
            if track.property==.Rotation && abs(key.value.x)+abs(key.value.y)+abs(key.value.z)+abs(key.value.w)<1e-8 {return false}
            if key.interpolation==.Cubic_Spline && !key.tangents {return false}
            if k>0 && key.time<keys[k-1].time {return false}
        }
    }
    for &marker in view.markers {
        if !text_valid(marker.name[:]) || marker.name[0]==0 || !text_valid(marker.target[:]) || !finite(marker.time,marker.duration) || marker.time<0 || marker.duration<0 {return false}
    }
    return true
}

// What a library needs to hold the clips of a view once.
animation_library_desc :: proc(view:Animation_View) -> anim.Library_Desc {
    desc:=anim.Library_Desc{max_clips=max(len(view.clips),1)}
    if !animation_check(view) {return desc}
    for clip in view.clips {
        desc.max_tracks+=int(clip.track_count);desc.max_markers+=int(clip.marker_count);desc.max_stream_bytes+=int(clip.stream_bytes)
        for track in view.tracks[clip.first_track:][:clip.track_count] {if track.encoding==.Raw {desc.max_keys+=int(track.key_count)}}
    }
    desc.max_tracks=max(desc.max_tracks,1);desc.max_keys=max(desc.max_keys,1)
    return desc
}

// The clips of a view as descriptions to change and save again: their names,
// tracks and markers point into the view, which must stay open until they are
// saved. False when allocator has no room for them or a track is sampled: a
// cooked asset is not edited.
animation_descs :: proc(view:Animation_View,allocator:=context.allocator) -> (clips:[]Animation_Clip_Desc,ok:bool) {
    for track in view.tracks {if track.encoding!=.Raw {return nil,false}}
    error:mem.Allocator_Error
    if clips,error=make([]Animation_Clip_Desc,len(view.clips),allocator);error!=nil {return nil,false}
    for &clip,i in view.clips {
        tracks,e1:=make([]Animation_Track_Desc,int(clip.track_count),allocator)
        markers,e2:=make([]Animation_Marker_Desc,int(clip.marker_count),allocator)
        if e1!=nil || e2!=nil {return nil,false}
        for &track,j in view.tracks[clip.first_track:][:clip.track_count] {tracks[j]={target=base.text_get(track.target[:]),property=track.property,slot=track.slot,keys=view.keys[track.first_key:][:track.key_count]}}
        for &marker,j in view.markers[clip.first_marker:][:clip.marker_count] {markers[j]={marker.time,base.text_get(marker.name[:]),marker.duration,base.text_get(marker.target[:])}}
        clips[i]={name=base.text_get(clip.name[:]),tracks=tracks,markers=markers,root=clip.root,skeleton=clip.skeleton}
    }
    return clips,true
}

// Adds the clips of a checked view to a library, in their order, each with
// the loop given. Tracks and clips carry the name_hash of their names (0 for
// a track without target); the id of a marker is its row in view.markers.
// Returns the first clip, or 0 without changes when the library has no room.
animation_clips_add :: proc(view:Animation_View,lib:^anim.Library,loop:=anim.Loop.Once) -> anim.Clip {
    if !animation_check(view) || len(view.clips)>len(lib.clips)-lib.clip_count {return 0}
    needed_tracks,needed_keys,needed_markers,needed_streams:u64
    for clip in view.clips {
        needed_tracks+=u64(clip.track_count);needed_markers+=u64(clip.marker_count);needed_streams+=u64(clip.stream_bytes)
        for track in view.tracks[clip.first_track:][:clip.track_count] {if track.encoding==.Raw {needed_keys+=u64(track.key_count)}}
    }
    if needed_keys>u64(len(lib.keys)-lib.key_count) {return 0}
    if needed_streams>0 && needed_streams>u64(max(len(lib.streams)-anim.STREAM_PADDING-lib.stream_bytes,0)) {return 0}
    if needed_tracks>u64(len(lib.tracks)-lib.track_count) || needed_markers>u64(len(lib.markers)-lib.marker_count) {return 0}
    first:anim.Clip
    for &clip in view.clips {
        tracks:=make([]anim.Track_Desc,clip.track_count,context.temp_allocator)
        for &track,i in view.tracks[clip.first_track:][:clip.track_count] {
            target:=serial.text_field(track.target[:])
            tracks[i]={target=target!=""?base.name_hash(target):0,property=track.property,slot=track.slot,encoding=track.encoding}
            if track.encoding==.Raw {tracks[i].keys=view.keys[track.first_key:][:track.key_count]}
        }
        markers:=make([]anim.Marker,clip.marker_count,context.temp_allocator)
        for &marker,i in view.markers[clip.first_marker:][:clip.marker_count] {
            markers[i]={marker.time,clip.first_marker+u32(i),marker.duration}
        }
        stream:=view.streams[clip.stream:][:clip.stream_bytes] if clip.stream_bytes>0 else nil
        ref:=first+clip.base_clip-1 if clip.base_clip!=0 else 0
        added,_:=anim.clip_add(lib,{base_clip=ref,name=base.name_hash(serial.text_field(clip.name[:])),loop=loop,tracks=tracks,markers=markers,stream=stream})
        if added==0 {return 0}
        if first==0 {first=added}
    }
    return first
}

// The bytes of the longest path of a node: a NODE_PATH_CAPACITY field also
// holds the curves of its morph targets, whose names have up to 63.
NODE_PATH_MAX :: NODE_PATH_CAPACITY-1-len(ANIMATION_MORPH_PATH)-63

// In a path longer than NODE_PATH_MAX, the segment of the parent of the node: this
// and the base.name_hash of the path of that parent, in 16 hex digits.
NODE_PATH_HASH :: "_h"
@(private="file")
NODE_PATH_HASH_BYTES :: len(NODE_PATH_HASH)+16

// The path of the node called name under the one of path parent ("" for a
// root): name is one more segment, with "/" as %2F and "%" as %25. One longer
// than NODE_PATH_MAX keeps the first ancestors, its parent by its hash and its
// name: "a/b/_h0123456789abcdef/name". Whoever names the node makes the same
// path, and its descendants go on from it. In the temp allocator.
node_path_join :: proc(parent,name:string) -> string {
    START :: NODE_PATH_CAPACITY/2
    NAME :: NODE_PATH_MAX-START-NODE_PATH_HASH_BYTES-2
    segment,_:=strings.replace_all(name,"%","%25",context.temp_allocator)
    segment,_=strings.replace_all(segment,"/","%2F",context.temp_allocator)
    fits :: proc(parent,segment:string) -> bool {return len(parent)+int(parent!="")+len(segment)<=NODE_PATH_MAX}
    if !fits(parent,segment) && len(segment)>NAME {
        segment=fmt.tprintf("%s%s%016x",segment[:base.text_fit(segment,NAME-NODE_PATH_HASH_BYTES)],NODE_PATH_HASH,base.name_hash(segment))
    }
    if parent=="" {return segment}
    if fits(parent,segment) {return fmt.tprintf("%s/%s",parent,segment)}
    start:=parent[:max(strings.last_index_byte(parent[:min(len(parent),START+1)],'/'),0)]
    return fmt.tprintf("%s%s%s%016x/%s",start,"" if start=="" else "/",NODE_PATH_HASH,base.name_hash(parent),segment)
}

// The base.name_hash of the path a prefix of the path of a node stands for.
@(private="file")
node_path_hash :: proc(prefix:string) -> u64 {
    last:=prefix[strings.last_index_byte(prefix,'/')+1:]
    if len(last)==NODE_PATH_HASH_BYTES && strings.has_prefix(last,NODE_PATH_HASH) {
        if hash,ok:=strconv.parse_u64_of_base(last[len(NODE_PATH_HASH):],16);ok {return hash}
    }
    return base.name_hash(prefix)
}

// For each track of a checked view, a transform track of the bone its target
// hangs from in the same clip, -1 for none: the parent of "a/b" is the nearest
// of "a" and "" that the clip moves. False when allocator has no room.
animation_parents :: proc(view:Animation_View,allocator:=context.allocator) -> (parents:[]i32,ok:bool) {
    error:mem.Allocator_Error
    if parents,error=make([]i32,len(view.tracks),allocator);error!=nil {return nil,false}
    bones:=make(map[u64]i32,allocator=context.temp_allocator)
    for clip in view.clips {
        tracks:=view.tracks[clip.first_track:][:clip.track_count]
        clear(&bones)
        for &track,i in tracks {
            if track.property>.Scale || track.slot!=0 {continue}
            key:=base.name_hash(base.text_get(track.target[:]))
            if key not_in bones {bones[key]=i32(int(clip.first_track)+i)}
        }
        for &track,i in tracks {
            at:=int(clip.first_track)+i
            parents[at]=-1
            if track.property>.Scale {continue}
            path:=base.text_get(track.target[:])
            for path!="" {
                slash:=strings.last_index_byte(path,'/')
                path=path[:slash] if slash>=0 else ""
                if parent,found:=bones[node_path_hash(path)];found {parents[at]=parent;break}
            }
        }
    }
    return parents,true
}

// Opens the .skeleton of an id into `file`: false when there is none.
Skeleton_Open :: #type proc(data:rawptr,id:base.Asset_Id,file:^Asset) -> bool

// Opens a skeleton of a registry, with what it holds in memory.
skeleton_open_registry :: proc(data:rawptr,id:base.Asset_Id,file:^Asset) -> bool {
    r:=(^Registry)(data)
    found,present:=registry_find(r,id)
    if !present || found.kind!=KIND_SKELETON {return false}
    bytes,error:=registry_read(r,found.path,context.temp_allocator)
    return error==.None && asset_open(file,bytes,context.temp_allocator)==.None
}

// The hierarchy and rest pose of a checked skeleton, in the allocator.
skeleton_anim :: proc(view:Skeleton_View,allocator:=context.allocator) -> (skeleton:anim.Skeleton,ok:bool) {
    n:=len(view.bones)
    e1,e2,e3:mem.Allocator_Error
    skeleton.parents,e1=make([]i32,n,allocator)
    skeleton.names,e2=make([]u64,n,allocator)
    skeleton.rest,e3=make([]mm.Transform,n,allocator)
    if e1!=nil || e2!=nil || e3!=nil {delete(skeleton.parents,allocator);delete(skeleton.names,allocator);delete(skeleton.rest,allocator);return {},false}
    for &bone,i in view.bones {skeleton.parents[i],skeleton.names[i],skeleton.rest[i]=bone.parent,bone.target,{bone.translation,bone.rotation,bone.scale}}
    return skeleton,true
}

// Compresses the clips a library holds of a checked view, which
// animation_clips_add added first and in order: what the runtime plays. Each
// clip is measured on the skeleton it names, which `open` opens; one that does
// not open is measured on its tracks alone. A cooked view already holds its
// streams and only prepares the library. With a worker the clips are compressed
// on its job system (anim.library_compress).
animation_compress :: proc(view:Animation_View,lib:^anim.Library,types:^Types,open:Skeleton_Open=nil,data:rawptr=nil,config:=anim.COMPRESS_DEFAULT,bases:[]anim.Clip=nil,worker:=jobs.Worker_Ref{}) -> (stats:anim.Compress_Stats,error:anim.Compress_Error) {
    if lib==nil || lib.track_count!=len(view.tracks) {return {},.Invalid}
    for track in view.tracks {
        if track.encoding!=.Raw {lib.prepared=true;return {},.None}
    }
    parents,ok:=animation_parents(view,context.temp_allocator)
    if !ok {return {},.Out_Of_Memory}
    skeletons:=make([]anim.Skeleton,len(view.clips),context.temp_allocator)
    for &clip,i in view.clips {
        if clip.skeleton=={} || open==nil {continue}
        for &other,j in view.clips[:i] {if other.skeleton==clip.skeleton {skeletons[i]=skeletons[j];break}}
        if len(skeletons[i].parents)>0 {continue}
        file:Asset
        if !open(data,clip.skeleton,&file) {continue}
        if skeleton,read:=skeleton_view(&file,types);read==.None {skeletons[i],_=skeleton_anim(skeleton,context.temp_allocator)}
        asset_close(&file)
    }
    if bases!=nil && len(bases)!=len(view.clips) {return {},.Invalid}
    for ref,i in bases {
        if ref!=0 && (int(ref)>i || view.clips[ref-1].skeleton!=view.clips[i].skeleton) {return {},.Invalid}
    }
    refs:=bases
    if bases!=nil && lib.clip_count==2*len(view.clips) {
        // Host loop variants share the originals' tracks.
        e:mem.Allocator_Error
        refs,e=make([]anim.Clip,lib.clip_count,context.temp_allocator)
        if e!=nil {return {},.Out_Of_Memory}
        copy(refs,bases);copy(refs[len(bases):],bases)
    }
    return anim.library_compress(lib,parents,skeletons,config,refs,worker)
}

// The cooked asset of a view whose clips `lib` holds as animation_compress
// left them, first and in order: the same clips, names and markers, with the
// streams of lib.
animation_cooked_document :: proc(doc:^Document,types:^Types,id,owner:base.Asset_Id,view:Animation_View,lib:^anim.Library,allocator:=context.allocator) -> Error {
    if lib==nil || !lib.prepared || lib.database!=nil || lib.track_count!=len(view.tracks) || lib.key_count>len(lib.keys) || lib.clip_count<len(view.clips) || lib.stream_bytes<0 || lib.stream_bytes>0 && lib.stream_bytes+anim.STREAM_PADDING>len(lib.streams) {return .Invalid}
    tracks:=make([]Animation_Track,len(view.tracks),context.temp_allocator)
    for &track,i in tracks {
        stored:=lib.tracks[i]
        track=view.tracks[i]
        track.encoding,track.first_key,track.key_count=stored.encoding,stored.first,stored.count
        if stored.encoding==.Sampled {track.first_key,track.key_count=0,0}
    }
    clips:=make([]Animation_Clip,len(view.clips),context.temp_allocator)
    for &clip,i in clips {
        clip=view.clips[i]
        clip.stream,clip.stream_bytes=lib.clips[i].stream,lib.clips[i].stream_bytes
        clip.base_clip=anim.clip_base(lib,anim.Clip(i+1))
    }
    cooked:=Animation_View{clips=clips,tracks=tracks,keys=lib.keys[:lib.key_count],markers=view.markers,source=view.source}
    if lib.stream_bytes>0 {cooked.streams=lib.streams[:lib.stream_bytes+anim.STREAM_PADDING]}
    if !animation_check(cooked) {return .Invalid}
    document_init(doc,KIND_ANIMATION,id,allocator)
    doc.owner=owner
    doc.kind_version=ANIMATION_VERSION
    error:=animation_tables(doc,types,cooked,{source=view.source})
    if error!=.None {document_destroy(doc)}
    return error
}
