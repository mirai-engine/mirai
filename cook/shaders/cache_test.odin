package shaders

import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:cook/cache"
import "mirai:cook/workspace"
import "mirai:std/base"
import "mirai:project"
import "mirai:store"

@(private)
ENGINE_ROOT :: #directory+"/../.."

@(private)
fixture_write :: proc(t:^testing.T,root,relative,text:string) {
    path:=path_join(root,relative,allocator=context.temp_allocator)
    os.make_directory_all(path_parent(path))
    testing.expectf(t,write_file(path,transmute([]u8)text),"%s can be written",path)
}

// a.comp includes include/shared.slang, which includes include/nested.slang; b.comp includes nothing.
@(private="file")
sources_make :: proc(t:^testing.T) -> string {
    root:=base.test_folder(t,"shaders")
    if root=="" {return ""}
    fixture_write(t,root,"a.comp.slang","#include \"shared.slang\"\nvoid main() {}\n")
    fixture_write(t,root,"b.comp.slang","void main() {}\n")
    fixture_write(t,root,"include/shared.slang","#include \"nested.slang\"\n")
    fixture_write(t,root,"include/nested.slang","float value = 1;\n")
    return root
}

@(private="file")
fingerprint_of :: proc(root,name:string) -> string {
    configuration:="flags;compiler;ABI"
    return fingerprint(path_join(root,name,allocator=context.temp_allocator),{path_join(root,"include",allocator=context.temp_allocator)},{{"fixture",root}},transmute([]u8)configuration,context.temp_allocator)
}

@(test)
change_invalidates_only_the_stages_that_depend_on_it :: proc(t:^testing.T) {
    root:=sources_make(t)
    if root=="" {return}
    a,b:=fingerprint_of(root,"a.comp.slang"),fingerprint_of(root,"b.comp.slang")
    testing.expect(t,len(a)==64 && a!=b)
    fixture_write(t,root,"include/nested.slang","float value = 2;\n")
    testing.expect(t,a!=fingerprint_of(root,"a.comp.slang"),"a nested include is part of the stage")
    testing.expect_value(t,fingerprint_of(root,"b.comp.slang"),b)
    stable:=fingerprint_of(root,"a.comp.slang")
    fixture_write(t,root,"b.comp.slang","void main() {int unrelated=2;}\n")
    testing.expect_value(t,fingerprint_of(root,"a.comp.slang"),stable)

    // Of a source both include, each stage takes the functions and the macros it reaches alone.
    LIB :: "#define FIRST_SCALE 2\n#define SECOND_SCALE 3\nfloat first(float x) {return x*FIRST_SCALE;}\nfloat second(float x) {return helper(x)*SECOND_SCALE;}\nfloat helper(float x) {return x;}\nfloat unused(float x) {return x;}\n"
    fixture_write(t,root,"include/lib.slang",LIB)
    fixture_write(t,root,"first.comp.slang","#include \"lib.slang\"\nvoid main() {first(1.0);}\n")
    fixture_write(t,root,"second.comp.slang","#include \"lib.slang\"\nvoid main() {second(1.0);}\n")
    keys :: proc(root:string) -> [2]string {return {fingerprint_of(root,"first.comp.slang"),fingerprint_of(root,"second.comp.slang")}}
    edited :: proc(t:^testing.T,root,old,new:string) {
        text,_:=os.read_entire_file(path_join(root,"include/lib.slang",allocator=context.temp_allocator),context.temp_allocator)
        changed,_:=strings.replace(string(text),old,new,1,context.temp_allocator)
        testing.expectf(t,changed!=string(text),"the fixture has %s",old)
        fixture_write(t,root,"include/lib.slang",changed)
    }
    before:=keys(root)
    edited(t,root,"float unused(float x) {return x;}","float unused(float x) {return x+1.0;}")
    testing.expect_value(t,keys(root),before)
    edited(t,root,"#define FIRST_SCALE 2","#define FIRST_SCALE 2\n#define LATER_SCALE 5")
    testing.expect_value(t,keys(root),before)
    edited(t,root,"return x;}\nfloat unused","return x*0.5;}\nfloat unused")
    after:=keys(root)
    testing.expect(t,after[0]==before[0] && after[1]!=before[1],"a function another reaches is part of the stage that reaches it alone")
    edited(t,root,"#define FIRST_SCALE 2","#define FIRST_SCALE 4")
    again:=keys(root)
    testing.expect(t,again[0]!=after[0] && again[1]==after[1],"a macro is part of the stages that name it alone")
    edited(t,root,"float second(","float first(int x) {return 0.0;}\nfloat second(")
    overloaded:=keys(root)
    testing.expect(t,overloaded[0]!=again[0] && overloaded[1]==again[1],"another function of a name a stage reaches is part of it")

    // __exported import carries dependencies just like export import and import.
    fixture_write(t,root,"include/dep_leaf.slang","module dep_leaf;\npublic float leaf_val() {return 1.0;}\n")
    fixture_write(t,root,"include/dep_mid.slang","module dep_mid;\n__exported import dep_leaf;\n")
    fixture_write(t,root,"mod_user.comp.slang","import dep_mid;\nvoid main() {leaf_val();}\n")
    before_mod:=fingerprint_of(root,"mod_user.comp.slang")
    fixture_write(t,root,"include/dep_leaf.slang","module dep_leaf;\npublic float leaf_val() {return 2.0;}\n")
    testing.expect(t,fingerprint_of(root,"mod_user.comp.slang")!=before_mod,"__exported import invalidates its users")

    // A stage whose main is in a source it includes takes what that main reaches.
    fixture_write(t,root,"include/body.slang","float body_scale() {return 1.0;}\n[shader(\"compute\")]\n[numthreads(1, 1, 1)]\nvoid main() {body_scale();}\n")
    fixture_write(t,root,"wrapper.comp.slang","#define WRAPPED 1\n#include \"body.slang\"\n")
    wrapped:=fingerprint_of(root,"wrapper.comp.slang")
    fixture_write(t,root,"include/body.slang","float body_scale() {return 2.0;}\n[shader(\"compute\")]\n[numthreads(1, 1, 1)]\nvoid main() {body_scale();}\n")
    testing.expect(t,fingerprint_of(root,"wrapper.comp.slang")!=wrapped,"the main of an include is part of the stage")
}

