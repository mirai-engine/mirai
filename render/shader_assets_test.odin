package mirai_render

import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:rhi"

// The stages the executable embeds, with their code decoded into the temporary allocator.
@(private="file")
embedded :: proc(t:^testing.T) -> (codes:[Shader_Id]rhi.Shader_Code,programs:[len(PROGRAM_SHADERS)]rhi.Shader_Code) {
    _,problem:=embedded_shaders_decode(&codes,&programs,context.temp_allocator)
    testing.expect_value(t,problem,"")
    return
}

// A multiply overlay only filters the base. Overflow glass adds its light
// with zero alpha in the same pipeline as the forward blends.
@(test)
forward_blends_share_stages_across_draws :: proc(t:^testing.T) {
    r:=new(Renderer)
    defer free(r)
    list:Pipeline_List
    pipelines_list(r,&list)
    multiply:=0
    for item in list.items[:list.count] {
        if item.id==.Overlay_Multiply {
            multiply+=1
            testing.expect(t,item.rays==.Any && item.shaders[1]==.Overlay_Multiply_Frag)
            testing.expect(t,item.desc.blend[0]==.Multiply)
        }
        if item.id==.Translucent || item.id==.Translucent_Cost {
            testing.expect(t,item.desc.blend[0]==.Premultiplied && item.desc.blend[1]==.Additive)
        }
    }
    testing.expect_value(t,multiply,1)
    glass,n:=row_stages({alpha_mode=u32(asset.Alpha_Mode.Blend),transmission=1})
    testing.expect(t,n==3 && glass[2]==.Translucent)
}

// Both halves use the same indirect ray dispatch and invalidate the probe history.
@(test)
probe_stages_share_the_ray_dispatch :: proc(t:^testing.T) {
    codes,_:=embedded(t)
    for id in ([]Shader_Id{
        .Ddgi_Trace_Comp,.Ddgi_Trace_Hw_Comp,.Ddgi_Light_Comp,.Ddgi_Light_Hw_Comp,
    }) {
        testing.expect(t,gi_shader(id))
        if ODIN_OS==.Darwin && (id==.Ddgi_Trace_Comp || id==.Ddgi_Light_Comp) {continue}
        code:=codes[id]
        testing.expect(t,code.threadgroup==[3]u32{32,1,1})
        bound:=false
        for b in code.bindings {bound||=b.slot==SLOT_PASS5 && b.kind==.Storage_Buffer_RW}
        testing.expectf(t,bound,"%v must bind the selected rays",id)
    }
}

// A library built before the streams changed names the version of its shaders and the one read.
@(test)
embedded_shaders_of_another_stream_version_name_both :: proc(t:^testing.T) {
    count:=len(Shader_Id)+len(PROGRAM_SHADERS)
    packed:=make([]u8,4*(count+1)+16,context.temp_allocator)
    endian.unchecked_put_u32le(packed,u32(count))
    endian.unchecked_put_u32le(packed[4:],16)
    packed[4*(count+1)]=asset.STREAM_VERSION-1
    codes:[Shader_Id]rhi.Shader_Code
    programs:[len(PROGRAM_SHADERS)]rhi.Shader_Code
    bytes,problem:=packed_shaders_decode(packed,&codes,&programs,context.temp_allocator)
    testing.expect(t,bytes==nil)
    old:=fmt.tprintf("version %d ",asset.STREAM_VERSION-1)
    read:=fmt.tprintf("version %d:",asset.STREAM_VERSION)
    testing.expectf(t,strings.contains(problem,old) && strings.contains(problem,read) && strings.contains(problem,"stale"),"%s",problem)
}

@(test)
shader_assets_match_uses_contents_instead_of_generation_storage :: proc(t:^testing.T) {
    codes,_:=embedded(t)
    next:=codes[.Ui_Vert]
    next.name=strings.clone(next.name);defer delete(next.name)
    next.bindings=make([]rhi.Binding_Info,len(next.bindings));defer delete(next.bindings)
    copy(next.bindings,codes[.Ui_Vert].bindings)
    when ODIN_OS==.Darwin {
        next.msl=strings.clone(next.msl);defer delete(next.msl)
        next.msl_entry=strings.clone(next.msl_entry);defer delete(next.msl_entry)
    } else {
        next.spirv=make([]u8,len(next.spirv));defer delete(next.spirv)
        copy(next.spirv,codes[.Ui_Vert].spirv)
    }
    assets:=Shader_Assets{codes=codes,owned=true}
    assets.codes[.Ui_Vert]=next
    testing.expect(t,shader_assets_match_codes(&assets,&codes),"A freshly loaded generation with identical target code and reflection keeps the pipelines")
    testing.expect(t,codes[.Ui_Vert].name==SHADERS[.Ui_Vert].name && codes[.Ui_Vert].bindings[0]==SHADERS[.Ui_Vert].bindings[0],"Comparison preserves the active code storage")
}

