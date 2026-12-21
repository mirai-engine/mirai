package main

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import stbi "vendor:stb/image"
import "mirai:asset"
import "mirai:cook/workspace"
import "mirai:editor/api"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"

// mirai asset ls of a folder inside the assets of a project lists only its files and finds
// their dependencies anywhere in those assets; one that is nowhere is still missing.
@(test)
asset_ls_of_a_subfolder_finds_dependencies_elsewhere_in_the_project :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    project:=base.test_folder(t,"asset-ls")
    if project=="" {return}
    assets:=fmt.tprintf("%s/assets",project)
    os.make_directory_all(fmt.tprintf("%s/sub",assets))
    os.make_directory_all(fmt.tprintf("%s/other",assets))
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    pixels:[16]u8
    texture:=base.Asset_Id{1,1}
    testing.expect_value(t,asset.texture_save(fmt.tprintf("%s/other/b.tex",assets),&types,{id=texture,width=2,height=2,format=.RGBA8,mips={pixels[:]}}),asset.Error.None)
    material:=asset.MATERIAL_DEFAULTS
    material.maps.base_color.texture=texture
    testing.expect_value(t,asset.material_save(fmt.tprintf("%s/sub/a.mat",assets),&types,{id={2,2},info=material}),asset.Error.None)
    testing.expect_value(t,asset_ls("",{fmt.tprintf("%s/sub",assets)}),0)
    testing.expect_value(t,asset_ls("",{assets}),0)

    material.maps.base_color.texture={9,9}
    testing.expect_value(t,asset.material_save(fmt.tprintf("%s/sub/lost.mat",assets),&types,{id={3,3},info=material}),asset.Error.None)
    sub:=fmt.tprintf("%s/sub",assets)
    testing.expect_value(t,asset_ls("",{sub}),1)
    testing.expect_value(t,asset_ls("",{sub,"--json"}),1)
    r:asset.Registry
    asset.registry_init(&r,assets)
    defer asset.registry_destroy(&r)
    testing.expect_value(t,asset.registry_scan(&r),asset.Error.None)
    data,encoded:=json.marshal(asset_listing(&r,"sub"))
    if !testing.expect_value(t,encoded,nil) {return}
    listed:Asset_Listing
    if !testing.expect_value(t,json.unmarshal(data,&listed),nil) {return}
    if testing.expect_value(t,len(listed.assets),2) && testing.expect_value(t,len(listed.missing),1) {
        testing.expect_value(t,listed.assets[0].path,"sub/a.mat")
        testing.expect_value(t,listed.assets[0].dependency_count,u32(1))
        testing.expect_value(t,listed.missing[0].path,"sub/lost.mat")
        testing.expect_value(t,listed.missing[0].id,"00000000000000090000000000000009")
    }
    testing.expect_value(t,asset_rm("",{fmt.tprintf("%s/other/b.tex",assets)}),1)
    testing.expect_value(t,asset_rm("",{fmt.tprintf("%s/sub/a.mat",assets)}),0)
    testing.expect_value(t,asset_rm("",{fmt.tprintf("%s/other/b.tex",assets)}),0)
    testing.expect_value(t,asset_ls("",{fmt.tprintf("%s/other",assets)}),0)
}