@(test)
parameter_metadata_changes_authoring_identity_without_invalidating_compilation :: proc(t:^testing.T) {
    root:=sources_make(t)
    if root=="" {return}
    original:="//! mirai surface Fixture\n//! parameter amount {\"default\":1,\"min\":0,\"max\":2}\n//! variant hw MIRAI_HW_RT=1\nfloat value=__LINE__;\n"
    fixture_write(t,root,"include/nested.slang",original)
    before:=fingerprint_of(root,"a.comp.slang")
    changed,_:=strings.replace_all(original,"\"default\":1","\"default\":2",context.temp_allocator)
    fixture_write(t,root,"include/nested.slang",changed)
    testing.expect_value(t,fingerprint_of(root,"a.comp.slang"),before)
    testing.expect(t,sha_of(transmute([]u8)original,context.temp_allocator)!=sha_of(transmute([]u8)changed,context.temp_allocator),"the full authoring source changes")
    compiled:=compilation_source_bytes("fixture.slang",transmute([]u8)changed,context.temp_allocator)
    testing.expect_value(t,strings.count(string(compiled),"\n"),strings.count(original,"\n"))
    for pair in ([][2]string{{"surface Fixture","postprocess Fixture"},{"MIRAI_HW_RT=1","MIRAI_HW_RT=0"},{"__LINE__","1"}}) {
        changed,_=strings.replace_all(original,pair[0],pair[1],context.temp_allocator)
        fixture_write(t,root,"include/nested.slang",changed)
        testing.expectf(t,fingerprint_of(root,"a.comp.slang")!=before,"%s changes compilation",pair[1])
    }
}

@(test)
metadata_hash_preserves_strings_comments_continuations_and_binary_modules :: proc(t:^testing.T) {
    cases:=[]string{
        "static const string value=R\"(\n//! parameter amount {\"default\":1}\n)\";\n",
        "/*\n//! parameter amount {\"default\":1,\"label\":\"*/ code\"}\n",
        "static const string value=\"escaped \\\" text\n//! parameter amount {\"default\":1}\n\";\n",
        "#define VALUE \\\n//! parameter amount {\"default\":1}\n",
        "//! parameter amount {\"default\":1} code\n",
        "//! parameter amount {\"default\":1}\xff\n",
    }
    for original in cases {
        compiled:=compilation_source_bytes("fixture.slang",transmute([]u8)original,context.temp_allocator)
        testing.expect_value(t,string(compiled),original)
    }
    module:="//! parameter amount {\"default\":1}\n"
    testing.expect_value(t,string(compilation_source_bytes("fixture.slang-module",transmute([]u8)module,context.temp_allocator)),module)
    mixed:="/* an earlier block */\n//! parameter amount {\"default\":1}\nfloat value=__LINE__;\n"
    testing.expect_value(t,string(compilation_source_bytes("fixture.slang",transmute([]u8)mixed,context.temp_allocator)),"/* an earlier block */\n\nfloat value=__LINE__;\n")
}

@(test)
configuration_is_part_of_a_fingerprint :: proc(t:^testing.T) {
    root:=sources_make(t)
    if root=="" {return}
    source:=path_join(root,"a.comp.slang",allocator=context.temp_allocator)
    includes:=[]string{path_join(root,"include",allocator=context.temp_allocator)}
    one,two:="compiler 1","compiler 2"
    first:=fingerprint(source,includes,{{"fixture",root}},transmute([]u8)one,context.temp_allocator)
    testing.expect(t,first!=fingerprint(source,includes,{{"fixture",root}},transmute([]u8)two,context.temp_allocator))
    testing.expect_value(t,fingerprint(source,includes,{{"fixture",root}},transmute([]u8)one,context.temp_allocator),first)
}

@(test)
shadowing_an_include_invalidates_and_identity_does_not_depend_on_the_checkout :: proc(t:^testing.T) {
    root:=sources_make(t)
    if root=="" {return}
    first:=fingerprint_of(root,"a.comp.slang")
    // The folder of the including file is searched before the include folders.
    fixture_write(t,root,"shared.slang","float value = 4;\n")
    shadowed:=fingerprint_of(root,"a.comp.slang")
    testing.expect(t,first!=shadowed)
    // The same sources elsewhere, checked out with CRLF line endings.
    relocated:=path_join(root,"relocated",allocator=context.temp_allocator)
    os.make_directory_all(path_join(relocated,"include",allocator=context.temp_allocator))
    for name in ([]string{"a.comp.slang","shared.slang"}) {
        data,_:=os.read_entire_file(path_join(root,name,allocator=context.temp_allocator),context.temp_allocator)
        converted,_:=strings.replace_all(string(data),"\n","\r\n",context.temp_allocator)
        fixture_write(t,relocated,name,converted)
    }
    testing.expect_value(t,fingerprint_of(relocated,"a.comp.slang"),shadowed)
}