@(test)
shader_assets_match_rejects_code_and_pipeline_contract_changes :: proc(t:^testing.T) {
    codes,_:=embedded(t)
    assets:=Shader_Assets{codes=codes}
    original:=codes[.Ui_Vert]
    next:=&assets.codes[.Ui_Vert]
    testing.expect(t,len(original.bindings)>0)
    if len(original.bindings)==0 {return}
    next.name="changed name"
    testing.expect(t,!shader_assets_match_codes(&assets,&codes),"Shader names participate in the pipeline contract")
    next^=original;next.stage=.Compute
    testing.expect(t,!shader_assets_match_codes(&assets,&codes),"A stage change requires new pipelines")
    next^=original;next.threadgroup[0]+=1
    testing.expect(t,!shader_assets_match_codes(&assets,&codes),"Dispatch dimensions require new pipelines")
    next^=original;next.bindings=nil
    testing.expect(t,!shader_assets_match_codes(&assets,&codes),"The binding count must match")
    next^=original
    bindings:=make([]rhi.Binding_Info,len(original.bindings));defer delete(bindings)
    copy(bindings,original.bindings);next.bindings=bindings
    bindings[0].slot+=1
    testing.expect(t,!shader_assets_match_codes(&assets,&codes),"A binding slot change requires new pipelines")
    bindings[0]=original.bindings[0];bindings[0].kind=.Sampler
    testing.expect(t,!shader_assets_match_codes(&assets,&codes),"A binding kind change requires new pipelines")
    bindings[0]=original.bindings[0];bindings[0].stages={.Compute}
    testing.expect(t,!shader_assets_match_codes(&assets,&codes),"Binding stage masks must match")
    next^=original
    when ODIN_OS==.Darwin {
        next.msl_entry="changed entry"
        testing.expect(t,!shader_assets_match_codes(&assets,&codes),"Metal entry points must match")
        next^=original;next.msl=original.msl[:len(original.msl)-1]
        testing.expect(t,!shader_assets_match_codes(&assets,&codes),"Metal source length must match")
        bytes:=make([]u8,len(original.msl));defer delete(bytes)
        copy(bytes,transmute([]u8)original.msl);bytes[0]~=1
        next.msl=string(bytes)
        testing.expect(t,!shader_assets_match_codes(&assets,&codes),"Equal-length Metal sources still compare every byte")
    } else {
        next.spirv=original.spirv[:len(original.spirv)-1]
        testing.expect(t,!shader_assets_match_codes(&assets,&codes),"SPIR-V size must match")
        bytes:=make([]u8,len(original.spirv));defer delete(bytes)
        copy(bytes,original.spirv);bytes[0]~=1
        next.spirv=bytes
        testing.expect(t,!shader_assets_match_codes(&assets,&codes),"Equal-length SPIR-V still compares every byte")
    }
}

@(private)
GENERATION :: #directory+"/../shaders/build"

// Every stage and program stage the executable embeds decodes to the code the
// generation wrote, with the same reflection.
@(test)
shader_generation_of_the_engine_is_the_one_embedded :: proc(t:^testing.T) {
    testing.expect(t,shader_generation_current(GENERATION),"shaders/build was generated from the sources this build embeds: run `mirai shaders`")
    assets,problem:=shader_assets_load(GENERATION)
    testing.expect_value(t,problem,"")
    if problem!="" {return}
    defer shader_assets_destroy(&assets)
    testing.expect(t,assets.owned)
    codes,programs:=embedded(t)
    same :: proc(t:^testing.T,code,embedded:rhi.Shader_Code) {
        testing.expect_value(t,code.name,embedded.name)
        testing.expect_value(t,code.stage,embedded.stage)
        testing.expect_value(t,code.threadgroup,embedded.threadgroup)
        testing.expect_value(t,len(code.bindings),len(embedded.bindings))
        for binding,i in embedded.bindings {
            if i<len(code.bindings) {testing.expectf(t,code.bindings[i]==binding,"%s binding %d: %v, embedded %v",code.name,i,code.bindings[i],binding)}
        }
        when ODIN_OS==.Darwin {
            // A stage of the rays traced by software has no Metal code, nor entry.
            testing.expectf(t,(len(code.msl)>0)==(embedded.msl_entry!="") && code.msl==embedded.msl && code.msl_entry==embedded.msl_entry,"%s: the Metal source on disk is the embedded one",code.name)
        } else {
            testing.expectf(t,len(code.spirv)>0 && string(code.spirv)==string(embedded.spirv),"%s: the SPIR-V on disk is the embedded one",code.name)
        }
    }
    for code,id in assets.codes {same(t,code,codes[id])}
    testing.expect_value(t,len(assets.programs),len(programs))
    for code,i in assets.programs {
        if i<len(programs) {same(t,code,programs[i])}
    }
}