@(test)
asset_rm_a_row_updates_later_references_and_refuses_a_live_reference :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"asset-rm")
    if folder=="" {return}
    file:=fmt.tprintf("%s/test.native",folder)
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    doc:asset.Document
    asset.document_init(&doc,asset.fourcc("TST"),{1,2})
    defer asset.document_destroy(&doc)
    ids:=[3]u64{11,22,33}
    table,_:=asset.document_put(&doc,&types,"items",ids[:])
    doc.tables[table].key=0
    refs:=[1]u32{2}
    ref,_:=asset.document_put(&doc,&types,"refs",refs[:])
    doc.tables[ref].columns[0].ref=table
    if !testing.expect_value(t,asset.document_save(&doc,file),asset.Error.None) {return}
    if !testing.expect_value(t,asset_rm("",{file,"items[@b]"}),0) {return}
    before,_:=os.read_entire_file(file,context.temp_allocator)
    testing.expect_value(t,asset_rm("",{file,"items[@21]"}),1)
    testing.expect_value(t,asset_rm("",{file,"items[0].bad"}),1)
    after,_:=os.read_entire_file(file,context.temp_allocator)
    testing.expect(t,string(before)==string(after))
    changed:asset.Document
    if !testing.expect_value(t,asset.document_load(&changed,file),asset.Error.None) {return}
    defer asset.document_destroy(&changed)
    shifted,error:=asset.document_locate(&changed,"refs[0]")
    testing.expect_value(t,error,asset.Locate_Error.None)
    testing.expect_value(t,shifted.bytes[0],u8(1))
    kept,found:=asset.document_locate(&changed,"items[@21]")
    testing.expect_value(t,found,asset.Locate_Error.None)
    testing.expect_value(t,kept.row,1)
}

@(private="file")
test_triangle_geometry :: proc(t:^testing.T) -> (g:asset.Mesh_Geometry) {
    vertices:=[3]asset.Vertex{
        {position={0,0,0},color=0xffffffff},
        {position={1,0,0},color=0xffffffff},
        {position={0,1,0},color=0xffffffff},
    }
    indices:=[3]u32{0,1,2}
    testing.expect(t,asset.mesh_chains_make({vertices=vertices[:]},indices[:],false,&g,context.temp_allocator))
    return
}