@(test)
textual_inc_and_header_dependencies_are_transitive :: proc(t:^testing.T) {
    root:=sources_make(t)
    if root=="" {return}
    fixture_write(t,root,"a.comp.slang","#include \"helper.inc\"\nvoid main() {}\n")
    fixture_write(t,root,"include/helper.inc","  #  include <parameters.h>\n")
    fixture_write(t,root,"include/parameters.h","#include \"nested.slang\"\n")
    before:=fingerprint_of(root,"a.comp.slang")
    fixture_write(t,root,"include/nested.slang","float value = 3;\n")
    testing.expect(t,before!=fingerprint_of(root,"a.comp.slang"))
}

@(test)
imported_modules_are_dependencies :: proc(t:^testing.T) {
    root:=sources_make(t)
    if root=="" {return}
    fixture_write(t,root,"a.comp.slang","import lighting.brdf;\nexport import shared;\nimport missing_builtin;\nvoid main() {}\n")
    fixture_write(t,root,"include/lighting/brdf.slang","float lobe = 1;\n")
    found:=dependencies(path_join(root,"a.comp.slang",allocator=context.temp_allocator),{path_join(root,"include",allocator=context.temp_allocator)},context.temp_allocator)
    names:=make([dynamic]string,context.temp_allocator)
    for path in found {append(&names,stable_name(path,{{"fixture",root}},context.temp_allocator))}
    for wanted in ([]string{"fixture/a.comp.slang","fixture/include/lighting/brdf.slang","fixture/include/shared.slang","fixture/include/nested.slang"}) {
        present:=false
        for name in names {present||=name==wanted}
        testing.expectf(t,present,"%s is a dependency: %v",wanted,names[:])
    }
    testing.expect_value(t,len(found),4)
}

@(test)
include_named_by_a_macro_depends_on_every_file_of_the_search_folders :: proc(t:^testing.T) {
    root:=sources_make(t)
    if root=="" {return}
    fixture_write(t,root,"a.comp.slang","#include SELECTED_HEADER\nvoid main() {}\n")
    fixture_write(t,root,"include/data.bin","\xff\xfe\x00binary")
    before:=fingerprint_of(root,"a.comp.slang")
    fixture_write(t,root,"include/nested.slang","float value = 5;\n")
    after:=fingerprint_of(root,"a.comp.slang")
    testing.expect(t,before!=after,"any file of the search folders can be the one the macro names")
    fixture_write(t,root,"include/data.bin","\xff\xfe\x00other")
    testing.expect(t,after!=fingerprint_of(root,"a.comp.slang"),"the bytes of a file that is not text are hashed too")
}

@(test)
missing_optional_include_is_not_a_dependency_until_it_exists :: proc(t:^testing.T) {
    root:=sources_make(t)
    if root=="" {return}
    fixture_write(t,root,"b.comp.slang","#if OPTIONAL\n#include \"optional.slang\"\n#endif\nvoid main() {}\n")
    before:=fingerprint_of(root,"b.comp.slang")
    fixture_write(t,root,"include/optional.slang","float extra = 1;\n")
    testing.expect(t,before!=fingerprint_of(root,"b.comp.slang"))
}

@(test)
source_outside_every_base_is_named_by_its_path :: proc(t:^testing.T) {
    testing.expect_value(t,stable_name("C:/engine/shaders/a.slang",{{"project","C:/game"},{"engine","C:/engine"}},context.temp_allocator),"engine/shaders/a.slang")
    testing.expect_value(t,stable_name("C:/game/shaders/a.slang",{{"project","C:/game"},{"engine","C:/engine"}},context.temp_allocator),"project/shaders/a.slang")
    testing.expect_value(t,stable_name("C:/elsewhere/a.slang",{{"engine","C:/engine"}},context.temp_allocator),"C:/elsewhere/a.slang")
    testing.expect_value(t,stable_name("C:/engine2/a.slang",{{"engine","C:/engine"}},context.temp_allocator),"C:/engine2/a.slang")
}

// A stage of digest "digest" compiled for both backends, and its code.
@(private="file")
stored_entry :: proc() -> (entry:Shader,files:[Backend][]u8) {
    spv,msl:="spirv-bytes","metal-source"
    bindings:=make([]Binding,2,context.temp_allocator)
    bindings[0],bindings[1]={1,"Uniform_Buffer"},{19,"Sampled_Texture"}
    entry={
        id="A_Comp",name="a.comp",stage=.Compute,spv="a.comp.spv",msl="a.comp.metal",entry="main0",bindings=bindings,group={8,8,1},
        fingerprint="digest",spv_hash=sha_of(transmute([]u8)spv,context.temp_allocator),msl_hash=sha_of(transmute([]u8)msl,context.temp_allocator),
    }
    return entry,{.Vulkan=transmute([]u8)spv,.Metal=transmute([]u8)msl}
}

// A store of its own under root, for the stages of a test.
@(private="file")
stages_store :: proc(t:^testing.T,root:string,name:="store") -> (s:store.Store,ok:bool) {
    error:store.Error
    s,error=store.open(path_join(root,name,allocator=context.temp_allocator))
    return s,testing.expect_value(t,error,store.Error.None)
}

// Keeps the files of the entry of a stage as they are, as a disk that lost
// some of them or another layout leaves it.
@(private="file")
stage_files_put :: proc(t:^testing.T,s:^store.Store,ref:string,files:..cache.Entry_File) {
    testing.expect(t,cache.entry_put(s,STAGES_CACHE,ref,files))
}

