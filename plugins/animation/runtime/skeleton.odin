package anim

import "core:mem"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:math/linalg"
import "mirai:asset"
import "mirai:core"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"
import lib "mirai:std/anim"
import "base:runtime"

// The one link by which a rig takes the finished pose of another (Rig.leader): a mesh of the same
// skeleton shows the pose of rig instead of posing its own, and one of another skeleton (a modular
// head) follows it on the bones they share by name or path, keeping its own animation on the
// bones only it has. A character of other proportions plays the clips itself: they are retargeted
// onto its skeleton (asset.animation_retarget).
@(component,replicated,description="Takes the finished pose of another rig: clothing of its skeleton that shares it, or a head of another skeleton that follows it on the bones they share by name.")
Pose_Source :: struct {rig:core.Entity}

// A bone by its path, or by its name when no other bone has it. A text that
// starts with BODY_LABEL names a part of the body of the skeleton instead
// (lib.BODY_PART_NAMES: "@hand_l"), and in a mask or an over also a region
// (lib.BODY_REGION_NAMES: "@upper_body"), which wins over the part of the
// same name ("@head"). A label follows the body the .skeleton keeps.
Bone_Ref :: struct {path:[asset.NODE_PATH_CAPACITY]u8 `mirai:"text,names=bone"`}

BODY_LABEL :: "@"

bone_ref :: proc(name:string) -> (Bone_Ref,bool) #optional_ok {
    result:Bone_Ref
    valid:=len(name)<len(result.path)
    for byte in name {if byte==0 {valid=false;break}}
    if !valid {for &byte in result.path {byte=0xff};return result,false}
    base.text_set(result.path[:],name)
    return result,true
}

bone_ref_hash :: proc "contextless" (reference:Bone_Ref) -> (u64,bool) #optional_ok {
    reference:=reference
    terminated:=false
    for byte in reference.path {if byte==0 {terminated=true;break}}
    if !terminated {return 0,false}
    path:=base.text_get(reference.path[:])
    return base.name_hash(path) if path!="" else 0,true
}

// The label of a part of the body.
bone_ref_part :: proc(part:lib.Body_Part) -> Bone_Ref {
    names:=lib.BODY_PART_NAMES
    result:Bone_Ref
    at:=copy(result.path[:],BODY_LABEL)
    copy(result.path[at:],names[part])
    return result
}

// The part and the regions of the body the label with this hash names: a
// part, a region or both ("@head").
@(private)
body_label :: proc "contextless" (hash:u64) -> (part:lib.Body_Part,regions:lib.Body_Regions,is_part,is_region:bool) {
    if hash==0 {return}
    buffer:[64]u8
    at:=copy(buffer[:],BODY_LABEL)
    for name,value in lib.BODY_PART_NAMES {
        if base.name_hash(string(buffer[:at+copy(buffer[at:],name)]))==hash {part,is_part=value,true;break}
    }
    for entry in lib.BODY_REGION_NAMES {
        if base.name_hash(string(buffer[:at+copy(buffer[at:],entry.name)]))==hash {regions,is_region=entry.regions,true;break}
    }
    return
}

// How to fix a reference a rig could not resolve.
bone_fix :: proc(reference:Bone_Ref) -> string {
    reference:=reference
    if strings.has_prefix(base.text_get(reference.path[:]),BODY_LABEL) {return "name a part of its body: skeleton.body.detect finds them and skeleton.body.set fixes them"}
    return "name one of its bones (animation.asset.inspect lists them)"
}

// The bone of a skeleton a reference names, or -1: by path, by a name no
// other bone has, or by the label of a part of its body.
skeleton_bone_find :: proc(bones:[]asset.Skeleton_Bone,body:lib.Body_Map,reference:Bone_Ref) -> int {
    reference:=reference
    text:=base.text_get(reference.path[:])
    if text=="" {return -1}
    for &bone,i in bones {if base.text_get(bone.path[:])==text {return i}}
    found:=-1
    for &bone,i in bones {
        if base.text_get(bone.name[:])!=text {continue}
        if found>=0 {return -1}
        found=i
    }
    if found>=0 || !strings.has_prefix(text,BODY_LABEL) {return found}
    part,named:=lib.body_part_parse(text[len(BODY_LABEL):])
    return int(body.bones[part]) if named else -1
}

