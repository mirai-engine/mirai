package asset

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:project"
import anim "mirai:std/anim"
import "mirai:std/base"

// Builds a minimal test .character asset using the same table/field schema as
// plugins/animation/runtime without importing the animation plugin.
@(private="file")
Test_Character_Spec :: struct {
    id:base.Asset_Id,
    default_anim:base.Asset_Id,
    clips:[]struct {clip:string,animation:base.Asset_Id,blend:string},
    libraries:[]base.Asset_Id,
    chooser:[]struct {clip:string,library:base.Asset_Id},
    layers:[]struct {clip,reference_clip:string,animation:base.Asset_Id},
    actions:[]struct {clip:string,animation:base.Asset_Id},
    space_samples:[]struct {clip:string,animation:base.Asset_Id},
}

@(private="file")
write_test_character :: proc(path:string,types:^Types,spec:Test_Character_Spec) -> Error {
    Info_Row :: struct {animation:base.Asset_Id}
    Clip_Row :: struct {clip:[64]u8 `mirai:"text"`,animation:base.Asset_Id,blend:[2][64]u8 `mirai:"text"`}
    Lib_Row :: struct {animation:base.Asset_Id}
    Chooser_Row :: struct {library:base.Asset_Id,clip:[64]u8 `mirai:"text"`}
    Layer_Row :: struct {clip:[64]u8 `mirai:"text"`,animation:base.Asset_Id,reference_clip:[64]u8 `mirai:"text"`}
    Action_Row :: struct {clip:[64]u8 `mirai:"text"`,animation:base.Asset_Id}
    Sample_Row :: struct {clip:[64]u8 `mirai:"text"`,animation:base.Asset_Id}

    doc:Document
    document_init(&doc,VERIFY_CHARACTER_KIND,spec.id,context.temp_allocator)
    defer document_destroy(&doc)
    doc.kind_version=16

    info:=Info_Row{animation=spec.default_anim}
    document_put_row(&doc,types,"info",&info) or_return

    clip_rows:=make([]Clip_Row,len(spec.clips),context.temp_allocator)
    for c,i in spec.clips {
        base.text_set(clip_rows[i].clip[:],c.clip)
        clip_rows[i].animation=c.animation
        if c.blend!="" {base.text_set(clip_rows[i].blend[0][:],c.blend)}
    }
    document_put(&doc,types,"clips",clip_rows) or_return

    lib_rows:=make([]Lib_Row,len(spec.libraries),context.temp_allocator)
    for l,i in spec.libraries {lib_rows[i]={animation=l}}
    document_put(&doc,types,"libraries",lib_rows) or_return

    if len(spec.chooser)>0 {
        chooser_rows:=make([]Chooser_Row,len(spec.chooser),context.temp_allocator)
        for c,i in spec.chooser {
            chooser_rows[i].library=c.library
            base.text_set(chooser_rows[i].clip[:],c.clip)
        }
        document_put(&doc,types,"chooser",chooser_rows) or_return
    }

    layer_rows:=make([]Layer_Row,len(spec.layers),context.temp_allocator)
    for l,i in spec.layers {
        base.text_set(layer_rows[i].clip[:],l.clip)
        layer_rows[i].animation=l.animation
        base.text_set(layer_rows[i].reference_clip[:],l.reference_clip)
    }
    document_put(&doc,types,"layers",layer_rows) or_return

    action_rows:=make([]Action_Row,len(spec.actions),context.temp_allocator)
    for a,i in spec.actions {
        base.text_set(action_rows[i].clip[:],a.clip)
        action_rows[i].animation=a.animation
    }
    document_put(&doc,types,"actions",action_rows) or_return

    sample_rows:=make([]Sample_Row,len(spec.space_samples),context.temp_allocator)
    for s,i in spec.space_samples {
        base.text_set(sample_rows[i].clip[:],s.clip)
        sample_rows[i].animation=s.animation
    }
    document_put(&doc,types,"space_samples",sample_rows) or_return

    return document_save(&doc,path)
}

@(private="file")
write_test_skeleton :: proc(path:string,types:^Types,id:base.Asset_Id,bone_paths:[]string) -> Error {
    bones:=make([]Skeleton_Bone,len(bone_paths),context.temp_allocator)
    for bp,i in bone_paths {
        bones[i]={parent=i32(i-1),rotation=1,scale={1,1,1},target=base.name_hash(bp)}
        name:=bp
        if slash:=strings.last_index_byte(bp,'/');slash>=0 {name=bp[slash+1:]}
        base.text_set(bones[i].name[:],name)
        base.text_set(bones[i].path[:],bp)
    }
    doc:Document
    skeleton_document(&doc,types,Skeleton_Desc{id=id,bones=bones},context.temp_allocator) or_return
    defer document_destroy(&doc)
    return document_save(&doc,path)
}