@(test)
asset_audit_reports_kinds_unused_budget_duplicates_and_truncation :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    proj:=base.test_folder(t,"asset-audit")
    if proj=="" {return}
    assets:=fmt.tprintf("%s/assets",proj)
    for sub in ([]string{"textures","materials","meshes","scenes"}) {
        os.make_directory_all(fmt.tprintf("%s/%s",assets,sub))
    }
    testing.expect_value(t,os.write_entire_file(project.path(proj,project.PROJECT_FILE,allocator=context.temp_allocator),`{"name":"AuditTest","plugins":[]}`),nil)

    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)

    // Two duplicate 4x4 RGBA8 textures with different IDs and paths; one referenced, one orphan.
    dup_pixels:[4*4*4]u8
    for &b,i in dup_pixels {b=u8((i*13+7)%256)}
    dup_a_id:=base.Asset_Id{10,1}
    dup_b_id:=base.Asset_Id{10,2}
    dup_a_path:=fmt.tprintf("%s/textures/dup_a.tex",assets)
    dup_b_path:=fmt.tprintf("%s/textures/dup_b.tex",assets)
    testing.expect_value(t,asset.texture_save(dup_a_path,&types,{id=dup_a_id,width=4,height=4,format=.RGBA8,mips={dup_pixels[:]}}),asset.Error.None)
    testing.expect_value(t,asset.texture_save(dup_b_path,&types,{id=dup_b_id,width=4,height=4,format=.RGBA8,mips={dup_pixels[:]}}),asset.Error.None)

    // Uncompressed 256x256 RGBA8 sRGB texture (>128px budget issue), unreferenced.
    big_pixels:=make([]u8,256*256*4,context.temp_allocator)
    for &b,i in big_pixels {b=u8(i&0xff)}
    big_path:=fmt.tprintf("%s/textures/big_uncompressed.tex",assets)
    testing.expect_value(t,asset.texture_save(big_path,&types,{id={10,3},width=256,height=256,format=.RGBA8,flags={.Srgb},mips={big_pixels}}),asset.Error.None)

    // Large 512x512 BC1 texture with only 1 mip (non-streamable >=512px), referenced.
    bc1_large:=make([]u8,asset.texture_level_size(.BC1,512,512),context.temp_allocator)
    for &b,i in bc1_large {b=u8((i*3)&0xff)}
    large_id:=base.Asset_Id{10,4}
    large_path:=fmt.tprintf("%s/textures/large_non_streamable.tex",assets)
    testing.expect_value(t,asset.texture_save(large_path,&types,{id=large_id,width=512,height=512,format=.BC1,mips={bc1_large}}),asset.Error.None)

    // Material referencing dup_a and large_non_streamable.
    mat_id:=base.Asset_Id{20,1}
    mat_info:=asset.MATERIAL_DEFAULTS
    mat_info.maps.base_color.texture=dup_a_id
    mat_info.maps.normal.texture=large_id
    testing.expect_value(t,asset.material_save(fmt.tprintf("%s/materials/used.mat",assets),&types,{id=mat_id,info=mat_info}),asset.Error.None)

    // Referenced mesh and unreferenced orphan mesh.
    mesh_used_id:=base.Asset_Id{30,1}
    mesh_orphan_id:=base.Asset_Id{30,2}
    slot:=[1]asset.Material_Slot{{id=1,material=mat_id}}
    geom:=test_triangle_geometry(t)
    testing.expect_value(t,asset.mesh_save(fmt.tprintf("%s/meshes/used.mesh",assets),&types,{id=mesh_used_id,geometry=geom,slots=slot[:]}),asset.Error.None)
    orphan_mesh_path:=fmt.tprintf("%s/meshes/orphan.mesh",assets)
    testing.expect_value(t,asset.mesh_save(orphan_mesh_path,&types,{id=mesh_orphan_id,geometry=geom}),asset.Error.None)

    // Root scene referencing used.mesh (0 dependents of its own, excluded as root kind).
    scene_doc:asset.Document
    asset.document_init(&scene_doc,asset.KIND_SCENE,{40,1})
    defer asset.document_destroy(&scene_doc)
    refs:=[1]base.Asset_Id{mesh_used_id}
    _,put_err:=asset.document_put(&scene_doc,&types,"refs",refs[:])
    testing.expect_value(t,put_err,asset.Error.None)
    testing.expect_value(t,asset.document_save(&scene_doc,fmt.tprintf("%s/scenes/main.scene",assets)),asset.Error.None)

    // CLI entry points work on both project root and assets folder, text and JSON.
    testing.expect_value(t,asset_audit("",{proj,"--top","2"}),0)
    testing.expect_value(t,asset_audit("",{proj,"--json","--top","2"}),0)
    testing.expect_value(t,asset_audit("",{assets}),0)

    // Hostile CLI arguments.
    bad_cases:=[?]struct{args:[]string,want:int}{
        {{},2},
        {{proj,"--top"},2},
        {{proj,"--top","-1"},2},
        {{proj,"--top","abc"},2},
        {{proj,"--unknown"},2},
        {{proj,"extra"},2},
        {{fmt.tprintf("%s/does-not-exist",proj)},1},
    }
    for c in bad_cases {
        testing.expect_value(t,asset_audit("",c.args),c.want)
    }

    // Build and inspect exact audit structure + JSON round-trip.
    r:asset.Registry
    asset.registry_init(&r,assets)
    defer asset.registry_destroy(&r)
    testing.expect_value(t,asset.registry_scan(&r),asset.Error.None)

    report:=asset_audit_build(&r,"",10)
    encoded,marshal_err:=json.marshal(report,{pretty=true})
    if !testing.expect_value(t,marshal_err,nil) {return}
    decoded:Asset_Audit
    if !testing.expect_value(t,json.unmarshal(encoded,&decoded),nil) {return}

    testing.expect_value(t,decoded.total_files,8)
    testing.expect_value(t,len(decoded.by_kind),4)
    for i in 1..<len(decoded.by_kind) {
        testing.expect(t,decoded.by_kind[i-1].bytes>=decoded.by_kind[i].bytes,"by_kind sorted descending by bytes")
    }
    kind_counts:=make(map[string]int)
    for k in decoded.by_kind {kind_counts[k.kind]=k.count}
    testing.expect_value(t,kind_counts["texture"],4)
    testing.expect_value(t,kind_counts["mesh"],2)
    testing.expect_value(t,kind_counts["material"],1)
    testing.expect_value(t,kind_counts["scene"],1)

    // Exact unreferenced non-root assets: dup_b.tex, big_uncompressed.tex, orphan.mesh; main.scene excluded as root.
    size_of_file :: proc(path:string) -> i64 {
        info,err:=os.stat(path,context.temp_allocator)
        return err==nil?info.size:0
    }
    dup_a_size:=size_of_file(dup_a_path)
    dup_b_size:=size_of_file(dup_b_path)
    big_size:=size_of_file(big_path)
    orphan_mesh_size:=size_of_file(orphan_mesh_path)

    testing.expect_value(t,decoded.unreferenced.count,3)
    testing.expect_value(t,decoded.unreferenced.bytes,dup_b_size+big_size+orphan_mesh_size)
    testing.expect_value(t,decoded.unreferenced_roots_count,1)

    // Texture budget checks.
    testing.expect_value(t,decoded.uncompressed_textures.count,1)
    if testing.expect_value(t,len(decoded.uncompressed_textures.items),1) {
        item:=decoded.uncompressed_textures.items[0]
        testing.expect_value(t,item.path,"textures/big_uncompressed.tex")
        if tex,ok:=item.texture.?;testing.expect(t,ok) {
            testing.expect_value(t,tex.width,u32(256))
            testing.expect_value(t,tex.height,u32(256))
            testing.expect_value(t,tex.format,"RGBA8_sRGB")
        }
    }
    testing.expect_value(t,decoded.non_streamable_textures.count,1)
    if testing.expect_value(t,len(decoded.non_streamable_textures.items),1) {
        item:=decoded.non_streamable_textures.items[0]
        testing.expect_value(t,item.path,"textures/large_non_streamable.tex")
        if tex,ok:=item.texture.?;testing.expect(t,ok) {
            testing.expect_value(t,tex.streamable,false)
            testing.expect_value(t,tex.mips,u32(1))
        }
    }

    // Duplicate texture payloads.
    testing.expect_value(t,decoded.duplicate_textures.groups,1)
    testing.expect_value(t,decoded.duplicate_textures.redundant_files,1)
    expected_wasted:=dup_a_size+dup_b_size-min(dup_a_size,dup_b_size)
    testing.expect_value(t,decoded.duplicate_textures.wasted_bytes,expected_wasted)
    if testing.expect_value(t,len(decoded.duplicate_textures.items),1) {
        group:=decoded.duplicate_textures.items[0]
        testing.expect_value(t,group.count,2)
        testing.expect_value(t,group.wasted_bytes,expected_wasted)
        testing.expect_value(t,group.width,u32(4))
        testing.expect_value(t,group.height,u32(4))
        testing.expect_value(t,group.format,"RGBA8")
        if testing.expect_value(t,len(group.paths),2) {
            testing.expect_value(t,group.paths[0],"textures/dup_a.tex")
            testing.expect_value(t,group.paths[1],"textures/dup_b.tex")
        }
    }

    // Text formatting includes key sections and paths.
    w:serial.Writer
    serial.writer_init(&w)
    asset_audit_format(report,10,&w)
    text:=string(serial.writer_bytes(&w))
    for needle in ([]string{"By kind:","Largest assets","Unreferenced non-root assets:","Texture budget:","Duplicate texture payloads:","textures/big_uncompressed.tex","textures/dup_a.tex","textures/dup_b.tex"}) {
        testing.expectf(t,strings.contains(text,needle),"audit text output should contain %q",needle)
    }

    // --top truncation preserves total counts while capping item lists.
    top_cases:=[?]struct{top,want_largest,want_unreferenced,want_dups:int}{
        {1,1,1,1},
        {2,2,2,1},
        {0,0,0,0},
    }
    for c in top_cases {
        capped:=asset_audit_build(&r,"",c.top)
        testing.expect_value(t,capped.total_files,8)
        testing.expect_value(t,len(capped.largest),c.want_largest)
        testing.expect_value(t,capped.unreferenced.count,3)
        testing.expect_value(t,len(capped.unreferenced.items),c.want_unreferenced)
        testing.expect_value(t,capped.duplicate_textures.groups,1)
        testing.expect_value(t,len(capped.duplicate_textures.items),c.want_dups)
        if c.top>=1 {
            testing.expect_value(t,capped.largest[0].path,report.largest[0].path)
        }
    }
}