Skeleton_Content :: struct {
    id:base.Asset_Id,
    stamp:[2]i64,
    checked,revision:u64,
    topology:^Skeleton_Topology,
    bones:[]asset.Skeleton_Bone,
    sockets:[]asset.Skeleton_Socket,
    mirror:[]i32, // by bone: the one whose name names the other side, itself when none or several do
    body:lib.Body_Map, // on these bones; empty without a body
    error:asset.Error, // of the last read; Invalid: no bones
}

@(storage,life="host",shared,replay_driver="cache")
Skeleton_Assets :: struct {
    allocator:mem.Allocator,
    contents:[dynamic]Skeleton_Content,
    rows:map[base.Asset_Id]u32,
}

skeleton_assets_free :: proc(cache:^Skeleton_Assets) {
    if cache.allocator.procedure!=nil {context.allocator=cache.allocator}
    for content in cache.contents {skeleton_topology_release(content.topology);delete(content.bones);delete(content.sockets);delete(content.mirror)}
    delete(cache.contents);delete(cache.rows)
    cache^={}
}

// Advances when what the plugin reads of the assets may have changed: a file
// of the registry, on disk or in its memory, or what the host gave out
// of one. A content looks at its record again only then. Never 0.
@(private)
assets_stamp :: proc "contextless" (assets:^host.Assets) -> u64 {return assets.revision+assets.registry.revision+1}

skeleton_content :: proc(cache:^Skeleton_Assets,assets:^host.Assets,allocator:runtime.Allocator,id:base.Asset_Id) -> ^Skeleton_Content {
    if cache==nil || assets==nil || id=={} {return nil}
    context.allocator=allocator;cache.allocator=allocator
    if cache.rows==nil {cache.rows=make(map[base.Asset_Id]u32,allocator)}
    row,found:=cache.rows[id]
    if !found {
        row=u32(len(cache.contents))
        if append(&cache.contents,Skeleton_Content{id=id})!=1 {return nil}
        if map_insert(&cache.rows,id,row)==nil {pop(&cache.contents);return nil}
    }
    content:=&cache.contents[row]
    if content.checked==assets_stamp(assets) {return content if len(content.bones)>0 else nil}
    record,exists:=asset.registry_find(&assets.registry,id)
    stamp:=[2]i64{}
    if exists {stamp={record.size,record.time}}
    if found && content.checked!=0 && content.stamp==stamp {content.checked=assets_stamp(assets);return content if len(content.bones)>0 else nil}
    bones:[]asset.Skeleton_Bone
    sockets:[]asset.Skeleton_Socket
    mirror:[]i32
    body:=lib.body_map_empty()
    error:=asset.Error.Not_Found
    if exists {bones,sockets,body,error=skeleton_read(assets,allocator,id)}
    if error==.None {
        paired:bool
        if mirror,paired=skeleton_mirror_pairs(bones,allocator);!paired {delete(bones);delete(sockets);bones,sockets=nil,nil;error=.Out_Of_Memory}
    }
    if error==.None && len(bones)==0 {error=.Invalid}
    content.error=error
    if error==.Out_Of_Memory {content.checked=0;return nil}
    skeleton_topology_release(content.topology);content.topology=nil
    delete(content.bones);delete(content.sockets);delete(content.mirror);content.bones,content.sockets,content.mirror=bones,sockets,mirror
    content.body=body if error==.None else lib.body_map_empty()
    content.stamp,content.checked=stamp,assets_stamp(assets);content.revision+=1
    return content if error==.None else nil
}

