package animation_editor

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import "mirai:editor"
import "mirai:host"
import lib "mirai:std/anim"
import "mirai:std/base"
import mm "mirai:std/math"
import anim "plugins:animation/runtime"

// What is attached touches its bone, or another part drawn of its model; a
// guessed offset or a pivot far from the triangles leaves it floating, by more
// than its size allows.
@(test)
an_attachment_far_from_its_bone_floats :: proc(t:^testing.T) {
    // A hull 4 m long around the bone that carries it, and a body of a
    // character 1.8 m tall around its hip.
    hull:=[]mm.Aabb{{{-1.8,-1,-2},{1.8,1,2}}}
    body:=[]mm.Aabb{{{-0.25,-1,-0.15},{0.25,0.8,0.15}}}
    Case :: struct {bone,low,high:[3]f32,parts:[]mm.Aabb,far:bool,what:string}
    for c in ([]Case{
        {{0,0,0},{-0.05,-0.05,-0.1},{0.05,0.05,0.9},nil,false,"a sword held at its grip"},
        {{0,0,0},{0.12,-0.3,-0.3},{0.16,0.3,0.3},nil,false,"a shield a hand's width off the spine"},
        {{0,0,0},{0.5,-0.05,-0.05},{0.6,0.05,0.8},nil,true,"a scabbard half a metre off the hip"},
        {{0,0,0},{0.05,0,0},{0.07,0.02,0.02},nil,false,"a ring a few centimetres off its bone"},
        {{0,0,0},{2,2,2},{2.1,2.1,4.6},nil,true,"a blade at a guessed offset"},
        {{0,0,0},{1.5,0.9,0.1},{1.6,1.0,0.25},hull,false,"a key on the console of a hull 1.5 m from its bone"},
        {{0,0,0},{1.75,-0.3,-0.6},{2.1,0.3,0.6},hull,false,"a door on the side of a hull"},
        {{0,0,0},{3.5,3,3},{3.6,3.1,3.6},hull,true,"a part of a vehicle at a guessed offset, off its hull"},
        {{0,0,0},{0.5,-0.05,-0.05},{0.6,0.05,0.8},body,true,"a scabbard half a metre off the hip, beside the body"},
        {{0,0,0},{2,2,2},{2.1,2.1,4.6},body,true,"a blade at a guessed offset, off the body"},
    }) {
        distance,tolerance,far:=attachment_far(c.bone,c.low,c.high,c.parts)
        testing.expectf(t,far==c.far,"%s: far %v (%.2f m, allows %.2f m)",c.what,far,distance,tolerance)
    }
}

