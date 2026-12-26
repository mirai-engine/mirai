package build

import "core:log"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:cook/shaders"
import "mirai:project"
import "mirai:std/base"

@(test)
a_copied_build_reuses_only_valid_bindings_of_the_new_checkout :: proc(t:^testing.T) {
    engine:=slashes(project.path_absolute(#directory+"../..",context.temp_allocator),context.temp_allocator)
    if _,found:=shaders.tool_find(engine,.Slangc,context.temp_allocator);!found {
        log.warn("slangc is not installed: the copied bindings are not tested")
        return
    }
    root:=base.test_folder(t,"bindings-copy")
    if root=="" {return}
    join :: proc(parts:..string) -> string {return project.path(..parts,allocator=context.temp_allocator)}
    source,copy:=join(root,"original"),join(root,"guest")
    stamp :: ".mirai/shader-cache/bindings/project.digest"
    plugin :: "plugins/fx/shaders"
    bindings :: "game/shaders/"+shaders.BINDINGS_FILE
    write :: proc(t:^testing.T,file,text:string) {
        directory:=file[:strings.last_index_byte(file,'/')]
        testing.expect(t,os.make_directory_all(directory)==nil)
        testing.expect(t,os.write_entire_file(file,text)==nil,file)
    }
    for folder in ([]string{source,copy}) {
        write(t,join(folder,plugin,"fields.slang"),"#define MIRAI_TEST_FIELD float\n")
        write(t,join(folder,"shaders/particle.slang"),`//! mirai shared Particle
#include "programs/plugins/fx/fields.slang"
struct Particle { MIRAI_TEST_FIELD age; };
`)
    }
    generate :: proc(engine,folder:string,compiler:="") -> (written:[]string,problem:string) {
        options:=shaders.Options{root=engine,project=folder,workers=2}
        options.sources={{name="fx",folder=join(folder,plugin)}}
        options.tools[.Slangc]=compiler
        return shaders.bindings_generate(options,{{folder=join(folder,"game/shaders")}},context.temp_allocator)
    }
    written,problem:=generate(engine,source)
    if !testing.expect(t,problem=="" && len(written)==1,problem) {return}
    original,read:=os.read_entire_file(join(source,bindings),context.temp_allocator)
    if !testing.expect(t,read==nil && strings.contains(string(original),"age:f32")) {return}
    write(t,join(copy,bindings),string(original))
    ignored:=[]string{".mirai/shader-cache/bindings.lock",".mirai/shader-cache/bindings/fx.digest.tmp",
        ".mirai/shader-cache/bindings/unrelated",".mirai/shader-cache/other.digest"}
    for file in ignored {write(t,join(source,file),"other")}
    if !testing.expect(t,build_state_copy(source,copy)) {return}
    for file in ignored {testing.expect(t,!os.exists(join(copy,file)),file)}
    // Re-reflecting identical sources would also leave the generated Odin alone.
    // Only a hit leaves the digest itself untouched.
    digest:=join(copy,stamp)
    old:=time.unix(500,0)
    if !testing.expect(t,os.change_times(digest,old,old)==nil) {return}
    written,problem=generate(engine,copy)
    testing.expect(t,problem=="" && len(written)==0,problem)
    after,_:=os.modification_time_by_path(digest)
    testing.expect_value(t,after,old)

    _,problem=generate(engine,copy,join(root,"missing-slangc"))
    testing.expect(t,problem!="","a different compiler invalidates the digest")
    damaged,_:=strings.replace_all(string(original),"age:f32","age:u32",context.temp_allocator)
    write(t,join(copy,bindings),damaged)
    written,problem=generate(engine,copy)
    testing.expect(t,problem=="" && len(written)==1,problem)
    repaired,_:=os.read_entire_file(join(copy,bindings),context.temp_allocator)
    testing.expect(t,string(repaired)==string(original),"same-length edits must be repaired")

    write(t,join(copy,plugin,"fields.slang"),"#define MIRAI_TEST_FIELD uint\n")
    written,problem=generate(engine,copy)
    testing.expect(t,problem=="" && len(written)==1,problem)
    updated,_:=os.read_entire_file(join(copy,bindings),context.temp_allocator)
    testing.expect(t,strings.contains(string(updated),"age:u32"),"the new plugin supplies the field")
}