@(private)
skeleton_read :: proc(assets:^host.Assets,allocator:runtime.Allocator,id:base.Asset_Id) -> ([]asset.Skeleton_Bone,[]asset.Skeleton_Socket,lib.Body_Map,asset.Error) {
    file:asset.Asset
    if error:=host.assets_file(assets,id,asset.KIND_SKELETON,&file);error!=.None {return nil,nil,{},error}
    defer asset.asset_close(&file)
    view,error:=asset.skeleton_view(&file,&assets.types)
    if error!=.None {return nil,nil,{},error}
    bones,allocation:=make([]asset.Skeleton_Bone,len(view.bones),allocator)
    if allocation!=nil {return nil,nil,{},.Out_Of_Memory}
    copy(bones,view.bones)
    sockets,socket_allocation:=make([]asset.Skeleton_Socket,len(view.sockets),allocator)
    if socket_allocation!=nil {delete(bones);return nil,nil,{},.Out_Of_Memory}
    copy(sockets,view.sockets)
    return bones,sockets,asset.skeleton_body_map(view.bones,view.body,view.body_parts),.None
}

// Pairs each bone with the bone named for the other side (lib.mirror_name).
// A bone without side, or whose counterpart is missing, ambiguous or not
// mutual, pairs with itself.
skeleton_mirror_pairs :: proc(bones:[]asset.Skeleton_Bone,allocator:=context.allocator) -> (pairs:[]i32,ok:bool) {
    Named :: struct {hash:u64,bone:i32}
    error:mem.Allocator_Error
    if pairs,error=make([]i32,len(bones),allocator);error!=nil {return nil,false}
    named,named_error:=make([]Named,len(bones),context.temp_allocator)
    if named_error!=nil {delete(pairs,allocator);return nil,false}
    defer delete(named,context.temp_allocator)
    for &bone,i in bones {named[i]={base.name_hash(base.text_get(bone.name[:])),i32(i)};pairs[i]=i32(i)}
    slice.sort_by(named,proc(a,b:Named) -> bool {return a.hash<b.hash || a.hash==b.hash && a.bone<b.bone})
    buffer:[64]u8
    for &bone,i in bones {
        other,sided:=lib.mirror_name(base.text_get(bone.name[:]),buffer[:]);if !sided {continue}
        hash:=base.name_hash(other)
        at,_:=slice.binary_search_by(named,hash,proc(entry:Named,hash:u64) -> slice.Ordering {return .Less if entry.hash<hash else .Greater if entry.hash>hash else .Equal})
        for at>0 && named[at-1].hash==hash {at-=1}
        if at>=len(named) || named[at].hash!=hash || at+1<len(named) && named[at+1].hash==hash {continue}
        pairs[i]=named[at].bone
    }
    for &pair,i in pairs {if pairs[pair]!=i32(i) {pair=i32(i)}}
    return pairs,true
}

Pose_Topology :: struct {
    parents:[]i32,
    links:[]lib.Pose_Link,
    targets,aliases:[]u64,
    rest:[]mm.Transform,
    mirror_pairs:[]i32,
    mirror_corrections:[]mm.Quat,
    regions:[]i8,
}

Skeleton_Topology :: struct {
    allocator:mem.Allocator,
    refs:int,
    using data:Pose_Topology,
    plane:lib.Mirror_Plane,
    body:[lib.Body_Part]i32,
    sockets:[dynamic]Topology_Socket,
}
// A socket of a skeleton: base.name_hash of its name, the bone it is on (-1: none of the skeleton)
// and its offset in the axes of that bone.
Topology_Socket :: struct {name:u64,bone:i32,offset:mm.Transform}

playing_topology :: #force_inline proc "contextless" (state:^Playing) -> ^Pose_Topology {
    return &state.shared_topology.data if state.shared_topology!=nil else &state.owned_topology
}

@(private)
pose_topology_free :: proc(data:^Pose_Topology) {
    delete(data.parents);delete(data.links);delete(data.targets);delete(data.aliases);delete(data.rest)
    delete(data.mirror_pairs);delete(data.mirror_corrections);delete(data.regions)
    data^={}
}

@(private)
pose_topology_link :: proc(topology:^Pose_Topology) -> bool {
    if !binding_size(&topology.links,len(topology.parents)) {return false}
    _,ok:=lib.pose_hierarchy_prepare(topology.parents[:],topology.links[:])
    return ok
}

@(private)
skeleton_topology_retain :: proc(topology:^Skeleton_Topology) {
    if topology!=nil {sync.atomic_add(&topology.refs,1)}
}

