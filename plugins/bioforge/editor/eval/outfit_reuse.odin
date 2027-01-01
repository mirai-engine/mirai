package eval

import "core:math/linalg"
import "core:strings"
import "mirai:asset"
import anim "mirai:std/anim"
import "mirai:std/base"
import mm "mirai:std/math"

Outfit_Audit :: struct {
    matched,unmatched,missing_body,dynamic_candidates,missing_twists:int,
    weighted,unmatched_weighted,weighted_dynamic:int,
    slots,morphs:int,
    possible_fusion:bool,
    // Local rest deltas over matched parent-child pairs only, in radians and rig units.
    comparable:int,
    max_angle,max_length_delta:f32,
}

// The same path and short-name hashes the animation runtime passes to follow_prepare.
@(private)
outfit_topology :: proc(bones:[]asset.Skeleton_Bone) -> (s:anim.Skeleton,names:[]u64,ok:bool) {
    a:=context.temp_allocator
    parents,e1:=make([]i32,len(bones),a)
    paths,e2:=make([]u64,len(bones),a)
    aliases,e3:=make([]u64,len(bones),a)
    if e1!=nil || e2!=nil || e3!=nil {return}
    for &b,i in bones {
        parents[i]=b.parent
        paths[i]=b.target
        aliases[i]=base.name_hash(base.text_get(b.name[:]))
    }
    return {parents=parents,names=paths},aliases,true
}

// Caller supplies one pairing per outfit bone. A single slot cannot hide skin separately.
// Dynamic names are hints only. Attachment anchors alone do not imply motion.
outfit_audit :: proc(source,target:asset.Skeleton_View,mesh:asset.Mesh_View,
    pairs:[]anim.Follow_Bone) -> (audit:Outfit_Audit,ok:bool) {
    if !asset.mesh_skeleton_check(mesh,source) || !asset.skeleton_check(target) {return}
    follower,fn,fok:=outfit_topology(source.bones)
    leader,ln,lok:=outfit_topology(target.bones)
    if !fok || !lok {return}
    shared,prepared:=anim.follow_prepare(follower,leader,fn,ln,pairs)
    if !prepared {return}
    body,detected:=asset.skeleton_body_detect(source.bones,anim.body_map_empty())
    if !detected {return}
    used,err:=make([]bool,len(pairs),context.temp_allocator)
    if err!=nil {return}
    for v in mesh.skin {
        for weight,j in v.weights {
            if weight>0 {used[mesh.joints[v.joints[j]].node]=true}
        }
    }
    audit.matched=shared
    audit.unmatched=len(pairs)-shared
    audit.slots=len(mesh.slots)
    audit.possible_fusion=audit.slots==1
    audit.morphs=len(mesh.morphs)
    for index in body.bones {
        if index>=0 && pairs[index].leader<0 {audit.missing_body+=1}
    }
    for pair,i in pairs {
        b:=&source.bones[i]
        if used[i] {audit.weighted+=1}
        if pair.leader<0 {
            if used[i] {audit.unmatched_weighted+=1}
            name:=base.text_get(b.name[:])
            if strings.has_prefix(name,"dyn_") || strings.contains(name,"hair") ||
               strings.has_prefix(name,"cape") || strings.contains(name,"pouch") {
                audit.dynamic_candidates+=1
                if used[i] {audit.weighted_dynamic+=1}
            }
            if strings.contains(name,"twist") {audit.missing_twists+=1}
        } else if pair.local {
            other:=&target.bones[pair.leader]
            audit.comparable+=1
            audit.max_angle=max(audit.max_angle,mm.quat_angle(b.rotation,other.rotation))
            delta:=linalg.length(b.translation)-linalg.length(other.translation)
            audit.max_length_delta=max(audit.max_length_delta,abs(delta))
        }
    }
    return audit,true
}