@(test)
stage_cache_gives_a_stage_by_its_digest_and_rejects_corrupt_files :: proc(t:^testing.T) {
    root:=base.test_folder(t,"shaders")
    if root=="" {return}
    s,opened:=stages_store(t,root)
    if !opened {return}
    defer store.close(&s)
    entry,files:=stored_entry()
    both:=Backends{.Vulkan,.Metal}
    testing.expect(t,cache_stage_write(&s,entry,files,both))
    restored,code,found:=cache_stage_read(&s,"digest",both,context.temp_allocator)
    testing.expect(t,found)
    testing.expect_value(t,restored.stage,Stage.Compute)
    testing.expect_value(t,restored.group,[3]int{8,8,1})
    testing.expect_value(t,restored.entry,"main0")
    testing.expect_value(t,len(restored.bindings),2)
    testing.expect_value(t,restored.bindings[1],Binding{19,"Sampled_Texture"})
    testing.expect(t,!restored.staged,"the stored entry does not say where its files are")
    testing.expect_value(t,string(code[.Vulkan]),"spirv-bytes")
    testing.expect_value(t,string(code[.Metal]),"metal-source")
    testing.expect_value(t,restored.spv,"spv")
    _,_,other:=cache_stage_read(&s,"another-digest",both,context.temp_allocator)
    testing.expect(t,!other,"code of other sources is not reused")
    // What a disk lost is a miss.
    e,kept:=cache.entry_open(&s,STAGES_CACHE,"digest")
    if !testing.expect(t,kept) {return}
    text,_:=cache.entry_read(&e,STAGE_FILE,context.temp_allocator)
    cache.entry_close(&e)
    stage_files_put(t,&s,"digest",{STAGE_FILE,text},{"spv",files[.Vulkan]},{"metal",transmute([]u8)string("corrupt")})
    _,_,corrupt:=cache_stage_read(&s,"digest",both,context.temp_allocator)
    testing.expect(t,!corrupt,"code that is not what its hash says is not reused")
    _,_,vulkan:=cache_stage_read(&s,"digest",{.Vulkan},context.temp_allocator)
    testing.expect(t,vulkan,"the code of the other backend still serves")
    stage_files_put(t,&s,"digest",{STAGE_FILE,transmute([]u8)string("{\"id\": \"A_Comp\",")},{"spv",files[.Vulkan]})
    _,_,truncated:=cache_stage_read(&s,"digest",{.Vulkan},context.temp_allocator)
    testing.expect(t,!truncated,"an entry that cannot be read is a miss")
    stage_files_put(t,&s,"digest",{"spv",files[.Vulkan]})
    _,_,unnamed:=cache_stage_read(&s,"digest",{.Vulkan},context.temp_allocator)
    testing.expect(t,!unnamed,"code without its entry is a miss")
}

@(test)
stage_cache_keeps_an_entry_per_digest_and_completes_one_with_another_backend :: proc(t:^testing.T) {
    root:=base.test_folder(t,"shaders")
    if root=="" {return}
    s,opened:=stages_store(t,root)
    if !opened {return}
    defer store.close(&s)
    entry,files:=stored_entry()
    both:=Backends{.Vulkan,.Metal}
    for name in ([]string{"one","two","three"}) {
        entry.fingerprint=name
        testing.expect(t,cache_stage_write(&s,entry,files,both))
    }
    stored:=cache.entries_of(&s,STAGES_CACHE,"")
    testing.expectf(t,len(stored)==3,"branches and projects do not replace each other's entries: %d entries",len(stored))
    for name in ([]string{"one","two","three"}) {
        _,_,found:=cache_stage_read(&s,name,both,context.temp_allocator)
        testing.expectf(t,found,"%s is still there",name)
    }
    // A generation for Vulkan stores its code, and one for Metal completes the entry.
    entry.fingerprint="completed"
    testing.expect(t,cache_stage_write(&s,shader_trim(entry,{.Vulkan}),files,{.Vulkan}))
    _,_,metal:=cache_stage_read(&s,"completed",{.Metal},context.temp_allocator)
    testing.expect(t,!metal,"an entry without the code of a backend is a miss for it")
    testing.expect(t,cache_stage_write(&s,shader_trim(entry,{.Metal}),files,{.Metal}))
    completed,code,found:=cache_stage_read(&s,"completed",both,context.temp_allocator)
    testing.expect(t,found && completed.entry=="main0" && string(code[.Vulkan])=="spirv-bytes" && string(code[.Metal])=="metal-source","the entry keeps the Vulkan code")
}

// A stage taken from the cache sets its ref again once it is stale, with the
// others a generation took, in one commit: the sweep keeps what is read. A
// ref only moves forward in time, so the stale ones are written stale.
@(test)
stage_cache_sets_again_the_refs_of_the_stages_it_gives :: proc(t:^testing.T) {
    root:=base.test_folder(t,"shaders")
    if root=="" {return}
    s,opened:=stages_store(t,root)
    if !opened {return}
    defer store.close(&s)
    entry,files:=stored_entry()
    both:=Backends{.Vulkan,.Metal}
    long_ago:=time.time_add(time.now(),-2*store.CACHE_TOUCH)
    for name in ([]string{"read","fresh","unread"}) {
        entry.fingerprint=name
        at:Maybe(time.Time)=long_ago if name!="fresh" else nil
        testing.expect(t,cache_stage_write(&s,entry,files,both,at))
    }
    uses:Stage_Uses
    uses.sets=make([dynamic]store.Ref_Set,context.temp_allocator)
    for name in ([]string{"read","fresh"}) {
        _,_,found:=cache_stage_read(&s,name,both,context.temp_allocator,&uses)
        testing.expect(t,found)
    }
    _,_,vulkan_only:=cache_stage_read(&s,"unread",{.Vulkan,.Metal},context.temp_allocator)
    testing.expect(t,vulkan_only)
    if !testing.expectf(t,len(uses.sets)==1 && uses.sets[0].name=="read","only the stale ref it read: %v",uses.sets[:]) {return}
    testing.expect(t,store.refs_set(&s,uses.sets[:])==.None)
    for x in ([]struct{name:string,stale:bool}{{"read",false},{"fresh",false},{"unread",true}}) {
        _,set,error:=store.ref_get_time(&s,"cache-stages",x.name)
        testing.expectf(t,error==.None && store.cache_stale(set,time.now())==x.stale,"%s stale %v",x.name,x.stale)
    }
}