@(private)
skeleton_topology_release :: proc(topology:^Skeleton_Topology) {
    if topology==nil || sync.atomic_sub(&topology.refs,1)!=1 {return}
    context.allocator=topology.allocator
    pose_topology_free(&topology.data)
    delete(topology.sockets)
    free(topology,topology.allocator)
}

@(private)
playing_topology_free :: proc(state:^Playing) {
    skeleton_topology_release(state.shared_topology)
    state.shared_topology=nil
    pose_topology_free(&state.owned_topology)
}

@(private)
skeleton_topology_make :: proc(content:^Skeleton_Content) -> (topology:^Skeleton_Topology,ok:bool) {
    if cached:=content.topology;cached!=nil {skeleton_topology_retain(cached);return cached,true}
    next,error:=new(Skeleton_Topology)
    if error!=nil {return nil,false}
    next.allocator,next.refs=context.allocator,1
    defer if !ok {skeleton_topology_release(next)}
    count:=len(content.bones)+1
    if !binding_size(&next.parents,count) || !binding_size(&next.targets,count) ||
        !binding_size(&next.aliases,count) || !binding_size(&next.rest,count) {return}
    next.parents[0],next.rest[0]=-1,mm.TRANSFORM_IDENTITY
    for &bone,i in content.bones {
        index:=i+1
        next.parents[index]=bone.parent+1
        next.targets[index]=bone.target
        next.rest[index]={bone.translation,bone.rotation,bone.scale}
        next.aliases[index]=base.name_hash(base.text_get(bone.name[:]))
    }
    if !pose_topology_link(&next.data) {return}
    next.plane=lib.MIRROR_PLANE_DEFAULT
    if len(content.mirror)==len(content.bones) {
        scratch,no_scratch:=make([]mm.Transform,count*2,context.temp_allocator)
        if no_scratch!=nil {return}
        defer delete(scratch,context.temp_allocator)
        if !binding_size(&next.mirror_pairs,count) || !binding_size(&next.mirror_corrections,count) {return}
        for pair,i in content.mirror {next.mirror_pairs[i+1]=pair+1}
        mirrored:bool
        next.plane,mirrored=lib.mirror_prepare(next.parents[:],next.mirror_pairs[:],next.rest[:],next.mirror_corrections[:],scratch)
        if !mirrored {delete(next.mirror_pairs);next.mirror_pairs=nil;delete(next.mirror_corrections);next.mirror_corrections=nil}
    }
    if reserve(&next.sockets,len(content.sockets))!=nil {return}
    for &socket in content.sockets {
        bone:=skeleton_bone_find(content.bones,content.body,{socket.bone})
        append(&next.sockets,Topology_Socket{base.name_hash(base.text_get(socket.name[:])),i32(bone+1) if bone>=0 else -1,socket.offset})
    }
    body:=content.body
    for &bone,part in body.bones {if bone>=0 {bone+=1;next.body[part]=bone}}
    if next.body!={} {
        if !binding_size(&next.regions,count) {return}
        if !lib.body_regions(next.parents[:],body,next.regions[:]) {delete(next.regions);next.regions=nil;next.body={}}
    }
    if content.checked!=0 {
        skeleton_topology_retain(next)
        content.topology=next
    }
    return next,true
}

