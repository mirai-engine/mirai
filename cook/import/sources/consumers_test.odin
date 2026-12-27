package sources

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:asset"
import anim "mirai:std/anim"
import importer "mirai:cook/import"
import "mirai:cook/textures"
import "mirai:std/base"

// A layer of an effect as its asset stores it: the fields an import reads, among others.
@(private="file")
Layer :: struct {
    rate:f32,
    material:base.Asset_Id,
    flipbook:[2]u32,
    flipbook_motion:base.Asset_Id,
}

@(private="file")
effect_save :: proc(t:^testing.T,types:^asset.Types,path:string,id:base.Asset_Id,layers:[]Layer) {
    doc:asset.Document
    asset.document_init(&doc,asset.fourcc("PART"),id)
    defer asset.document_destroy(&doc)
    _,error:=asset.document_put(&doc,types,"particle",layers)
    testing.expect_value(t,error,asset.Error.None)
    testing.expect_value(t,asset.document_save(&doc,path),asset.Error.None)
}

@(private="file")
Shown :: struct {
    kind:asset.Material_Map_Kind,
    mode:asset.Alpha_Mode,
    cutoff,opacity:f32,
    flipbook:[2]u32, // of an effect of the material
}

// What an import leaves unsaid of an image comes from the materials and the
// effects that show it, then from its name; what it says wins over them.
@(test)
an_image_is_built_as_what_shows_it_reads_it :: proc(t:^testing.T) {
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    Case :: struct {
        name:string,        // of the image, 64x32
        shown:[]Shown,
        motion:[2]u32,      // of an effect whose motion it is
        settings:importer.Import_Settings,
        flags:asset.Texture_Flags,
        coverage:f32,
        mips:int,
        warned:string,
    }
    for c,i in ([]Case{
        {name="plain",flags={.Srgb},mips=7},
        {name="plain",shown={{kind=.Normal}},flags={.Normal_Map},mips=7},
        {name="plain",shown={{kind=.Metallic_Roughness}},mips=7},
        {name="wall_normal",shown={{kind=.Base_Color}},flags={.Srgb},mips=7},
        {name="plain",shown={{kind=.Normal}},settings={image=.Color},flags={.Srgb},mips=7},
        {name="plain",shown={{kind=.Normal},{kind=.Base_Color}},flags={.Srgb},mips=7,warned="several things"},
        // A map that reads its alpha alone says nothing of its color.
        {name="plain",shown={{kind=.Mask,mode=.Mask,cutoff=0.5,opacity=1}},flags={.Srgb},coverage=0.5,mips=7},
        {name="leaf_normal",shown={{kind=.Mask,mode=.Mask,cutoff=0.5,opacity=1}},coverage=0.5,mips=7},
        {name="plain",shown={{kind=.Base_Color,mode=.Mask,cutoff=0.25,opacity=0.5}},flags={.Srgb},coverage=0.5,mips=7},
        {name="plain",shown={{kind=.Base_Color,mode=.Mask,cutoff=0.25,opacity=1},{kind=.Base_Color,mode=.Mask,cutoff=0.75,opacity=1}},flags={.Srgb},coverage=0.75,mips=7,warned="several cutoffs"},
        {name="plain",shown={{kind=.Base_Color,mode=.Mask,cutoff=0.25,opacity=1}},settings={alpha_coverage=f32(0)},flags={.Srgb},mips=7},
        {name="plain",shown={{kind=.Base_Color,mode=.Blend,cutoff=0.5,opacity=1}},flags={.Srgb},mips=7},
        // 8x4 frames of 8x8 texels: two levels.
        {name="plain",shown={{kind=.Base_Color,flipbook={8,4}}},flags={.Srgb},mips=2},
        {name="plain",shown={{kind=.Base_Color,flipbook={8,4}}},settings={cells=[2]int{}},flags={.Srgb},mips=7},
        {name="plain",shown={{kind=.Base_Color,flipbook={8,4}}},settings={cells=[2]int{4,2}},flags={.Srgb},mips=3},
        {name="plain",shown={{kind=.Base_Color,flipbook={3,1}}},flags={.Srgb},mips=7,warned="3x1 frames"},
        {name="plain",shown={{kind=.Base_Color,flipbook={8,4}},{kind=.Base_Color,flipbook={4,2}}},flags={.Srgb},mips=7,warned="several grids"},
        {name="plain",motion={4,2},flags={.Vectors},mips=3},
    }) {
        root,assets:=test_project(t,fmt.tprintf("consumers-%d",i))
        if assets=="" {return}
        path:=fmt.tprintf("%s/%s.png",assets,c.name)
        _=os.write_entire_file(path,png_bytes(64,32,{120,130,140},true))
        settings:=c.settings
        settings.textures=.Uncompressed
        first,first_error:=import_test(t,path,{root=root,settings=settings})
        if !testing.expectf(t,first_error.code==.None,"%s",first_error.message) {continue}
        defer importer.report_destroy(&first)
        id:=first.assets[0].id
        for shown,m in c.shown {
            info:=asset.MATERIAL_DEFAULTS
            info.alpha_mode=shown.mode
            if shown.mode!=.Opaque {info.alpha_cutoff,info.opacity=shown.cutoff,shown.opacity}
            asset.material_maps(&info.maps)[shown.kind].texture=id
            material:=base.Asset_Id{10,u64(m+1)}
            testing.expect_value(t,asset.material_save(fmt.tprintf("%s/m%d.mat",assets,m),&types,{id=material,info=info}),asset.Error.None)
            effect_save(t,&types,fmt.tprintf("%s/e%d.particle",assets,m),{20,u64(m+1)},{{rate=1,flipbook={1,1}},{material=material,flipbook=shown.flipbook}})
        }
        if c.motion!={} {effect_save(t,&types,fmt.tprintf("%s/motion.particle",assets),{30,1},{{flipbook=c.motion,flipbook_motion=id}})}
        again,error:=import_test(t,path,{root=root,settings=settings})
        if !testing.expectf(t,error.code==.None,"case %d: %s",i,error.message) {continue}
        defer importer.report_destroy(&again)
        a,loaded:=read_asset(t,again.assets[0],&types)
        if !loaded {continue}
        defer asset.asset_close(&a)
        view,view_error:=asset.texture_view(&a,&types)
        if !testing.expect_value(t,view_error,asset.Error.None) {continue}
        testing.expectf(t,again.assets[0].id==id && view.info.flags==c.flags && view.info.alpha_coverage==c.coverage && len(view.mips)==c.mips,
            "case %d: %v, coverage %v, %d mips: %s",i,view.info.flags,view.info.alpha_coverage,len(view.mips),again.assets[0].detail)
        testing.expectf(t,len(again.warnings)==(c.warned==""?0:1) && (c.warned=="" || strings.contains(again.warnings[0],c.warned)),"case %d warns: %v",i,again.warnings)
        kept,kept_error:=import_test(t,path,{root=root,settings=settings})
        testing.expectf(t,kept_error.code==.None && len(kept.assets)==1 && kept.assets[0].kept,"case %d: nothing changed, and the texture is kept",i)
        importer.report_destroy(&kept)
    }
}

