package mirai_render

import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:reflect"
import "core:slice"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:render/abi"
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
        if item.id==.Translucent || item.id==.Translucent_Cost || item.id==.Translucent_Lit {
            testing.expect(t,item.desc.blend[0]==.Premultiplied && item.desc.blend[1]==.Additive)
        }
    }
    testing.expect_value(t,multiply,1)
    glass,n:=row_stages({alpha_mode=u32(asset.Alpha_Mode.Blend),transmission=1})
    testing.expect(t,n==5 && glass[0]==.Layer && glass[4]==.Translucent_Lit)
    lit,m:=row_stages({alpha_mode=u32(asset.Alpha_Mode.Blend)})
    testing.expect(t,m==1 && lit[0]==.Translucent_Lit)
    unlit,u:=row_stages({alpha_mode=u32(asset.Alpha_Mode.Blend),layers=transmute(u32)asset.Material_Layers{.Unlit}})
    testing.expect(t,u==1 && unlit[0]==.Translucent)
    additive,a:=row_stages({alpha_mode=u32(asset.Alpha_Mode.Additive)})
    testing.expect(t,a==1 && additive[0]==.Translucent)
    _,count:=row_stages({})
    testing.expect(t,count==0,"opaque rows request their compute program")
}

// The stages that count the cost of a frame are those of the frame with their
// constant cost, made on request: a generation compiles no stage of its own
// for them but cost_pixels.comp, and the pipelines of every frame leave it off.
@(test)
the_stages_that_count_are_those_of_the_frame_with_their_constant_cost :: proc(t:^testing.T) {
    r:=new(Renderer)
    defer free(r)
    list:Pipeline_List
    pipelines_list(r,&list)
    Case :: struct {counts,plain:Pipeline_Id,cost:int}
    for c in ([]Case{
        {.Cull_Cost,.Cull,CULL_COMP_COST},
        {.Raster_Vertices_Cost,.Raster_Vertices,RASTER_VERTICES_COMP_COST},
        {.Raster_Vertices_Shadow_Cost,.Raster_Vertices_Shadow,RASTER_VERTICES_COMP_COST},
        {.Shadow_Clusters_Cost,.Shadow_Clusters,SHADOW_CLUSTERS_COMP_COST},
        {.Translucent_Cost,.Translucent,TRANSLUCENT_FRAG_COST},
    }) {
        counted,plain:=0,0
        for item in list.items[:list.count] {
            constants:=item.fixed+item.constants+item.desc.fragment_constants
            if item.id==c.plain {
                plain+=1
                testing.expectf(t,c.cost not_in constants,"%v counts nothing: %v",c.plain,constants)
            }
            if item.id!=c.counts {continue}
            counted+=1
            testing.expectf(t,c.cost in constants && !item.required,"%v counts with the constant cost, on request: %v",c.counts,constants)
            for other in list.items[:list.count] {
                if other.id==c.plain && other.rays==item.rays && other.constants=={} {testing.expectf(t,other.shaders==item.shaders,"%v is the stage of %v: %v, not %v",c.counts,c.plain,item.shaders,other.shaders)}
            }
        }
        testing.expectf(t,counted>0 && plain>0,"%v and %v are listed",c.counts,c.plain)
    }
    for name in reflect.enum_field_names(Shader_Id) {
        testing.expectf(t,!strings.contains(name,"Cost") || name=="Cost_Pixels_Comp","%s: a stage compiled to count",name)
    }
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
        {proc(manifest:string)->string {changed,_:=strings.replace(manifest,"\"id\": \"Vis_Shade_Comp\"","\"id\": \"Blit_Frag\"",1,context.temp_allocator);return changed},"duplicate shader id"},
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

// A shipped game carries the code of its stages packed (abi.SHADER_PACK) in
// place of a file each: it loads as the files do, and a pack of other stages
// or one that does not decode is refused.
@(test)
a_generation_with_its_code_packed_loads_as_its_files :: proc(t:^testing.T) {
    files,problem:=shader_assets_load(GENERATION)
    if !testing.expect_value(t,problem,"") {return}
    defer shader_assets_destroy(&files)
    folder:=generation_copy(t,proc(manifest:string)->string {return manifest})
    defer os.remove_all(folder)
    manifest,read:=shader_manifest_read(folder)
    if !testing.expect(t,read) {return}
    count:=len(manifest.shaders)+len(manifest.program_stages)+len(manifest.extensions)
    head:=make([dynamic]u8,4*(count+1),context.temp_allocator)
    endian.unchecked_put_u32le(head[:],u32(count))
    codes:=make([dynamic]u8,context.temp_allocator)
    at:=0
    for group in ([3][]abi.Shader_Entry{manifest.shaders,manifest.program_stages,manifest.extensions}) do for entry in group {
        at+=1
        name:=entry.msl if rhi.SHADER_FORMAT==.Msl else entry.spv
        if name=="" {continue}
        path:=fmt.tprintf("%s/%s",folder,name)
        code,error:=os.read_entire_file(path,context.temp_allocator)
        if !testing.expect(t,error==nil,name) {return}
        os.remove(path)
        endian.unchecked_put_u32le(head[4*at:],u32(len(code)))
        append(&codes,..code)
    }
    packed:=make([]u8,asset.pack_bound(len(codes)),context.temp_allocator)
    encoder:asset.Stream_Encoder
    testing.expect(t,asset.stream_encoder_init(&encoder,context.temp_allocator)==.None)
    written,pack_error:=asset.pack(&encoder,.Fast,.Compressed,codes[:],packed)
    asset.stream_encoder_destroy(&encoder)
    if !testing.expect_value(t,pack_error,asset.Error.None) {return}
    pack_path:=fmt.tprintf("%s/%s",folder,abi.SHADER_PACK)
    whole:=make([dynamic]u8,context.temp_allocator)
    append(&whole,..head[:]);append(&whole,..packed[:written])
    testing.expect(t,os.write_entire_file(pack_path,whole[:])==nil)
    assets,loaded:=shader_assets_load(folder)
    if testing.expect_value(t,loaded,"") {
        defer shader_assets_destroy(&assets)
        for code,id in assets.codes {testing.expectf(t,string(rhi.shader_code_bytes(code))==string(rhi.shader_code_bytes(files.codes[id])),"%v: the packed code is that of its file",id)}
        testing.expect_value(t,len(assets.programs),len(files.programs))
        for code,i in assets.programs {
            if i<len(files.programs) {testing.expectf(t,string(rhi.shader_code_bytes(code))==string(rhi.shader_code_bytes(files.programs[i])),"%s: the packed code is that of its file",code.name)}
        }
    }
    Case :: struct {name:string,edit:proc(whole:[]u8)->[]u8,expected:string}
    cases:=[]Case{
        {"another count",proc(whole:[]u8)->[]u8 {endian.unchecked_put_u32le(whole,endian.unchecked_get_u32le(whole)+1);return whole},"other stages"},
        {"cut",proc(whole:[]u8)->[]u8 {return whole[:len(whole)-8]},"does not decode"},
        {"no stream",proc(whole:[]u8)->[]u8 {return whole[:4]},"other stages"},
    }
    for c in cases {
        broken:=slice.clone(whole[:],context.temp_allocator)
        testing.expect(t,os.write_entire_file(pack_path,c.edit(broken))==nil)
        refused,error:=shader_assets_load(folder)
        testing.expectf(t,strings.contains(error,c.expected) && !refused.owned,"%s: %s",c.name,error)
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

// A generation of a project that failed in part says what it does without, by
// name, and a pass that asks for a stage the shaders lack names it, once, until
// they are loaded again; a pipeline asked for ahead of the frames does not.
@(test)
shaders_in_use_say_what_they_do_without :: proc(t:^testing.T) {
    folder:=generation_copy(t,proc(manifest:string)->string {
        whole:=strings.trim_space(manifest)
        return fmt.tprintf("%s,\"failed\":[{{\"name\":\"fog.comp\",\"problem\":\"fog.comp.slang(3): error\"}},{{\"name\":\"Glow\",\"problem\":\"Glow: error\",\"kept\":true}}]}}",whole[:len(whole)-1])
    })
    defer os.remove_all(folder)
    assets,problem:=shader_assets_load(folder)
    if !testing.expect_value(t,problem,"") {return}
    testing.expect_value(t,assets.failed,"fog.comp, Glow (its last code)")
    shader_assets_destroy(&assets)
    r:=new(Renderer)
    defer free(r)
    Case :: struct {name:string,early:bool,missing:string}
    cases:=[]Case{
        {"fog.comp",true,""},
        {"fog.comp",false,"fog.comp"},
        {"fog.comp",false,"fog.comp"},
        {"sparks.frag",false,"fog.comp, sparks.frag"},
    }
    for c in cases {
        stage_missing(r,c.name,c.early)
        _,missing:=renderer_shaders_missing(r)
        testing.expectf(t,missing==c.missing,"%v: %q",c,missing)
    }
    stage_pipelines_destroy(r)
    _,missing:=renderer_shaders_missing(r)
    testing.expect_value(t,missing,"")
}

// A generation for development that left stages without code names their
// kinds: a call that needs one asks for it, once recorded for the editor,
// and no pipeline is made from a stage without code meanwhile.
@(test)
shaders_in_use_say_what_they_left_without_code :: proc(t:^testing.T) {
    folder:=generation_copy(t,proc(manifest:string)->string {
        whole:=strings.trim_space(manifest)
        return fmt.tprintf("%s,\"deferred\":[\"software_rays\"]}}",whole[:len(whole)-1])
    })
    defer os.remove_all(folder)
    assets,problem:=shader_assets_load(folder)
    if !testing.expect_value(t,problem,"") {return}
    testing.expect_value(t,assets.deferred,abi.Deferred_Stages{.Software_Rays})
    r:=new(Renderer)
    defer free(r)
    r.shader_assets=assets
    r.shader_codes=assets.codes
    defer shader_assets_destroy(&r.shader_assets)
    testing.expect_value(t,renderer_stages_wanted(r),abi.Deferred_Stages{})
    testing.expect_value(t,renderer_stages_lack(r,{}),abi.Deferred_Stages{})
    testing.expect_value(t,renderer_stages_wanted(r),abi.Deferred_Stages{})
    testing.expect_value(t,renderer_stages_lack(r,{.Software_Rays}),abi.Deferred_Stages{.Software_Rays})
    testing.expect_value(t,renderer_stages_wanted(r),abi.Deferred_Stages{.Software_Rays})
    testing.expect(t,pipeline_coded({},{shader=&r.shader_codes[.Cost_Pixels_Comp]}),"a stage with code makes its pipeline")
    r.shader_codes[.Cost_Pixels_Comp]={name="cost_pixels.comp"}
    testing.expect(t,!pipeline_coded({},{shader=&r.shader_codes[.Cost_Pixels_Comp]}),"a stage without code makes none")
    owner:rhi.Pipeline
    testing.expect(t,pipeline_make(r,&owner,compute={shader=&r.shader_codes[.Cost_Pixels_Comp]},now=true) && owner==0,"asked for, it is left out without reaching the device")
}

// A device without hardware rays whose shaders were generated without the
// stages of the software tracer, as the keys of the project said the runs
// traced by hardware alone (build.shaders_deferred): the renderer asks for
// them and draws no scene until they come, instead of failing. With their
// code it settles as before.
@(test)
a_tracer_left_without_code_is_asked_for_and_waited_for :: proc(t:^testing.T) {
    Case :: struct {name:string,deferred:abi.Deferred_Stages,lacking,waiting:bool}
    for c in ([]Case{
        {"the software tracer left without code",{.Software_Rays},true,true},
        {"nothing left without code",{},false,false},
    }) {
        r:=new(Renderer)
        defer free(r)
        r.shader_assets.deferred=c.deferred
        hardware,lacking:=tracer_lacking(r,hardware_possible=false)
        testing.expectf(t,!hardware && lacking==c.lacking && r.tracer_waiting==c.waiting,"%s: lacking %v, waiting %v",c.name,lacking,r.tracer_waiting)
        testing.expectf(t,(.Software_Rays in renderer_stages_wanted(r))==c.lacking,"%s: asked for %v",c.name,renderer_stages_wanted(r))
    }
}