skeleton_bind :: proc(playback:^Playback,state:^Playing,content:^Skeleton_Content,clip:^host.Content_Animation,transforms:^core.Table(core.Transform)) -> bool {
    root,exists:=core.get(transforms,state.entity)
    if !exists {return false}
    topology,ok:=skeleton_topology_make(content)
    if !ok {return false}
    count:=len(topology.rest)
    next:=Playing{shared_topology=topology}
    defer playing_free(&next)
    if !binding_size(&next.bindings,count) || !playing_pose_resize(&next,count) {return false}
    next.bindings[0]={entity=state.entity,parent=-1}
    for i in 1..<count {
        target:=topology.targets[i]
        driven:=targeted(&clip.lib,target) if clip!=nil else Property_Set{}
        next.bindings[i]={target=target,parent=topology.parents[i],driven=driven}
    }
    copy(playing_pose(&next,.Local),topology.rest[:]);copy(playing_pose(&next,.Previous),topology.rest[:])
    playing_pose(&next,.Local)[0],playing_pose(&next,.Previous)[0]=core.to_math(root),core.to_math(root)
    if !tracks_bind(playback,&next,clip) {return false}
    tracks_release(playback,state);state.tracks,next.tracks=next.tracks,0
    playing_topology_free(state)
    delete(state.bindings);delete(state.pose_slab)
    state.shared_topology,next.shared_topology=next.shared_topology,nil
    state.bindings,next.bindings=next.bindings,nil
    state.pose_slab,next.pose_slab=next.pose_slab,nil
    state.pose_count=next.pose_count;state.world=nil
    state.mirror_plane=topology.plane
    state.body=topology.body
    state.skeleton=content.id;state.skeleton_revision=content.revision
    playback.binding_revision+=1;state.bound=playback.binding_revision
    state.pose_ready=false
    return true
}

bone_resolve :: proc(state:^Playing,reference:Bone_Ref) -> int {
    if state==nil {return -1}
    hash,valid:=bone_ref_hash(reference)
    if !valid {return -1}
    return bone_find(state,hash)
}

// The bone with this hash of its path, of its name when no other bone has it,
// or of the label of a part of the body of the rig.
bone_find :: proc(state:^Playing,hash:u64) -> int {
    return topology_bone_find(playing_topology(state),state.body,hash)
}

// bone_find over a topology and the body of its skeleton.
@(private)
topology_bone_find :: proc(topology:^Pose_Topology,body:[lib.Body_Part]i32,hash:u64) -> int {
    if bone:=topology_bone_named(topology,hash);bone>=0 || body=={} {return bone}
    part,_,is_part,_:=body_label(hash)
    return int(body[part]) if is_part && body[part]>0 else -1
}

@(private)
topology_bone_named :: proc(topology:^Pose_Topology,hash:u64) -> int {
    for target,i in topology.targets {if target==hash {return i}}
    found:=-1
    for alias,i in topology.aliases {
        if hash==0 || alias!=hash {continue}
        if found>=0 {return -1}
        found=i
    }
    return found
}

// A branch of the body a layer moves: a bone, @part or @region and the bones below it. The share of
// the layer grows by 1/depth a bone down from where the branch starts, so the layer fades in along
// the chain instead of cutting at it; 0 and 1 cut.
LAYER_BRANCHES :: 4
Layer_Branch :: struct {bone:Bone_Ref,depth:u8 `mirai:"optional"`}
// A branch of the mask of that name, which an action may use in place of the branches of its layer.
// base is what stays there of the pose below: a hand may follow the action whole while its arm keeps
// some of the run. A branch inside another says it for its bones.
Mask_Branch :: struct {mask:[32]u8 `mirai:"text"`,bone:Bone_Ref,depth:u8 `mirai:"optional"`,base:f32 `mirai:"optional,min=0,max=1"`}
MASK_BRANCHES :: 16 // of one mask
MASK_ROWS :: 128
Layer_Over :: [MASK_BRANCHES]struct {bone:u64,depth:u8,base:f32} // the branches of a layer by base.name_hash of their reference; none: the whole pose