@(test)
an_atlas_whose_cells_do_not_fit_its_image_is_refused :: proc(t:^testing.T) {
    _,assets:=test_project(t,"cells-refused")
    if assets=="" {return}
    path:=fmt.tprintf("%s/sheet.png",assets)
    _=os.write_entire_file(path,png_bytes(64,32,{120,130,140}))
    _,error:=import_test(t,path,{textures=.Uncompressed,cells=[2]int{3,1}})
    testing.expectf(t,error.code==.Malformed && strings.contains(error.message,"3x1 cells"),"%s",error.message)
}

// An image of heights in more than 8 bits keeps them, unless its encoding is said.
@(test)
heights_keep_the_precision_of_their_image :: proc(t:^testing.T) {
    heights:[32*32]f32
    for &h,i in heights {h=f32(i)/len(heights)}
    wide,_:=textures.heightmap_encode(heights[:],32,32,context.temp_allocator)
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    _,assets:=test_project(t,"heights")
    if assets=="" {return}
    for name in ([]string{"cliff_height","cliff_disp","Displacement"}) {
        path:=fmt.tprintf("%s/%s.png",assets,name)
        _=os.write_entire_file(path,wide)
        report,error:=import_test(t,path)
        if !testing.expectf(t,error.code==.None,"%s",error.message) {continue}
        defer importer.report_destroy(&report)
        a,loaded:=read_asset(t,report.assets[0],&types)
        if !loaded {continue}
        defer asset.asset_close(&a)
        view,_:=asset.texture_view(&a,&types)
        testing.expectf(t,view.info.format==.RGBA16 && .Srgb not_in view.info.flags,"%s: %v",name,view.info.format)
    }
}