@(private="file")
generation_copy :: proc(t:^testing.T,edit:proc(manifest:string)->string) -> string {
    folder,err:=os.make_directory_temp("","mirai-generation-*",context.temp_allocator)
    testing.expect(t,err==nil)
    entries,_:=os.read_all_directory_by_path(GENERATION,context.temp_allocator)
    for entry in entries {
        if os.is_directory(entry.fullpath) {continue}
        data,_:=os.read_entire_file(entry.fullpath,context.temp_allocator)
        if entry.name=="manifest.json" {data=transmute([]u8)edit(string(data))}
        testing.expect(t,os.write_entire_file(fmt.tprintf("%s/%s",folder,entry.name),data)==nil)
    }
    return folder
}

@(test)
shader_generation_that_binds_otherwise_is_not_loaded :: proc(t:^testing.T) {
    folder:=generation_copy(t,proc(manifest:string)->string {
        changed,_:=strings.replace_all(manifest,SHADERS_INTERFACE,"0000000000000000000000000000000000000000000000000000000000000000",context.temp_allocator)
        return changed
    })
    defer os.remove_all(folder)
    testing.expect(t,!shader_generation_current(folder))
    assets,problem:=shader_assets_load(folder)
    testing.expect(t,problem!="" && !assets.owned,"a generation of other sources is refused")
    testing.expect(t,!shader_generation_current(fmt.tprintf("%s/missing",folder)))
}

@(test)
shader_generation_with_a_broken_manifest_is_not_loaded :: proc(t:^testing.T) {
    Case :: struct {edit:proc(manifest:string)->string,expected:string}
    cases:=[]Case{
        {proc(manifest:string)->string {changed,_:=strings.replace(manifest,"\"id\": \"Blit_Frag\"","\"id\": \"No_Such_Shader\"",1,context.temp_allocator);return changed},"unknown shader"},
        {proc(manifest:string)->string {changed,_:=strings.replace(manifest,"\"id\": \"Composite_Comp\"","\"id\": \"Blit_Frag\"",1,context.temp_allocator);return changed},"duplicate shader id"},
        {proc(manifest:string)->string {changed,_:=strings.replace(manifest,"\"spv\": \"blit.frag.spv\"","\"spv\": \"missing.spv\"",1,context.temp_allocator);changed,_=strings.replace(changed,"\"msl\": \"blit.frag.metal\"","\"msl\": \"missing.metal\"",1,context.temp_allocator);return changed},"cannot read"},
        {proc(manifest:string)->string {changed,_:=strings.replace(manifest,"\"kind\": \"Uniform_Buffer\"","\"kind\": \"Push_Constant\"",1,context.temp_allocator);return changed},"invalid binding kind"},
        {proc(manifest:string)->string {changed,_:=strings.replace(manifest,"\"slot\": 1,","\"slot\": 77,",1,context.temp_allocator);return changed},"invalid binding slot"},
        {proc(manifest:string)->string {return "{not json"},"invalid shader manifest"},
    }
    for c in cases {
        folder:=generation_copy(t,c.edit)
        assets,problem:=shader_assets_load(folder)
        testing.expectf(t,strings.contains(problem,c.expected) && !assets.owned,"%s: %s",c.expected,problem)
        os.remove_all(folder)
    }
}

// The id of a program is its place in the catalog: a program added before it
// moves it, and a stage made for it goes under the id it has in the next
// catalog, never staying under one another program has now.
@(test)
a_program_keeps_its_stages_under_the_id_it_has_in_the_next_catalog :: proc(t:^testing.T) {
    current:=[]Program{{id=1,name="Dirt",domain=.Surface},{id=2,name="Grass",domain=.Surface}}
    next:=[]Program{{id=1,name="Added",domain=.Surface},{id=2,name="Dirt",domain=.Surface},{id=3,name="Grass",domain=.Surface}}
    moved:=program_ids_moved(current,next,context.temp_allocator)
    testing.expect_value(t,program_id_moved(moved,1),2)
    testing.expect_value(t,program_id_moved(moved,2),3)
    testing.expect_value(t,program_id_moved(moved,9),0)
    old:=rhi.Shader_Code{name="surface_points__Grass.comp",stage=.Compute}
    codes:=[]rhi.Shader_Code{{name="surface_points__Grass.comp",stage=.Compute}}
    r:=new(Renderer)
    defer free(r)
    table:=&r.points.stages
    table.pipelines[2],table.codes[2],table.asked[2]=rhi.Pipeline(7),&old,true
    program_computes_publish(r,table,codes,moved)
    testing.expect_value(t,table.pipelines[3],rhi.Pipeline(7))
    testing.expect(t,table.codes[3]==&codes[0] && table.asked[3],"the stage of Grass is under its new id with the code of the next generation")
    testing.expect(t,table.pipelines[2]==0 && table.codes[2]==nil && !table.asked[2],"the id Dirt has now keeps nothing of Grass")
}