@(test)
asset_export_decodes_rgba8_bc1_bc7_and_rejects_hostile_inputs :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    folder:=base.test_folder(t,"asset-export")
    if folder=="" {return}
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)

    // 1. RGBA8 4x2 with 2 mips: mip 0 has partial alpha; mip 1 is 2x1 solid green.
    rgba_m0:[4*2*4]u8
    // Pixel (1,0) = red semi-opaque, pixel (2,1) = blue opaque, others transparent.
    rgba_m0[(0*4+1)*4+0],rgba_m0[(0*4+1)*4+1],rgba_m0[(0*4+1)*4+2],rgba_m0[(0*4+1)*4+3]=200,30,40,128
    rgba_m0[(1*4+2)*4+0],rgba_m0[(1*4+2)*4+1],rgba_m0[(1*4+2)*4+2],rgba_m0[(1*4+2)*4+3]=10,20,250,255
    rgba_m1:=[2*1*4]u8{15,220,35,255, 45,180,65,255}
    rgba_tex:=fmt.tprintf("%s/rgba8.tex",folder)
    testing.expect_value(t,asset.texture_save(rgba_tex,&types,{id={50,1},width=4,height=2,format=.RGBA8,flags={.Srgb},mips={rgba_m0[:],rgba_m1[:]}}),asset.Error.None)

    // 2. Multi-layer RGBA8 2x2 (2 layers with distinct colors).
    layered_m0:[2*2*4*2]u8
    for i in 0..<4 {
        layered_m0[i*4+0],layered_m0[i*4+1],layered_m0[i*4+2],layered_m0[i*4+3]=11,22,33,255
        layered_m0[(4+i)*4+0],layered_m0[(4+i)*4+1],layered_m0[(4+i)*4+2],layered_m0[(4+i)*4+3]=44,55,66,255
    }
    layered_tex:=fmt.tprintf("%s/layered.tex",folder)
    testing.expect_value(t,asset.texture_save(layered_tex,&types,{id={50,2},width=2,height=2,layers=2,format=.RGBA8,mips={layered_m0[:]}}),asset.Error.None)

    // 3. BC1 8x4 with 2 mips: mip 0 is [red block, blue block]; mip 1 (4x2) is [blue block].
    bc1_m0:=[16]u8{0x00,0xf8,0x00,0xf8,0,0,0,0, 0x1f,0x00,0x1f,0x00,0,0,0,0}
    bc1_m1:=[8]u8{0x1f,0x00,0x1f,0x00,0,0,0,0}
    bc1_tex:=fmt.tprintf("%s/bc1.tex",folder)
    testing.expect_value(t,asset.texture_save(bc1_tex,&types,{id={50,3},width=8,height=4,format=.BC1,mips={bc1_m0[:],bc1_m1[:]}}),asset.Error.None)

    // 4. BC7 4x4 mode-6 solid block decoding to {255, 1, 1, 255}.
    bc7_m0:=[16]u8{192,255,31,0,0,0,254,255,1,0,0,0,0,0,0,0}
    bc7_tex:=fmt.tprintf("%s/bc7.tex",folder)
    testing.expect_value(t,asset.texture_save(bc7_tex,&types,{id={50,4},width=4,height=4,format=.BC7,mips={bc7_m0[:]}}),asset.Error.None)

    // 5. Unsupported 16-bit float texture (RGBA16F) and non-texture (.mat) for hostile tests.
    hdr_m0:[4*4*8]u8
    hdr_tex:=fmt.tprintf("%s/hdr.tex",folder)
    testing.expect_value(t,asset.texture_save(hdr_tex,&types,{id={50,5},width=4,height=4,format=.RGBA16F,mips={hdr_m0[:]}}),asset.Error.None)
    mat_file:=fmt.tprintf("%s/not_a_tex.mat",folder)
    testing.expect_value(t,asset.material_save(mat_file,&types,{id={50,6},info=asset.MATERIAL_DEFAULTS}),asset.Error.None)

    Export_Case :: struct {
        name:string,
        args:[]string,
        out:string,
        want_w,want_h:int,
        sample_x,sample_y:int,
        want_rgba:[4]u8,
    }
    cases:=[?]Export_Case{
        {
            name="rgba8 mip 0 into nested folder",
            args={rgba_tex,fmt.tprintf("%s/nested/dir/rgba8_m0.png",folder)},
            out=fmt.tprintf("%s/nested/dir/rgba8_m0.png",folder),
            want_w=4,want_h=2,sample_x=1,sample_y=0,want_rgba={200,30,40,128},
        },
        {
            name="rgba8 mip 1",
            args={rgba_tex,fmt.tprintf("%s/rgba8_m1.png",folder),"--mip","1"},
            out=fmt.tprintf("%s/rgba8_m1.png",folder),
            want_w=2,want_h=1,sample_x=1,sample_y=0,want_rgba={45,180,65,255},
        },
        {
            name="layered rgba8 layer 1",
            args={layered_tex,fmt.tprintf("%s/layer1.png",folder),"--layer","1"},
            out=fmt.tprintf("%s/layer1.png",folder),
            want_w=2,want_h=2,sample_x=0,sample_y=1,want_rgba={44,55,66,255},
        },
        {
            name="bc1 mip 0 right block",
            args={bc1_tex,fmt.tprintf("%s/bc1_m0.png",folder)},
            out=fmt.tprintf("%s/bc1_m0.png",folder),
            want_w=8,want_h=4,sample_x=5,sample_y=2,want_rgba={0,0,255,255},
        },
        {
            name="bc1 mip 1",
            args={bc1_tex,fmt.tprintf("%s/bc1_m1.png",folder),"--mip","1"},
            out=fmt.tprintf("%s/bc1_m1.png",folder),
            want_w=4,want_h=2,sample_x=2,sample_y=1,want_rgba={0,0,255,255},
        },
        {
            name="bc7 mip 0",
            args={bc7_tex,fmt.tprintf("%s/bc7_m0.png",folder)},
            out=fmt.tprintf("%s/bc7_m0.png",folder),
            want_w=4,want_h=4,sample_x=3,sample_y=3,want_rgba={255,1,1,255},
        },
    }
    for entry in cases {
        if !testing.expectf(t,asset_export("",entry.args)==0,"%s: export should succeed",entry.name) {continue}
        png_bytes,read_err:=os.read_entire_file(entry.out,context.temp_allocator)
        if !testing.expectf(t,read_err==nil && len(png_bytes)>0,"%s: output PNG should exist",entry.name) {continue}
        w,h:c.int
        pixels:=stbi.load_from_memory(raw_data(png_bytes),c.int(len(png_bytes)),&w,&h,nil,4)
        if !testing.expectf(t,pixels!=nil,"%s: stbi should decode exported PNG",entry.name) {continue}
        defer stbi.image_free(pixels)
        testing.expect_value(t,int(w),entry.want_w)
        testing.expect_value(t,int(h),entry.want_h)
        raw:=slice.from_ptr(pixels,int(w)*int(h)*4)
        at:=(entry.sample_y*int(w)+entry.sample_x)*4
        got:=[4]u8{raw[at],raw[at+1],raw[at+2],raw[at+3]}
        testing.expectf(t,got==entry.want_rgba,"%s: pixel (%d,%d) got %v, want %v",entry.name,entry.sample_x,entry.sample_y,got,entry.want_rgba)
    }

    // Alpha summary helper covers opaque, transparent and partial alpha bbox.
    transparent:[4*2*4]u8
    testing.expect_value(t,texture_alpha_summary(rgba_m1[:],2,1),"opaque")
    testing.expect_value(t,texture_alpha_summary(transparent[:],4,2),"transparent")
    testing.expect_value(t,texture_alpha_summary(rgba_m0[:],4,2),"alpha bbox 1..2 0..1")

    // Hostile inputs must fail with clear non-zero exit codes and without writing bogus PNGs.
    bad_out:=fmt.tprintf("%s/should_not_exist.png",folder)
    hostile:=[?]struct{name:string,args:[]string,want:int}{
        {"missing file",{fmt.tprintf("%s/missing.tex",folder),bad_out},1},
        {"non-texture asset",{mat_file,bad_out},1},
        {"unsupported rgba16f",{hdr_tex,bad_out},1},
        {"out-of-range mip",{rgba_tex,bad_out,"--mip","2"},1},
        {"out-of-range layer",{rgba_tex,bad_out,"--layer","1"},1},
        {"negative mip",{rgba_tex,bad_out,"--mip","-1"},2},
        {"negative layer",{rgba_tex,bad_out,"--layer","-1"},2},
        {"non-int mip",{rgba_tex,bad_out,"--mip","abc"},2},
        {"missing mip value",{rgba_tex,bad_out,"--mip"},2},
        {"missing layer value",{rgba_tex,bad_out,"--layer"},2},
        {"unknown flag",{rgba_tex,bad_out,"--bad"},2},
        {"missing out",{rgba_tex},2},
    }
    for entry in hostile {
        testing.expectf(t,asset_export("",entry.args)==entry.want,"%s: expected exit %d",entry.name,entry.want)
    }
    testing.expect(t,!os.exists(bad_out),"hostile export calls must not create output PNG")
}