// A stage no backend takes the code of is compiled without the optimizer: what
// it leaves in the shared cache, its entry and its peak, never reaches a
// generation that takes code of the same digest, written before or after it.
@(test)
stage_compiled_only_to_be_reflected_never_reaches_one_that_takes_code :: proc(t:^testing.T) {
    root:=base.test_folder(t,"shaders")
    if root=="" {return}
    entry,files:=stored_entry()
    // Its group tells which entry a reader took.
    reflected:=shader_trim(entry,{})
    reflected.group={1,1,1}
    Case :: struct {written:[]Backends,read:Backends,found:bool,group:[3]int}
    cases:=[]Case{
        {{{}},{},true,{1,1,1}},
        {{{}},{.Vulkan},false,{}},
        {{{}},{.Metal},false,{}},
        {{{}},{.Vulkan,.Metal},false,{}},
        {{{.Vulkan},{}},{.Vulkan},true,{8,8,1}},
        {{{.Vulkan,.Metal},{}},{.Vulkan,.Metal},true,{8,8,1}},
        {{{},{.Metal}},{.Metal},true,{8,8,1}},
        {{{.Metal},{}},{},true,{1,1,1}},
    }
    for c,i in cases {
        s,opened:=stages_store(t,root,fmt.tprintf("case%d",i))
        if !opened {return}
        defer store.close(&s)
        for backends in c.written {
            testing.expect(t,cache_stage_write(&s,reflected if reflected_only(backends) else shader_trim(entry,backends),files,backends))
        }
        restored,_,found:=cache_stage_read(&s,"digest",c.read,context.temp_allocator)
        testing.expectf(t,found==c.found && (!found || restored.group==c.group),"case %d: read for %v found %v with the group %v",i,c.read,found,restored.group)
    }
    reflected_job:=Job{name="a.comp"}
    for backends in ([]Backends{{.Vulkan},{.Metal},{.Vulkan,.Metal}}) {
        job:=Job{name="a.comp",backends=backends}
        testing.expectf(t,job_key(&job)!=job_key(&reflected_job),"the compilation for %v has a peak of its own",backends)
    }
}

@(test)
previous_output_cannot_name_a_file_outside_its_folder :: proc(t:^testing.T) {
    root:=base.test_folder(t,"shaders")
    if root=="" {return}
    source:=path_join(root,"source",allocator=context.temp_allocator)
    entry,files:=stored_entry()
    fixture_write(t,source,"a.comp.spv",string(files[.Vulkan]))
    _,found:=artifacts_read(entry,"digest",source,{.Vulkan})
    testing.expect(t,found)
    fixture_write(t,root,"outside.spv","spirv-bytes")
    entry.spv="../outside.spv"
    _,found=artifacts_read(entry,"digest",source,{.Vulkan})
    testing.expect(t,!found)
    entry.spv=""
    _,found=artifacts_read(entry,"digest",source,{.Vulkan})
    testing.expect(t,!found)
}

// Processes that store the same stage at once replace its files whole: a
// reader finds one of the versions or none, never a mix.
@(test)
writers_of_one_file_never_show_half_of_it :: proc(t:^testing.T) {
    root:=base.test_folder(t,"shaders")
    if root=="" {return}
    Writer :: struct {path,text:string,done:bool}
    write :: proc(w:^Writer) {
        for _ in 0..<200 {_=write_file_atomic(w.path,transmute([]u8)w.text)}
        sync.atomic_store(&w.done,true)
    }
    path:=path_join(root,"entry.spv",allocator=context.temp_allocator)
    writers:=[2]Writer{{path=path,text=strings.repeat("a",64*1024,context.temp_allocator)},{path=path,text=strings.repeat("b",48*1024,context.temp_allocator)}}
    threads:[2]^thread.Thread
    for &w,i in writers {threads[i]=thread.create_and_start_with_poly_data(&w,write)}
    whole:=true
    for !sync.atomic_load(&writers[0].done) || !sync.atomic_load(&writers[1].done) {
        data,err:=os.read_entire_file(path,context.allocator)
        if err!=nil {continue}
        whole&&=string(data)==writers[0].text || string(data)==writers[1].text
        delete(data)
    }
    for thread_handle in threads {thread.join(thread_handle);thread.destroy(thread_handle)}
    testing.expect(t,whole,"every read is one whole version")
    left,_:=os.read_all_directory_by_path(root,context.temp_allocator)
    testing.expectf(t,len(left)==1,"no temporary file is left: %d files",len(left))
    final,_:=os.read_entire_file(path,context.temp_allocator)
    testing.expect(t,string(final)==writers[0].text || string(final)==writers[1].text)
}