@(private="file")
write_test_anim :: proc(path:string,types:^Types,id:base.Asset_Id,clips:[]Animation_Clip_Desc) -> Error {
    doc:Document
    animation_document(&doc,types,Animation_Desc{id=id,clips=clips},context.temp_allocator) or_return
    defer document_destroy(&doc)
    return document_save(&doc,path)
}

@(test)
character_and_animation_offline_binding_verification :: proc(t:^testing.T) {
    root:=base.test_folder(t,"verify-character")
    if root=="" {return}
    m:=project.manifest_default("VerifyTest")
    testing.expect_value(t,project.manifest_write(project.path(root,project.PROJECT_FILE,allocator=context.temp_allocator),&m).code,project.Error_Code.None)
    assets_dir:=project.folder_path(root,.Assets,context.temp_allocator)
    testing.expect(t,os.make_directory_all(assets_dir)==nil)

    types:Types
    types_init(&types)
    defer types_destroy(&types)

    SKEL_ID :: base.Asset_Id{0x101,0x201}
    OTHER_SKEL_ID :: base.Asset_Id{0x102,0x202}
    ANIM_GOOD_ID :: base.Asset_Id{0x301,0x401}
    ANIM_ALT_ID :: base.Asset_Id{0x302,0x402}
    ANIM_MISMATCH_ID :: base.Asset_Id{0x303,0x403}
    ANIM_MISSING_ID :: base.Asset_Id{0x399,0x499}

    testing.expect_value(t,write_test_skeleton(fmt.tprintf("%s/hero.skeleton",assets_dir),&types,SKEL_ID,{"Armature","Armature/Hips","Armature/Hips/Spine"}),Error.None)
    testing.expect_value(t,write_test_skeleton(fmt.tprintf("%s/other.skeleton",assets_dir),&types,OTHER_SKEL_ID,{"Root","Root/Pelvis"}),Error.None)

    move_keys:=[]anim.Keyframe{{time=0,value={0,0,0,0}},{time=1,value={0,1,0,0}}}
    morph_keys:=[]anim.Keyframe{{time=0,value={0,0,0,0}},{time=1,value={1,0,0,0}}}
    good_clips:=[]Animation_Clip_Desc{
        {name="idle",skeleton=SKEL_ID,tracks={{target="Armature/Hips",property=.Position,keys=move_keys}}},
        {name="walk",skeleton=SKEL_ID,tracks={{target="Armature/Hips/Spine",property=.Position,keys=move_keys}}},
        {name="wave",skeleton=SKEL_ID,tracks={{target="Armature/Hips/Spine",property=.Position,keys=move_keys}}},
        {name="aim_up",skeleton=SKEL_ID,tracks={{target="Armature/Hips/Spine",property=.Position,keys=move_keys}}},
        {name="blink",skeleton=SKEL_ID,tracks={{target="Head/@morph/Blink",property=.Float,keys=morph_keys}}},
        // A reference pose as an import leaves it: no bone moves, so no track.
        {name="rest",skeleton=SKEL_ID},
    }
    testing.expect_value(t,write_test_anim(fmt.tprintf("%s/hero.anim",assets_dir),&types,ANIM_GOOD_ID,good_clips),Error.None)

    alt_clips:=[]Animation_Clip_Desc{
        {name="idle",skeleton=SKEL_ID,tracks={{target="Armature/Hips",property=.Position,keys=move_keys}}},
        {name="walk",skeleton=SKEL_ID,tracks={{target="Armature/Hips",property=.Position,keys=move_keys}}},
    }
    testing.expect_value(t,write_test_anim(fmt.tprintf("%s/alt.anim",assets_dir),&types,ANIM_ALT_ID,alt_clips),Error.None)

    mismatch_clips:=[]Animation_Clip_Desc{
        {name="bad_walk",skeleton=SKEL_ID,tracks={{target="WrongRig/Pelvis",property=.Position,keys=move_keys}}},
    }
    mismatch_anim_path:=fmt.tprintf("%s/mismatch.anim",assets_dir)
    testing.expect_value(t,write_test_anim(mismatch_anim_path,&types,ANIM_MISMATCH_ID,mismatch_clips),Error.None)

    Case :: struct {
        name:string,
        spec:Test_Character_Spec,
        want_error:string, // empty means must pass
    }
    cases:=[]Case{
        {
            name="valid character across all tables",
            spec={
                id={0x501,1},default_anim=ANIM_GOOD_ID,
                clips={{clip="idle"},{clip="walk",blend="idle"}},
                libraries={ANIM_ALT_ID},
                chooser={{clip="walk"}},
                layers={{clip="wave",reference_clip="idle"}},
                actions={{clip="wave"}},
                space_samples={{clip="aim_up"},{clip="blink"},{clip="rest"}},
            },
            want_error="",
        },
        {
            name="clipless modifier-only character",
            spec={id={0x502,1}},
            want_error="",
        },
        {
            name="missing locomotion clip",
            spec={id={0x503,1},default_anim=ANIM_GOOD_ID,clips={{clip="sprint_missing"}}},
            want_error="sprint_missing",
        },
        {
            name="missing blend clip",
            spec={id={0x504,1},default_anim=ANIM_GOOD_ID,clips={{clip="walk",blend="missing_blend"}}},
            want_error="missing_blend",
        },
        {
            name="missing action clip",
            spec={id={0x505,1},default_anim=ANIM_GOOD_ID,actions={{clip="missing_action"}}},
            want_error="missing_action",
        },
        {
            name="missing aim/additive space sample clip",
            spec={id={0x506,1},default_anim=ANIM_GOOD_ID,space_samples={{clip="missing_aim"}}},
            want_error="missing_aim",
        },
        {
            name="missing layer reference_clip",
            spec={id={0x507,1},default_anim=ANIM_GOOD_ID,layers={{clip="wave",reference_clip="missing_ref"}}},
            want_error="missing_ref",
        },
        {
            name="missing chooser clip",
            spec={id={0x508,1},default_anim=ANIM_GOOD_ID,chooser={{clip="missing_chooser"}}},
            want_error="missing_chooser",
        },
        {
            name="missing clip in alternate library",
            spec={id={0x509,1},default_anim=ANIM_GOOD_ID,clips={{clip="wave"}},libraries={ANIM_ALT_ID}},
            want_error="does not exist in alt.anim",
        },
        {
            name="missing .anim library in registry",
            spec={id={0x50a,1},default_anim=ANIM_MISSING_ID,clips={{clip="idle"}}},
            want_error="missing .anim library",
        },
        {
            name="mismatched skeleton bone tracks",
            spec={id={0x50b,1},default_anim=ANIM_MISMATCH_ID,clips={{clip="bad_walk"}}},
            want_error="no bone tracks matching skeleton",
        },
    }

    reg:Registry
    testing.expect(t,registry_init(&reg,assets_dir,""))
    defer registry_destroy(&reg)
    testing.expect_value(t,registry_scan(&reg),Error.None)
    revision:=reg.revision
    for c,i in cases {
        char_path:=fmt.tprintf("%s/case_%d.character",assets_dir,i)
        testing.expect_value(t,write_test_character(char_path,&types,c.spec),Error.None)
        file:Asset
        testing.expect_value(t,asset_load(&file,char_path),Error.None)
        reason:=verify(&file,&types,char_path)
        testing.expect_value(t,verify(&file,&types,"",registry=&reg),reason)
        asset_close(&file)
        if c.want_error=="" {
            testing.expectf(t,reason=="","%s: unexpected verify error %q",c.name,reason)
        } else {
            testing.expectf(t,strings.contains(reason,c.want_error),"%s: got %q, want substring %q",c.name,reason,c.want_error)
        }
    }

    // Explicit target skeleton mismatch via verify_character_bindings directly.
    good_char_path:=fmt.tprintf("%s/case_0.character",assets_dir)
    good_file:Asset
    testing.expect_value(t,asset_load(&good_file,good_char_path),Error.None)
    defer asset_close(&good_file)
    testing.expect_value(t,verify_character_bindings(&good_file,&types,&reg,SKEL_ID),"")
    wrong_skel_reason:=verify_character_bindings(&good_file,&types,&reg,OTHER_SKEL_ID)
    testing.expectf(t,strings.contains(wrong_skel_reason,"no bone tracks matching skeleton"),"wrong target skeleton: got %q",wrong_skel_reason)

    // A library with a clip of no tracks verifies: that clip binds its skeleton at rest.
    good_anim_path:=fmt.tprintf("%s/hero.anim",assets_dir)
    good_anim:Asset
    testing.expect_value(t,asset_load(&good_anim,good_anim_path),Error.None)
    defer asset_close(&good_anim)
    testing.expect_value(t,verify(&good_anim,&types,good_anim_path),"")
    testing.expect_value(t,verify(&good_anim,&types,"",registry=&reg),"")

    // Direct .anim offline verify catches mismatched skeleton too.
    bad_anim:Asset
    testing.expect_value(t,asset_load(&bad_anim,mismatch_anim_path),Error.None)
    defer asset_close(&bad_anim)
    testing.expect_value(t,verify(&bad_anim,&types,""),"")
    bad_anim_reason:=verify(&bad_anim,&types,mismatch_anim_path)
    testing.expect_value(t,verify(&bad_anim,&types,"",registry=&reg),bad_anim_reason)
    testing.expect_value(t,reg.revision,revision)
    testing.expectf(t,strings.contains(bad_anim_reason,"no bone tracks matching skeleton"),"bad .anim: got %q",bad_anim_reason)
}