@(test)
asset_writes_respect_project_ownership :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=base.test_folder(t,"asset-writer")
    if root=="" {return}
    os.make_directory_all(project.path(root,"assets","nested"))
    testing.expect_value(t,os.write_entire_file(project.path(root,project.PROJECT_FILE),"{}"),nil)
    file:=project.path(root,"assets","nested","a.mat")
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    if !testing.expect_value(t,asset.material_save(file,&types,{id={1,1},info=asset.MATERIAL_DEFAULTS}),asset.Error.None) {return}
    before,_:=os.read_entire_file(file,context.allocator)
    unpacked:=project.path(root,"unpacked")
    packed:=project.path(root,"assets","b.mat")
    if !testing.expect_value(t,asset_unpack("",{file,unpacked}),0) {return}
    guard,taken:=asset_writer("set",file)
    if !testing.expect(t,taken) {return}
    duplicate,second,_,_:=workspace.lock_take(workspace.writer_path(root),"other writer")
    testing.expect(t,!second)
    workspace.lock_release(&duplicate)
    workspace.lock_release(&guard)
    port:=project.path(root,".mirai",api.PORT_FILE)
    for editor in ([]bool{false,true}) {
        lock:workspace.Lock
        if editor {
            data,_:=serial.text_encode(api.Port_File{project=root,pid=os.get_pid(),port=8000},.Line,context.allocator)
            testing.expect_value(t,os.write_entire_file(port,data),nil)
        } else {
            taken:bool
            lock,taken,_,_=workspace.lock_take(workspace.writer_path(root),"other writer")
            if !testing.expect(t,taken) {return}
        }
        testing.expect_value(t,asset_set("",{file,"material.alpha_mode=Blend"}),1)
        testing.expect_value(t,asset_rm("",{file}),1)
        testing.expect_value(t,asset_pack("",{unpacked,packed}),1)
        testing.expect(t,!os.exists(packed))
        testing.expect_value(t,asset_repack("",{file}),1)
        after,err:=os.read_entire_file(file,context.allocator)
        testing.expect(t,err==nil && string(before)==string(after))
        if editor {os.remove(port)} else {workspace.lock_release(&lock)}
    }
    testing.expect_value(t,asset_pack("",{unpacked,packed}),0)
    other:=base.test_folder(t,"asset-writer-other")
    if other=="" {return}
    testing.expect_value(t,os.write_entire_file(project.path(other,project.PROJECT_FILE),"{}"),nil)
    another:=project.path(other,"other.mat")
    testing.expect_value(t,asset_pack("",{unpacked,another}),0)
    {
        lock,held,_,_:=workspace.lock_take(workspace.writer_path(other),"other writer")
        if !testing.expect(t,held) {return}
        defer workspace.lock_release(&lock)
        testing.expect_value(t,asset_repack("",{file,another}),1)
        untouched,err:=os.read_entire_file(file,context.allocator)
        testing.expect(t,err==nil && string(before)==string(untouched))
    }
    testing.expect_value(t,asset_repack("",{file,another,packed}),0)
    testing.expect_value(t,asset_set("",{file,"material.alpha_mode=Blend"}),0)
    testing.expect_value(t,asset_rm("",{file}),0)
}