@(test)
shared_cache_prunes_entries_unused_for_a_month_at_most_once_a_day :: proc(t:^testing.T) {
    root:=base.test_folder(t,"shaders")
    if root=="" {return}
    shared:=path_join(root,"shared",allocator=context.temp_allocator)
    for name in ([]string{"old","used"}) {
        fixture_write(t,shared,fmt.tprintf("reflection/%s.json",name),"{}")
        fixture_write(t,shared,fmt.tprintf("reflection/%s.attributes.json",name),"{}")
    }
    fixture_write(t,shared,"embedded/old.edit.spv.lz","packed")
    now:=time.now()
    long_ago:=time.time_add(now,-40*24*time.Hour)
    age :: proc(shared:string,moment:time.Time) {
        for folder in ([]string{CACHE_REFLECTION,CACHE_EMBEDDED}) {
            for path in listing_read(path_join(shared,folder,allocator=context.temp_allocator),false,context.temp_allocator).files {_=os.change_times(path,moment,moment)}
        }
    }
    age(shared,long_ago)
    // A generation reused this one since: it was touched.
    cache_touch(path_join(shared,"reflection/used.json",allocator=context.temp_allocator))
    cache_prune(shared,now)
    exists :: proc(shared,relative:string) -> bool {return os.exists(path_join(shared,relative,allocator=context.temp_allocator))}
    for relative in ([]string{"reflection/old.json","reflection/old.attributes.json","embedded/old.edit.spv.lz"}) {
        testing.expectf(t,!exists(shared,relative),"%s was unused for a month",relative)
    }
    for relative in ([]string{"reflection/used.json","reflection/used.attributes.json"}) {
        testing.expectf(t,exists(shared,relative),"%s is kept: its entry was used",relative)
    }
    // Once a day at most, and only after a full pass finishes within its budget.
    fixture_write(t,shared,"reflection/later.json","{}")
    age(shared,long_ago)
    testing.expect(t,cache_prune(shared,now))
    testing.expect(t,exists(shared,"reflection/later.json"),"the cache was pruned today")
    // A tiny budget interrupts the next day's pass without writing `pruned`, so a follow-up finishes it.
    next_day:=time.time_add(now,25*time.Hour)
    testing.expect(t,!cache_prune(shared,next_day,budget=time.Nanosecond),"tiny budget stops before finishing")
    testing.expect(t,cache_prune(shared,next_day),"follow-up pass completes because pruned marker was not updated")
    testing.expect(t,!exists(shared,"reflection/later.json") && !exists(shared,"reflection/used.json"))
}

@(test)
tool_of_the_checkout_is_found_before_path :: proc(t:^testing.T) {
    root:=base.test_folder(t,"shaders")
    if root=="" {return}
    executable:=strings.concatenate({"spirv-val",project.EXECUTABLE_SUFFIX},context.temp_allocator)
    fixture_write(t,root,strings.concatenate({".deps/sdk-b/deep/bin/",executable},context.temp_allocator),"tool")
    found,ok:=tool_find(root,.Spirv_Val,context.temp_allocator)
    testing.expect(t,ok)
    testing.expect_value(t,found,path_join(root,".deps/sdk-b/deep/bin",executable,allocator=context.temp_allocator))
    // A shallower folder comes first, and among those of one depth the first by name.
    fixture_write(t,root,strings.concatenate({".deps/sdk-b/Bin/",executable},context.temp_allocator),"tool")
    fixture_write(t,root,strings.concatenate({".deps/sdk-a/Bin/",executable},context.temp_allocator),"tool")
    found,ok=tool_find(root,.Spirv_Val,context.temp_allocator)
    testing.expect_value(t,found,path_join(root,".deps/sdk-a/Bin",executable,allocator=context.temp_allocator))
    // The compiler is only the one installed in .deps/slang.
    fixture_write(t,root,strings.concatenate({".deps/sdk-a/Bin/slangc",project.EXECUTABLE_SUFFIX},context.temp_allocator),"tool")
    compiler,compiler_found:=tool_find(root,.Slangc,context.temp_allocator)
    testing.expect(t,!compiler_found || !path_inside(compiler,root),"a slangc of an SDK is not the pinned one")
    fixture_write(t,root,strings.concatenate({".deps/slang/bin/slangc",project.EXECUTABLE_SUFFIX},context.temp_allocator),"tool")
    compiler,compiler_found=tool_find(root,.Slangc,context.temp_allocator)
    if _,configured:=os.lookup_env("MIRAI_SLANGC",context.temp_allocator);configured {log.info("MIRAI_SLANGC is set: the pinned compiler is not looked up");return}
    if _,configured:=os.lookup_env("MIRAI_SLANG",context.temp_allocator);configured {log.info("MIRAI_SLANG is set: the pinned compiler is not looked up");return}
    testing.expect(t,compiler_found)
    testing.expect_value(t,compiler,path_join(root,".deps/slang/bin",strings.concatenate({"slangc",project.EXECUTABLE_SUFFIX},context.temp_allocator),allocator=context.temp_allocator))
}

@(test)
tool_run_returns_the_output_and_whether_it_succeeded :: proc(t:^testing.T) {
    slangc,found:=tool_find(path_clean(ENGINE_ROOT,context.temp_allocator),.Slangc,context.temp_allocator)
    if !found {log.warn("slangc is not installed: run `mirai setup slang`");return}
    runner:Runner
    version,ok:=tool_run(&runner,{slangc,"-version"},context.temp_allocator)
    testing.expect(t,ok)
    testing.expect(t,strings.trim_space(version)!="","the compiler says its version")
    _,failed:=tool_run(&runner,{slangc,"--no-such-option-of-slang"},context.temp_allocator)
    testing.expect(t,!failed,"a tool that exits with an error is a failure")
    message,started:=tool_run(&runner,{path_join(ENGINE_ROOT,"no-such-tool",allocator=context.temp_allocator)},context.temp_allocator)
    testing.expect(t,!started && message!="")
    testing.expect_value(t,runner.runs,3)
}