// The share of its layer each bone of state takes, into weights by binding: the most any branch of
// over gives it less what the innermost of them leaves to the base, or all of it without branches. False for a branch this rig does not have.
layer_mask :: proc(state:^Playing,over:Layer_Over,weights:[]f32) -> bool {
    n:=len(weights)
    if over=={} {slice.fill(weights,1);return true}
    slice.zero(weights)
    inner:=make([]struct {steps:int,base:f32},n,context.temp_allocator)
    if len(inner)!=n {return false}
    for branch in over {
        if branch.bone==0 {continue}
        root:=topology_bone_named(playing_topology(state),branch.bone)
        regions:lib.Body_Regions
        if root<0 {
            if state.body=={} {return false}
            part,named,is_part,is_region:=body_label(branch.bone)
            if is_region && len(playing_topology(state).regions)==n {regions=named} else if is_part && state.body[part]>0 {root=int(state.body[part])} else {return false}
        }
        step:=1/f32(max(branch.depth,1))
        for b in 0..<n {
            // Bones of the branch from b up to where it starts; parents come before their bones.
            steps:=0
            if root<0 {
                for at:=b;at>=0 && lib.body_region_inside(playing_topology(state).regions[at],regions);at=int(playing_topology(state).parents[at]) {steps+=1}
            } else {
                at:=b
                for at>root {at=int(playing_topology(state).parents[at]);steps+=1}
                steps=steps+1 if at==root else 0
            }
            weights[b]=max(weights[b],min(f32(steps)*step,1))
            if steps>0 && (inner[b].steps==0 || steps<inner[b].steps) {inner[b]={steps,branch.base}}
        }
    }
    for &weight,b in weights {weight*=1-inner[b].base}
    return true
}

bone_target :: proc(state:^Playing,hash:u64) -> u64 {
    index:=bone_find(state,hash)
    return playing_topology(state).targets[index] if index>=0 else hash
}

// A clip moves its root bone in the space of the bone's parent; the root motion of the rig is in
// the space of the rig. Bones above the root, such as the armature of an import that scales
// centimeters to meters and turns Z up into Y up, carry it there with their rest.
root_motion_to_rig :: proc "contextless" (state:^Playing,root:u64,moved:mm.Vec3,turned:mm.Quat) -> (mm.Vec3,mm.Quat) {
    bone:=-1
    for target,i in playing_topology(state).targets {if target==root {bone=i;break}}
    if bone<0 || bone>=len(playing_topology(state).parents) || len(playing_topology(state).rest)!=len(playing_topology(state).parents) || playing_topology(state).parents[bone]<0 {return moved,turned}
    above:=mm.TRANSFORM_IDENTITY
    steps:=0
    // Only the bones above the root: a bound rig's first slot is its entity (no target), whose
    // Transform when it was bound is not part of the rig's space.
    for parent:=playing_topology(state).parents[bone];parent>=0 && int(parent)<len(playing_topology(state).rest) && steps<len(playing_topology(state).rest);parent=playing_topology(state).parents[parent] {
        if int(parent)<len(playing_topology(state).targets) && playing_topology(state).targets[parent]==0 {break}
        above=mm.transform_compose(playing_topology(state).rest[parent],above);steps+=1
    }
    return mm.transform_vector(above,moved),linalg.normalize(above.rotation*turned*conj(above.rotation))
}

// A bone of the skeleton of a rig, resolved once (animation_bone_bind, rig_bone): its index in the
// poses of the rig and the bound of its bindings, which a change of its skeleton moves.
Bone_Handle :: struct {rig:core.Entity,index:i32,revision:u64}

animation_bone_bind :: proc(playback:core.Ref(Playback),rig:core.Entity,bone:Bone_Ref) -> (Bone_Handle,bool) {
    state:=constraint_playing(playback,rig)
    index:=bone_resolve(state,bone)
    if index<0 {return {},false}
    return {rig,i32(index),state.bound},true
}

// World poses of the current sampled animation, before physics and constraints.
animation_sample_pose :: proc(playback:core.Ref(Playback),rig:core.Entity,out:[]mm.Transform,parent_world:=mm.TRANSFORM_IDENTITY) -> (count:int,revision:u64,ok:bool) {
    state:=constraint_playing(playback,rig)
    if state==nil || state.seen!=playback.frame {return}
    count,revision=len(playing_pose(state,.Sampled)),state.bound
    if len(out)<count {return}
    ok=lib.skeleton_world(playing_skeleton(state),playing_pose(state,.Sampled),out[:count],parent_world)
    return
}

// A pose reader waits for the first sample of a new rig. An entity that is no rig does not wait.
animation_rig_waits :: proc(playback:core.Ref(Playback),rig:core.Entity) -> bool {
    if playback.ptr==nil || rig_find(playback.ptr,rig)<0 {return false}
    state:=constraint_playing(playback,rig)
    return state==nil || !state.pose_ready
}