@(test)
asset_audit_counts_a_diamond_once_and_finds_shortest_chains :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    folder:=base.test_folder(t,"audit-graph")
    if folder=="" {return}
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    files:=[]struct{path:string,kind:asset.Fourcc,refs:[]base.Asset_Id}{
        {"a.scene",asset.KIND_SCENE,{{1,3},{1,4}}},
        {"b.ui",asset.KIND_UI,{{1,5}}},
        {"left.mat",asset.KIND_MATERIAL,{{1,4},{1,5}}},
        {"right.mat",asset.KIND_MATERIAL,{{1,5}}},
        {"leaf.tex",asset.KIND_TEXTURE,nil},
    }
    sizes:[5]i64
    for file,i in files {
        doc:asset.Document
        asset.document_init(&doc,file.kind,{1,u64(i+1)})
        defer asset.document_destroy(&doc)
        if len(file.refs)>0 {
            _,err:=asset.document_put(&doc,&types,"refs",file.refs)
            testing.expect_value(t,err,asset.Error.None)
        }
        path:=project.path(folder,file.path)
        testing.expect_value(t,asset.document_save(&doc,path),asset.Error.None)
        data,_:=os.read_entire_file(path,context.allocator)
        sizes[i]=i64(len(data))
    }
    r:asset.Registry
    asset.registry_init(&r,folder)
    defer asset.registry_destroy(&r)
    if !testing.expect_value(t,asset.registry_scan(&r),asset.Error.None) {return}
    rows:=audit_roots(&r,"",2)
    if !testing.expect_value(t,len(rows),2) {return}
    a:=sizes[0]+sizes[2]+sizes[3]
    testing.expect_value(t,rows[0],Audit_Root{"a.scene",a+sizes[4],a,sizes[4],4})
    testing.expect_value(t,rows[1],Audit_Root{"b.ui",sizes[1]+sizes[4],sizes[1],sizes[4],2})
    testing.expect_value(t,audit_roots(&r,"",1)[0],rows[0])
    at,found:=r.by_id[{1,5}]
    if !testing.expect(t,found) {return}
    chains:=audit_why(&r,"",at,2)
    if !testing.expect_value(t,len(chains),2) {return}
    testing.expect(t,slice.equal(chains[0],[]string{"b.ui","leaf.tex"}))
    testing.expect(t,slice.equal(chains[1],[]string{"a.scene","left.mat","leaf.tex"}))
    testing.expect_value(t,asset_audit("",{folder,"--why","00000000000000010000000000000005","--top","1","--json"}),0)
    testing.expect_value(t,asset_audit("",{folder,"--roots","--json"}),0)
    testing.expect_value(t,asset_audit("",{folder,"--why","leaf.tex","--roots"}),2)
}