// A compilation starts while the memory free holds its charge, besides what
// those that run have not taken yet of theirs, and a reserve; one always runs.
@(test)
a_compilation_starts_only_when_the_memory_has_room_for_its_charge :: proc(t:^testing.T) {
    GB :: i64(1)<<30
    MB :: i64(1)<<20
    Case :: struct {name:string,charge,free:i64,running:[]Admitted,own:int,starts:bool}
    cases:=[]Case{
        {name="the first of a generation, with no memory free",charge=GB,free=0,starts=true},
        {name="one small among many small ones",charge=400*MB,free=10*GB,running={{400*MB,400*MB},{400*MB,350*MB}},own=2,starts=true},
        {name="what those that run have not taken yet is not free",charge=400*MB,free=3*GB,running={{2*GB,1*GB}},own=1,starts=false},
        {name="those that run at their charge took it already",charge=400*MB,free=3*GB,running={{2*GB,2*GB}},own=1,starts=true},
        {name="those of another process count, not toward the first",charge=400*MB,free=3*GB,running={{3*GB,0}},own=0,starts=true},
    }
    for c in cases {
        testing.expectf(t,admits(c.free,c.running,c.own,c.charge)==c.starts,"%s: starts %v",c.name,c.starts)
    }
}

// A stage compiled before is charged its peak; a new one, the peak of the
// stage it is a program of or the typical peak, whichever is larger, never the
// largest peak of some other program.
@(test)
a_compilation_is_charged_its_peak_or_a_typical_one :: proc(t:^testing.T) {
    GB :: i64(1)<<30
    MB :: i64(1)<<20
    known:=make(map[string]i64,context.temp_allocator)
    sizes:=[]i64{300*MB,350*MB,400*MB,450*MB,900*MB,5*GB}
    for key,i in ([]string{"a.comp","b.comp","c.comp","d.comp","base.frag","huge__Program.comp"}) {known[key]=sizes[i]}
    typical:=peaks_typical(known)
    testing.expect_value(t,typical,900*MB)
    Case :: struct {name,key,stage:string,charge:i64}
    cases:=[]Case{
        {"compiled before","a.comp","",300*MB},
        {"a program compiled before","huge__Program.comp","huge.comp",5*GB},
        {"new, of a stage larger than typical","base__New.frag","base.frag",900*MB},
        {"new, of a stage smaller than typical","a__New.comp","a.comp",typical},
        {"new, of no stage known","new.comp","new.comp",typical},
    }
    for c in cases {testing.expectf(t,charge_of(known,typical,c.key,c.stage)==c.charge,"%s: %d",c.name,c.charge)}
    testing.expect_value(t,charge_of(nil,0,"new.comp"),SLANGC_PEAK_BYTES)
    testing.expect_value(t,peaks_typical(nil),0)
}

// The first compilation that waits starts when it fits. One behind it starts
// first only while the first does not fit and has not waited BACKFILL_WINDOW.
@(test)
the_small_compilations_fill_the_room_a_large_one_waits_for :: proc(t:^testing.T) {
    GB :: i64(1)<<30
    MB :: i64(1)<<20
    free:=MEMORY_RESERVE+2*GB
    running:=[]Admitted{{GB,GB}}
    Case :: struct {name:string,charge:i64,head:bool,head_charge:i64,head_waited:time.Duration,starts:bool}
    cases:=[]Case{
        {"the first, which fits",GB,true,GB,0,true},
        {"the first, which does not fit",3*GB,true,3*GB,0,false},
        {"a small one behind a large one that does not fit",400*MB,false,3*GB,time.Second,true},
        {"a small one behind one that fits waits for it",400*MB,false,GB,time.Second,false},
        {"behind one that waited long enough, nothing passes",400*MB,false,3*GB,BACKFILL_WINDOW,false},
        {"one behind that does not fit either",3*GB,false,4*GB,0,false},
    }
    for c in cases {
        testing.expectf(t,admits_turn(free,running,1,c.charge,c.head,c.head_charge,c.head_waited)==c.starts,"%s: starts %v",c.name,c.starts)
    }
}

// A compilation keeps its peak where the next generation reads it, and leaves
// the ledger once it ends.
@(test)
the_peak_of_a_compilation_is_recorded_and_read_back :: proc(t:^testing.T) {
    slangc,found:=tool_find(path_clean(ENGINE_ROOT,context.temp_allocator),.Slangc,context.temp_allocator)
    if !found {log.warn("slangc is not installed: run `mirai setup slang`");return}
    shared,made:=os.make_directory_temp("","mirai-peaks-*",context.temp_allocator)
    if !testing.expect(t,made==nil) {return}
    defer os.remove_all(shared)
    runner:Runner
    ledger:=path_join(shared,CACHE_LEDGER,allocator=context.temp_allocator)
    peaks:=peaks_read(shared,context.temp_allocator)
    _,ok:=tool_run(&runner,{slangc,"-version"},context.temp_allocator,{charge=charge_of(peaks.known,peaks.typical,"a.comp"),ledger=ledger,peaks=&peaks,key="a.comp"})
    testing.expect(t,ok)
    peaks_write(&peaks,time.now())
    again:=peaks_read(shared,context.temp_allocator)
    peak,known:=again.known["a.comp"]
    testing.expectf(t,known && peak>0,"the peak is kept: %v",again.known)
    testing.expect_value(t,charge_of(again.known,again.typical,"a.comp"),peak)
    testing.expect_value(t,charge_of(again.known,again.typical,"b.comp"),peak)
    listed,_:=os.read_entire_file(ledger,context.temp_allocator)
    testing.expectf(t,strings.trim_space(string(listed))=="","a compilation that ended is not in the ledger: %q",string(listed))
    testing.expect_value(t,runner.most,1)
}