// The clips of a file with nothing to draw go on the one skeleton of the
// project that has its bones at its rest pose; not on one of several, nor on
// one with another rest, nor where the import says.
@(test)
clips_alone_find_the_one_skeleton_they_fit :: proc(t:^testing.T) {
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    Fit :: enum {Same,Bent,Larger}
    for c,i in ([]struct{fits:[]Fit,given:Maybe(base.Asset_Id),found:Maybe(base.Asset_Id),warned:bool}{
        {{},nil,base.Asset_Id{},false},
        {{.Same},nil,base.Asset_Id{40,1},false},
        {{.Bent,.Same},nil,base.Asset_Id{40,2},false},
        {{.Bent,.Larger},nil,base.Asset_Id{},false},
        {{.Same,.Same},nil,base.Asset_Id{},true},
        {{.Same},base.Asset_Id{},base.Asset_Id{},false},
        {{.Same,.Same},base.Asset_Id{40,2},base.Asset_Id{40,2},false},
    }) {
        root,assets:=test_project(t,fmt.tprintf("skeleton-found-%d",i))
        if assets=="" {return}
        model,ok:=import_ok(t,FIXTURES+"skeletal-analytic.glb")
        if !ok {return}
        defer importer.model_destroy(&model)
        bones:=model.skeletons[0].bones
        for fit,s in c.fits {
            made:=make([dynamic]asset.Skeleton_Bone,context.temp_allocator)
            append(&made,..bones)
            switch fit {
            case .Same:
            case .Bent: made[len(made)-1].translation+={0,0.1,0}
            case .Larger:
                for at in 0..<len(bones)*2 {
                    bone:=bones[0]
                    path:=fmt.tprintf("Other %d",at)
                    bone.path,bone.name={},{}
                    base.text_set(bone.path[:],path);base.text_set(bone.name[:],path)
                    bone.target,bone.parent=base.name_hash(path),-1
                    append(&made,bone)
                }
            }
            testing.expect_value(t,asset.skeleton_save(fmt.tprintf("%s/s%d.skeleton",assets,s),&types,{id={40,u64(s+1)},bones=made[:]}),asset.Error.None)
        }
        keys:=[2]anim.Keyframe{{value={0,0,0,1}},{time=1,value={0,0,.38,.92}}}
        tracks:=[1]asset.Animation_Track_Desc{{target=base.text_get(bones[len(bones)-1].path[:]),property=.Rotation,keys=keys[:]}}
        clips:=[1]asset.Animation_Clip_Desc{{name="bend",tracks=tracks[:]}}
        kept_meshes,kept_clips,kept_warnings:=model.meshes,model.animations,model.warnings
        defer model.meshes,model.animations,model.warnings=kept_meshes,kept_clips,kept_warnings
        model.meshes,model.animations=nil,clips[:]
        options:=test_options(t,fmt.tprintf("%s/bend.glb",assets),{root=root,skeleton=c.given})
        registry:asset.Registry
        defer asset.registry_destroy(&registry)
        before:=len(model.warnings)
        importer.skeleton_resolve(&model,&options,&registry)
        testing.expectf(t,options.skeleton==c.found,"case %d: %v",i,options.skeleton)
        testing.expectf(t,(len(model.warnings)>before)==c.warned,"case %d: %v",i,model.warnings)
        // Of a file imported before, the clips stay on the skeleton they were put on.
        if !c.warned {continue}
        options.settings.skeleton=base.Asset_Id{40,2}
        report,error:=write_into(t,&model,root,options)
        if !testing.expectf(t,error.code==.None,"%s",error.message) {continue}
        importer.report_destroy(&report)
        later:=test_options(t,model.source,{root=root})
        scanned:asset.Registry
        defer asset.registry_destroy(&scanned)
        importer.skeleton_resolve(&model,&later,&scanned)
        testing.expectf(t,later.skeleton==base.Asset_Id{40,2},"again: %v",later.skeleton)
    }
}