@(test)
character_bindings_audit_flags_missing_clips_and_wrong_skeletons :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"character-audit")
    if folder=="" {return}
    assets_dir:=fmt.tprintf("%s/assets",folder)
    testing.expect(t,os.make_directory_all(assets_dir)==nil)

    assets:host.Assets
    asset.types_init(&assets.types)
    defer asset.types_destroy(&assets.types)

    SKEL_ID :: base.Asset_Id{0x701,1}
    ANIM_OK_ID :: base.Asset_Id{0x702,1}
    ANIM_BAD_SKEL_ID :: base.Asset_Id{0x703,1}
    CHAR_OK_ID :: base.Asset_Id{0x704,1}
    CHAR_MISSING_CLIP_ID :: base.Asset_Id{0x705,1}
    CHAR_BAD_SKEL_ID :: base.Asset_Id{0x706,1}

    // Skeleton with one bone "Armature/Hips".
    {
        bone:=asset.Skeleton_Bone{parent=-1,rotation=1,scale={1,1,1},target=base.name_hash("Armature/Hips")}
        base.text_set(bone.name[:],"Hips")
        base.text_set(bone.path[:],"Armature/Hips")
        doc:asset.Document
        testing.expect_value(t,asset.skeleton_document(&doc,&assets.types,{id=SKEL_ID,bones={bone}},context.temp_allocator),asset.Error.None)
        defer asset.document_destroy(&doc)
        testing.expect_value(t,asset.document_save(&doc,fmt.tprintf("%s/hero.skeleton",assets_dir)),asset.Error.None)
    }
    keys:=[]lib.Keyframe{{time=0,value={0,0,0,0}},{time=1,value={0,1,0,0}}}
    {
        doc:asset.Document
        testing.expect_value(t,asset.animation_document(&doc,&assets.types,{
            id=ANIM_OK_ID,
            clips={{name="idle",skeleton=SKEL_ID,tracks={{target="Armature/Hips",property=.Position,keys=keys}}}},
        },context.temp_allocator),asset.Error.None)
        defer asset.document_destroy(&doc)
        testing.expect_value(t,asset.document_save(&doc,fmt.tprintf("%s/ok.anim",assets_dir)),asset.Error.None)
    }
    {
        doc:asset.Document
        testing.expect_value(t,asset.animation_document(&doc,&assets.types,{
            id=ANIM_BAD_SKEL_ID,
            clips={{name="idle",skeleton=SKEL_ID,tracks={{target="OtherRig/Pelvis",property=.Position,keys=keys}}}},
        },context.temp_allocator),asset.Error.None)
        defer asset.document_destroy(&doc)
        testing.expect_value(t,asset.document_save(&doc,fmt.tprintf("%s/bad.anim",assets_dir)),asset.Error.None)
    }
    save_char :: proc(t:^testing.T,path:string,types:^asset.Types,id,anim_id:base.Asset_Id,clip_name:string) {
        set:=anim.character_set_make(anim_id)
        clip:=anim.Match_Source{modes=1,loop=true}
        base.text_set(clip.clip[:],clip_name)
        set.match.clips={clip}
        testing.expect_value(t,anim.character_save(path,types,id,set,context.temp_allocator),asset.Error.None)
    }
    save_char(t,fmt.tprintf("%s/ok.character",assets_dir),&assets.types,CHAR_OK_ID,ANIM_OK_ID,"idle")
    save_char(t,fmt.tprintf("%s/missing.character",assets_dir),&assets.types,CHAR_MISSING_CLIP_ID,ANIM_OK_ID,"missing_clip")
    save_char(t,fmt.tprintf("%s/bad_skel.character",assets_dir),&assets.types,CHAR_BAD_SKEL_ID,ANIM_BAD_SKEL_ID,"idle")

    testing.expect(t,asset.registry_init(&assets.registry,assets_dir,""))
    defer asset.registry_destroy(&assets.registry)
    testing.expect_value(t,asset.registry_scan(&assets.registry),asset.Error.None)

    Audit_Test_World :: struct {
        entities:core.Entities,
        animations:core.Table(anim.Animation),
    }
    tables:=[1]core.Table_Info{{name="Animation",place=.World,type=anim.Animation,info=type_info_of(anim.Animation),offset=offset_of(Audit_Test_World,animations)}}
    info:=core.World_Info{entities=offset_of(Audit_Test_World,entities),tables=tables[:]}
    app:=host.App{assets=&assets}
    session:=editor.Session{app=&app}

    Case :: struct {what:string,char_id:base.Asset_Id,want_count:int,want_sub:string}
    for c in ([]Case{
        {"valid character passes",CHAR_OK_ID,0,""},
        {"missing clip flagged",CHAR_MISSING_CLIP_ID,1,"missing_clip"},
        {"mismatched skeleton flagged",CHAR_BAD_SKEL_ID,1,"no bone tracks matching skeleton"},
    }) {
        w:Audit_Test_World
        core.entities_init(&w.entities);defer core.entities_destroy(&w.entities)
        core.table_init(&w.animations,"Animation");defer core.table_destroy(&w.animations)
        e:=core.create(&w.entities)
        a:=anim.ANIMATION_DEFAULT
        a.asset=c.char_id
        core.add(&w.animations,e,a)
        core.table_settle(&w.animations,&w.entities)
        findings:=make([dynamic]editor.Audit_Finding,context.temp_allocator)
        character_bindings_audit(&session,core.world_ref(&w,&info),&findings,context.temp_allocator)
        testing.expectf(t,len(findings)==c.want_count,"%s: got %d findings want %d",c.what,len(findings),c.want_count)
        if c.want_count>0 && len(findings)>0 {
            testing.expect_value(t,findings[0].code,"animation.character_binding")
            testing.expect_value(t,findings[0].entity,e)
            testing.expectf(t,strings.contains(findings[0].message,c.want_sub),"%s: got %q want %q",c.what,findings[0].message,c.want_sub)
        }
    }
}

@(test)
rig_audit_keeps_unloaded_poses_and_resets_on_direct_and_inherited_bindings :: proc(t:^testing.T) {
    w:Preview_Test_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    rig,follower:=core.create(&w.entities),core.create(&w.entities)
    asset_id:=base.Asset_Id{1,2}
    core.add(&w.animations,rig,{asset=asset_id})
    test_world_settle(&w)
    resize(&w.playback.rows,core.entity_index(follower)+1)
    for e in ([2]core.Entity{rig,follower}) {
        state:=anim.Playing{entity=e,pose_ready=true,skeleton={3,4},bound=1}
        if e==follower {state.leader=rig}
        state.parents=make([]i32,2)
        state.parents[0]=-1
        if !testing.expect(t,anim.playing_pose_resize(&state,2)) {return}
        for &bone in anim.playing_pose(&state,.Local) {bone=mm.TRANSFORM_IDENTITY}
        append(&w.playback.states,state)
        w.playback.rows[core.entity_index(e)]=i32(len(w.playback.states))
    }
    session:editor.Session
    poses:=make([dynamic]editor.Rig_Pose,context.temp_allocator)
    previous:[2]u64
    for tick in 0..<4 {
        // The authored source can fail indefinitely, then bind or reload the same asset.
        if tick==2 {w.playback.states[0].asset=asset_id}
        if tick==3 {w.playback.states[0].bound+=1}
        clear(&poses)
        rig_poses(&session,test_world_ref(&w),&poses,context.temp_allocator)
        if !testing.expect_value(t,len(poses),2) {return}
        for pose,i in poses {
            testing.expect_value(t,pose.entity,w.playback.states[i].entity)
            if tick>0 {testing.expectf(t,(pose.source!=previous[i])==(tick>=2),
                "tick %d, rig %v: source %v -> %v",tick,pose.entity,previous[i],pose.source)}
            previous[i]=pose.source
        }
    }
}