// The index of the peaks keeps what another process wrote since it was read,
// takes the newer peak of a key and drops what nothing compiled in
// CACHE_UNUSED_DAYS.
@(test)
the_index_of_the_peaks_merges_what_other_generations_wrote :: proc(t:^testing.T) {
    shared,made:=os.make_directory_temp("","mirai-peaks-*",context.temp_allocator)
    if !testing.expect(t,made==nil) {return}
    defer os.remove_all(shared)
    now:=time.now()
    today:=time.time_to_unix(now)/(24*60*60)
    path:=path_join(shared,CACHE_PEAKS,allocator=context.temp_allocator)
    old:=fmt.tprintf("100 %d old.comp\n200 %d mine.comp\n",today-CACHE_UNUSED_DAYS-1,today-1)
    testing.expect(t,write_file_atomic(path,transmute([]u8)old))
    peaks:=peaks_read(shared,context.temp_allocator)
    testing.expect_value(t,len(peaks.known),2)
    other:=fmt.tprintf("%s300 %d with space.frag\nnot a line\n",old,today)
    testing.expect(t,write_file_atomic(path,transmute([]u8)other))
    peaks_note(&peaks,"mine.comp",250)
    peaks_note(&peaks,"new.comp",400)
    peaks_write(&peaks,now)
    again:=peaks_read(shared,context.temp_allocator)
    testing.expect_value(t,len(again.known),3)
    testing.expect_value(t,again.known["mine.comp"],250)
    testing.expect_value(t,again.known["new.comp"],400)
    testing.expect_value(t,again.known["with space.frag"],300)
    testing.expect(t,"old.comp" not_in again.known,"what nothing compiled in CACHE_UNUSED_DAYS goes")
}

@(test)
cancel_kills_the_tools_that_run_and_starts_no_other :: proc(t:^testing.T) {
    Run :: struct {runner:^Runner,command:[]string,charge:i64,ok:bool}
    words:[4]string
    command:[]string
    when ODIN_OS==.Windows {
        system,_:=os.lookup_env("SystemRoot",context.temp_allocator)
        words={path_join(system,"System32/PING.EXE",allocator=context.temp_allocator),"-n","60","127.0.0.1"}
        command=words[:]
    } else {
        words[0],words[1]="/bin/sleep","60"
        command=words[:2]
    }
    runner:Runner
    // The first compilation of a runner always starts; the second waits for room it will not find.
    run:=Run{runner=&runner,command=command,charge=1}
    waits:=Run{runner=&runner,command=command,charge=max(i64)/2}
    worker:=thread.create_and_start_with_poly_data(&run,proc(run:^Run) {_,run.ok=tool_run(run.runner,run.command,context.temp_allocator,{charge=run.charge})})
    started:=time.tick_now()
    for time.duration_seconds(time.tick_since(started))<10 {
        sync.lock(&runner.lock)
        running:=runner.running_count
        sync.unlock(&runner.lock)
        if running>0 {break}
        time.sleep(10*time.Millisecond)
    }
    waiter:=thread.create_and_start_with_poly_data(&waits,proc(run:^Run) {_,run.ok=tool_run(run.runner,run.command,context.temp_allocator,{charge=run.charge})})
    time.sleep(3*ROOM_POLL)
    stopping:=time.tick_now()
    runner_cancel(&runner)
    for each in ([]^thread.Thread{worker,waiter}) {
        thread.join(each)
        thread.destroy(each)
    }
    testing.expect(t,!run.ok && !waits.ok,"a tool killed, or one that waited for room, is a failure")
    testing.expect(t,time.duration_seconds(time.tick_since(stopping))<10,"it does not run to its end")
    message,started_again:=tool_run(&runner,command,context.temp_allocator)
    testing.expect(t,!started_again && message!="","a cancelled runner starts nothing")
    testing.expect_value(t,runner.runs,1)
}

// One compilation of a digest at once, in any process or thread: a second one waits until the
// first lets it go, and then holds it; a cancelled generation does not wait.
@(test)
a_compilation_of_a_digest_waits_for_the_one_that_runs :: proc(t:^testing.T) {
    shared:=base.test_folder(t,"flight")
    if shared=="" {return}
    Flight :: struct {g:Generation,runner:Runner,lock:workspace.Lock,waited:bool,done:bool}
    first,second:Flight
    for f in ([]^Flight{&first,&second}) {
        f.g.shared=shared
        f.g.runner=&f.runner
    }
    held,waited:=stage_flight(&first.g,"digest",{.Vulkan})
    first.lock=held
    testing.expect(t,held.held && !waited,"the first takes it at once")
    work :: proc(f:^Flight) {
        f.lock,f.waited=stage_flight(&f.g,"digest",{.Vulkan})
        sync.atomic_store(&f.done,true)
    }
    worker:=thread.create_and_start_with_poly_data(&second,work,init_context=context)
    time.sleep(10*FLIGHT_POLL)
    testing.expect(t,!sync.atomic_load(&second.done),"the second waits while the first holds it")
    stage_flight_end(&first.lock)
    thread.join(worker)
    thread.destroy(worker)
    testing.expect(t,second.lock.held && second.waited,"then it holds it, and says it waited")
    stage_flight_end(&second.lock)

    third:Flight
    third.g.shared,third.g.runner=shared,&third.runner
    held,_=stage_flight(&first.g,"digest",{.Vulkan})
    runner_cancel(&third.runner)
    lock,_:=stage_flight(&third.g,"digest",{.Vulkan})
    testing.expect(t,!lock.held,"a cancelled generation does not wait")
    stage_flight_end(&held)
}
