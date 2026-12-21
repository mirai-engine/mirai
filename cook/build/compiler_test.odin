package build

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:project"
import "mirai:std/base"

@(test)
build_fingerprint_ignores_tests_and_tracks_runtime_source_changes :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"fingerprint")
    if folder=="" {return}
    source:=project.path(folder,"main.odin",allocator=context.temp_allocator)
    added:=project.path(folder,"added.odin",allocator=context.temp_allocator)
    tests:=project.path(folder,"main_test.odin",allocator=context.temp_allocator)
    compiler:=project.path(folder,"compiler","odin",allocator=context.temp_allocator)
    if !testing.expect(t,os.write_entire_file(source,"package main")==nil) {return}
    original,latest:=fingerprint(folder,compiler,nil,{source})

    for text in ([]string{"package main","package main\n@(test) example :: proc() {}"}) {
        if !testing.expect(t,os.write_entire_file(tests,text)==nil) {return}
        current,current_latest:=fingerprint(folder,compiler,nil,{source})
        testing.expect_value(t,current,original)
        testing.expect_value(t,time.diff(latest,current_latest),time.Duration(0))
    }
    if !testing.expect(t,os.remove(tests)==nil) {return}
    without_tests,_:=fingerprint(folder,compiler,nil,{source})
    testing.expect_value(t,without_tests,original)

    if !testing.expect(t,os.write_entire_file(added,"package main")==nil) {return}
    with_added,_:=fingerprint(folder,compiler,nil,{source})
    testing.expect(t,with_added!=original)
    if !testing.expect(t,os.write_entire_file(added,"package main\nvalue :: 1")==nil) {return}
    with_edit,_:=fingerprint(folder,compiler,nil,{source})
    testing.expect(t,with_edit!=with_added)
    if !testing.expect(t,os.remove(added)==nil) {return}
    with_removed,_:=fingerprint(folder,compiler,nil,{source})
    testing.expect_value(t,with_removed,original)
}

@(test)
plugin_fingerprints_publish_each_roots_rows_together :: proc(t:^testing.T) {
    root:=base.test_folder(t,"fingerprints")
    if root=="" {return}
    game:=project.path(root,"game",allocator=context.temp_allocator)
    sources:=[3]string{
        project.path(root,"one","plugin.odin",allocator=context.temp_allocator),
        project.path(root,"two","plugin.odin",allocator=context.temp_allocator),
        project.path(game,"game.odin",allocator=context.temp_allocator),
    }
    for path in sources {
        if !testing.expect(t,base.make_directory_all(os.dir(path))==nil &&
            os.write_entire_file(path,"package library")==nil &&
            os.change_times(path,time.unix(100,0),time.unix(100,0))==nil) {return}
    }
    batch:=fingerprints_open(root,game,"",true)
    for i in ([4]int{0,1,2,0}) {
        hash,_:=fingerprint_of(&batch,nil,{sources[i]})
        single,_:=fingerprint(root,"",nil,{sources[i]},project_folder=game,update_cache=false)
        testing.expect_value(t,hash,single)
        testing.expect(t,!os.exists(source_hashes_file(root)) && !os.exists(source_hashes_file(game)))
    }
    fingerprints_close(&batch)
    kept:=fingerprints_open(root,game,"",false)
    testing.expect_value(t,len(kept.engine.previous.rows),2)
    testing.expect_value(t,len(kept.game.previous.rows),1)
    _,_=fingerprint_of(&kept,nil,sources[:])
    testing.expect_value(t,kept.engine.read+kept.game.read,0)
}

@(test)
build_fingerprint_follows_content_not_dates_checkouts_copies_or_thread_counts :: proc(t:^testing.T) {
    roots:[2]string
    for &root in roots {
        root=base.test_folder(t,"fingerprint-root")
        if root=="" {return}
        if !testing.expect(t,base.make_directory_all(project.path(root,"core",allocator=context.temp_allocator))==nil) {return}
    }
    hashes,linked:[2]u64
    for root,i in roots {
        source:=project.path(root,"core","core.odin",allocator=context.temp_allocator)
        if !testing.expect(t,os.write_entire_file(source,"package core")==nil) {return}
        if !testing.expect(t,os.change_times(source,time.unix(i64(100+i),0),time.unix(i64(100+i),0))==nil) {return}
        flags:=[]string{"-o:speed",fmt.tprintf("-collection:mirai=%s",root)}
        hashes[i],_=fingerprint(root,"odin",flags,{source})
        // A flag of the linker names the root twice.
        linked[i],_=fingerprint(root,"odin",{fmt.tprintf(`-extra-linker-flags:-L"%s/lib" -Wl,-rpath,"%s/lib"`,root,root)},{source})
    }
    testing.expect_value(t,hashes[1],hashes[0])
    testing.expect_value(t,linked[1],linked[0])
    // The same game sorts after core in the checkout and before it under a guest root.
    source:=project.path(roots[0],"core","core.odin",allocator=context.temp_allocator)
    copies:[3]u64
    for name,i in ([3]string{"demo","demo/.mirai/tmp/copy","a-guest"}) {
        folder:=project.path(roots[0],name,allocator=context.temp_allocator)
        file:=project.path(folder,"game","game.odin",allocator=context.temp_allocator)
        if !testing.expect(t,base.make_directory_all(os.dir(file))==nil && os.write_entire_file(file,"package game")==nil) {return}
        inputs:=[4]string{file,source,project.path(folder,"data",allocator=context.temp_allocator),project.path(roots[0],"constants",allocator=context.temp_allocator)}
        if i==2 {inputs[2],inputs[3]=inputs[3],inputs[2]}
        copies[i],_=fingerprint(roots[0],"odin",{fmt.tprintf("-collection:project=%s",folder)},inputs[:],project_folder=folder)
        testing.expect_value(t,copies[i],copies[0])
    }
    threaded,_:=fingerprint(roots[0],"odin",{"-o:speed",fmt.tprintf("-collection:mirai=%s",roots[0]),"-thread-count:2"},{source})
    testing.expect_value(t,threaded,hashes[0])
    if !testing.expect(t,os.write_entire_file(source,"package core\nvalue :: 1")==nil) {return}
    edited,_:=fingerprint(roots[0],"odin",{"-o:speed",fmt.tprintf("-collection:mirai=%s",roots[0])},{source})
    testing.expect(t,edited!=hashes[0])
}

// A checkout tells its compiler by its date. Unpacking a package of the
// engine dates its compiler anew: that one counts by the manifest of the
// package, so the plugin libraries the package brings stand. An installed
// engine compiles with its own compiler, whatever MIRAI_ODIN names.
// The compiler counts by its content and that of the libraries beside it,
// not by its date: a package unpacked anew or a copy is the same compiler,
// and another LLVM next to it is another one.
@(test)
the_compiler_counts_by_its_content_and_the_libraries_beside_it :: proc(t:^testing.T) {
    root:=base.test_folder(t,"compiler-identity")
    if root=="" {return}
    folder:=project.path(root,".deps","odin","dist",allocator=context.temp_allocator)
    compiler:=project.path(folder,strings.concatenate({"odin",project.EXECUTABLE_SUFFIX},context.temp_allocator),allocator=context.temp_allocator)
    llvm:=project.path(folder,"libs","libLLVM.dylib",allocator=context.temp_allocator)
    if !testing.expect(t,base.make_directory_all(os.dir(llvm))==nil) {return}
    written :: proc(t:^testing.T,root,file,text:string,at:i64) -> u64 {
        testing.expect(t,os.write_entire_file(file,text)==nil)
        testing.expect(t,os.change_times(file,time.unix(at,0),time.unix(at,0))==nil)
        hash,_:=fingerprint(root,project.path(root,".deps","odin","dist",strings.concatenate({"odin",project.EXECUTABLE_SUFFIX},context.temp_allocator),allocator=context.temp_allocator),nil,nil)
        return hash
    }
    _=written(t,root,llvm,"llvm 20",100)
    first:=written(t,root,compiler,"compiler",100)
    testing.expect_value(t,written(t,root,compiler,"compiler",200),first)
    testing.expect(t,written(t,root,compiler,"COMPILER",300)!=first,"another compiler of the same size")
    _=written(t,root,compiler,"compiler",400)
    testing.expect(t,written(t,root,llvm,"llvm 22",500)!=first,"another LLVM beside it")
    testing.expect_value(t,written(t,root,llvm,"llvm 20",600),first)
}

// The libraries a Mach-O names by an absolute path outside the system.
@(test)
the_libraries_a_mach_o_header_names_outside_the_system_count :: proc(t:^testing.T) {
    header:=make([dynamic]u8,context.temp_allocator)
    put :: proc(b:^[dynamic]u8,value:u32) {append(b,u8(value),u8(value>>8),u8(value>>16),u8(value>>24))}
    names:=[]string{"/opt/homebrew/opt/llvm/lib/libLLVM.dylib","/usr/lib/libSystem.B.dylib","@executable_path/libs/libzstd.dylib"}
    put(&header,0xfeedfacf)
    for _ in 0..<3 {put(&header,0)}
    put(&header,u32(len(names)+1))
    for _ in 0..<3 {put(&header,0)}
    for name in names {
        size:=(24+len(name)+1+7)&~7
        put(&header,0xc)
        put(&header,u32(size))
        put(&header,24)
        for _ in 0..<3 {put(&header,0)}
        append(&header,name)
        for _ in 24+len(name)..<size {append(&header,0)}
    }
    // A command cut short ends the reading.
    put(&header,0xc)
    put(&header,4096)
    testing.expect_value(t,fmt.tprint(macho_dylibs(header[:])),fmt.tprint([]string{names[0]}))
    testing.expect_value(t,len(macho_dylibs({1,2,3})),0)
}

@(test)
tool_refresh_ignores_newer_tests_and_tracks_runtime_and_loaded_files :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"refresh")
    if folder=="" {return}
    source:=project.path(folder,"main.odin",allocator=context.temp_allocator)
    tests:=project.path(folder,"main_test.odin",allocator=context.temp_allocator)
    imported:=project.path(folder,"lib","lib.odin",allocator=context.temp_allocator)
    imported_tests:=project.path(folder,"lib","lib_test.odin",allocator=context.temp_allocator)
    if !testing.expect(t,os.make_directory(project.path(folder,"lib",allocator=context.temp_allocator))==nil) {return}
    loaded:=project.path(folder,"data.txt",allocator=context.temp_allocator)
    output:=project.path(folder,"mirai",allocator=context.temp_allocator)
    dependencies:=project.path(folder,"sources.json",allocator=context.temp_allocator)
    for file in ([]string{source,tests,imported,imported_tests,loaded,output}) {
        if !testing.expect(t,os.write_entire_file(file,"data")==nil) {return}
        if !testing.expect(t,os.change_times(file,time.unix(100,0),time.unix(100,0))==nil) {return}
    }
    export:=struct {source_files,load_files:[]string}{source_files={source,imported},load_files={loaded}}
    data,marshal_error:=json.marshal(export,allocator=context.temp_allocator)
    if !testing.expect(t,marshal_error==nil && os.write_entire_file(dependencies,data)==nil) {return}
    if !testing.expect(t,os.change_times(output,time.unix(200,0),time.unix(200,0))==nil) {return}
    if !testing.expect(t,os.change_times(tests,time.unix(300,0),time.unix(300,0))==nil) {return}
    newer,known:=sources_newer(dependencies,output,folder)
    testing.expect(t,known && !newer)
    // The dependency list can still name the checkout before a move or its old symlink.
    newer,known=sources_newer(dependencies,output,project.path(folder,"elsewhere",allocator=context.temp_allocator))
    testing.expect(t,known && newer,"a list without this checkout cannot prove the tool is current")

    for file in ([]string{source,loaded}) {
        if !testing.expect(t,os.change_times(file,time.unix(300,0),time.unix(300,0))==nil) {return}
        newer,known=sources_newer(dependencies,output,folder)
        testing.expect(t,known && newer)
        if !testing.expect(t,os.change_times(file,time.unix(100,0),time.unix(100,0))==nil) {return}
    }
    if !testing.expect(t,os.change_times(imported_tests,time.unix(300,0),time.unix(300,0))==nil) {return}
    newer,known=sources_newer(dependencies,output,folder)
    testing.expect(t,known && !newer)
    if !testing.expect(t,os.remove(source)==nil) {return}
    newer,known=sources_newer(dependencies,output,folder)
    testing.expect(t,known && newer)
}

// The cap of each process of the compiler: half the memory of the machine
// within its bounds, or the GiB that MIRAI_COMPILER_MEMORY asks for.
@(test)
compiler_memory_is_half_the_machine_within_bounds_or_what_is_asked :: proc(t:^testing.T) {
    GIB :: u64(1)<<30
    Case :: struct {value:string,set:bool,ram:i64,bytes:u64,ok:bool}
    cases:=[?]Case{
        {"",false,32<<30,8*GIB,true},
        {"",false,12<<30,6*GIB,true},
        {"",false,6<<30,4*GIB,true},
        {"",false,0,8*GIB,true},
        {"0",true,32<<30,0,true},
        {"2.5",true,32<<30,GIB*5/2,true},
        {" 12 ",true,6<<30,12*GIB,true},
        {"x",true,32<<30,8*GIB,false},
        {"-1",true,32<<30,8*GIB,false},
        {"nan",true,32<<30,8*GIB,false},
    }
    for c in cases {
        bytes,ok:=compiler_memory_of(c.value,c.set,c.ram)
        testing.expectf(t,bytes==c.bytes && ok==c.ok,"%q with %d bytes of memory: %d %v",c.value,c.ram,bytes,ok)
    }
}

// A job runs one compiler per physical core, as many as the free memory
// holds, at least one, or the count MIRAI_COMPILERS asks for.
@(test)
compilers_at_once_follow_the_cores_and_the_memory_or_what_is_asked :: proc(t:^testing.T) {
    Case :: struct {value:string,set:bool,cores:int,available:i64,count:int,ok:bool}
    cases:=[?]Case{
        {"",false,8,64<<30,8,true},
        {"",false,8,5<<30,2,true},
        {"",false,8,1<<30,1,true},
        {"",false,8,0,8,true},
        {"",false,0,0,1,true},
        {"3",true,8,1<<30,3,true},
        {"0",true,8,64<<30,8,false},
        {"x",true,8,64<<30,8,false},
    }
    for c in cases {
        count,ok:=compilers_at_once_of(c.value,c.set,c.cores,c.available)
        testing.expectf(t,count==c.count && ok==c.ok,"%q with %d cores and %d bytes: %d %v",c.value,c.cores,c.available,count,ok)
    }
}

// The room of the compiles of libraries: a core each, MIRAI_COMPILERS or the
// physical ones, and the physical memory less the reserve as their budget.
@(test)
the_room_of_compiles_has_the_cores_and_the_memory_less_the_reserve :: proc(t:^testing.T) {
    GIB :: i64(1)<<30
    Case :: struct {value:string,set:bool,cores:int,total:i64,room:Compile_Room}
    cases:=[?]Case{
        {"",false,10,16*GIB,{cores=10,physical=10,budget=14*GIB}},
        {"",false,10,3*GIB,{cores=10,physical=10,budget=COMPILER_MEMORY_EACH}},
        {"",false,0,0,{cores=1,physical=1}},
        {"4",true,10,16*GIB,{cores=4,physical=10,budget=14*GIB}},
        {"0",true,10,16*GIB,{cores=10,physical=10,budget=14*GIB}},
        {"x",true,10,16*GIB,{cores=10,physical=10,budget=14*GIB}},
    }
    for c in cases {
        room:=compile_room_of(c.value,c.set,c.cores,c.total)
        testing.expectf(t,room==c.room,"%q, %d cores, %d bytes: %v",c.value,c.cores,c.total,room)
    }
    usage:=Compile_Usage{peak=GIB}
    testing.expect_value(t,compile_charge(usage,true),GIB)
    testing.expect_value(t,compile_charge(usage,false),i64(COMPILER_MEMORY_EACH))
    testing.expect_value(t,compile_charge({},true),i64(COMPILER_MEMORY_EACH))
}

// A compile starts while a core is free, the charges of those running and its
// own fit in the budget and the memory available holds its charge and that of
// those that hold nothing yet; one always runs, one that runs again alone runs with none beside
// it, and those behind one that waits pass it at most cores times.
@(test)
compiles_start_by_the_memory_they_are_expected_to_take :: proc(t:^testing.T) {
    GIB :: i64(1)<<30
    Case :: struct {
        name:string,
        room:Compile_Room,
        running:[]Compile_Held,
        charge,available:i64,
        head,alone:bool,
        admitted:bool,
        skips:int, // of the room after
    }
    cases:=[?]Case{
        {"one always runs",{cores=1,budget=GIB},nil,8*GIB,GIB,true,false,true,0},
        {"a core each",{cores=2,budget=64*GIB},{{GIB,GIB},{GIB,GIB}},GIB,64*GIB,true,false,false,0},
        {"within the budget",{cores=8,budget=6*GIB},{{2*GIB,2*GIB},{2*GIB,2*GIB}},2*GIB,64*GIB,true,false,true,0},
        {"past the budget",{cores=8,budget=6*GIB},{{2*GIB,2*GIB},{2*GIB,2*GIB}},3*GIB,64*GIB,true,false,false,0},
        {"one that holds nothing yet counts its charge",{cores=8},{{2*GIB,0}},2*GIB,6*GIB-1,true,false,false,0},
        {"what one holds is out of what is available",{cores=8},{{2*GIB,GIB/2}},2*GIB,4*GIB,true,false,true,0},
        {"its own charge fits in what is available",{cores=8},{{2*GIB,GIB}},2*GIB,4*GIB-1,true,false,false,0},
        {"unknown memory",{cores=8},{{2*GIB,0}},2*GIB,0,true,false,true,0},
        {"passes the head",{cores=4,skips=1},{{GIB,GIB}},GIB,64*GIB,false,false,true,2},
        {"passed the head enough",{cores=4,skips=4},{{GIB,GIB}},GIB,64*GIB,false,false,false,4},
        {"the head resets the passes",{cores=4,skips=3},{{GIB,GIB}},GIB,64*GIB,true,false,true,0},
        {"alone with nothing running",{cores=4,alone=true},nil,GIB,64*GIB,true,true,true,0},
        {"alone waits for the others",{cores=4,alone=true},{{GIB,GIB}},GIB,64*GIB,true,true,false,0},
        {"nothing beside one alone",{cores=4,alone=true},nil,GIB,64*GIB,true,false,false,0},
    }
    for c in cases {
        room:=c.room
        admitted:=compile_room_admits(&room,c.running,c.charge,c.available,c.head,c.alone)
        testing.expectf(t,admitted==c.admitted && room.skips==c.skips,"%s: %v, %d passes",c.name,admitted,room.skips)
    }
    room:=Compile_Room{cores=4,budget=8*GIB}
    compile_room_lower(&room)
    testing.expect(t,room.alone)
    testing.expect_value(t,room.budget,4*GIB)
    room.budget=COMPILER_MEMORY_EACH
    compile_room_lower(&room)
    testing.expect_value(t,room.budget,i64(COMPILER_MEMORY_EACH))
    testing.expect(t,compile_out_of_room(.Out_Of_Memory,1))
    testing.expect(t,compile_out_of_room(.Compile,6 when ODIN_OS!=.Windows else int(i32(-1073741819))))
    testing.expect(t,!compile_out_of_room(.Compile,1))
}

// A job that built removes the old files other jobs of its target left, but
// not those of a job whose process still runs, however long it takes.
@(test)
a_finished_job_leaves_the_files_of_a_job_that_still_runs :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"job-files")
    if folder=="" {return}
    job:=Job{work=folder,target=.Editor,prefix=fmt.tprintf("editor-2-%d",os.get_pid()),started=time.now()}
    job.result.status=.Built
    // Windows numbers processes by fours, and no system goes as far.
    running,ended:=fmt.tprintf("editor-1-%d.err",os.get_pid()),"editor-1-999999999.err"
    old:=time.time_add(job.started,-2*STALE_AFTER)
    for name in ([]string{running,ended}) {
        path:=fmt.tprintf("%s/%s",folder,name)
        testing.expect(t,os.write_entire_file(path,"")==nil && os.change_times(path,old,old)==nil)
    }
    job_files_remove(&job)
    testing.expect(t,os.exists(fmt.tprintf("%s/%s",folder,running)),"the files of a job that runs stay")
    testing.expect(t,!os.exists(fmt.tprintf("%s/%s",folder,ended)),"those of a job that ended go")
}

// One reading gives both identities of a build: the plain one, as without a
// masked folder, and the one that moves with a declaration under the masked
// folder but not with the name of a plugin library in its foreign imports.
@(test)
build_fingerprint_gives_the_masked_identity_in_the_same_reading :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"fingerprint_masked")
    if folder=="" {return}
    decl:=project.path(folder,"decl",allocator=context.temp_allocator)
    if !testing.expect(t,base.make_directory_all(decl)==nil) {return}
    source:=project.path(folder,"main.odin",allocator=context.temp_allocator)
    declared:=project.path(decl,"a.odin",allocator=context.temp_allocator)
    compiler:=project.path(folder,"compiler","odin",allocator=context.temp_allocator)
    if !testing.expect(t,os.write_entire_file(source,"package main")==nil) {return}
    Identity :: struct {plain,masked:u64}
    identity :: proc(folder,compiler,decl,source,declared,text:string) -> (got:Identity,ok:bool) {
        if os.write_entire_file(declared,text)!=nil {return}
        got.plain,_=fingerprint(folder,compiler,nil,{source,declared},masked=decl,masked_hash=&got.masked)
        alone,_:=fingerprint(folder,compiler,nil,{source,declared})
        return got,alone==got.plain
    }
    Case :: struct {name,text:string,plain,masked:bool}
    cases:=[]Case{
        {"another name of the library it links",`package a
foreign import __mirai "../lib/plugin-a-runtime-minimal-11111111.lib"
`,true,false},
        {"another declaration",`package a
foreign import __mirai "../lib/plugin-a-runtime-minimal-11111111.lib"
value :: 2
`,true,true},
    }
    first,ok:=identity(folder,compiler,decl,source,declared,`package a
foreign import __mirai "../lib/plugin-a-runtime-minimal-8ed57662.lib"
`)
    if !testing.expect(t,ok,"the plain identity is the one without a masked folder") {return}
    testing.expect(t,first.plain!=first.masked)
    previous:=first
    for c in cases {
        got,same:=identity(folder,compiler,decl,source,declared,c.text)
        testing.expectf(t,same,"%s: the plain identity is the one without a masked folder",c.name)
        testing.expectf(t,(got.plain!=previous.plain)==c.plain,"%s: the plain identity moves: %v",c.name,c.plain)
        testing.expectf(t,(got.masked!=previous.masked)==c.masked,"%s: the masked identity moves: %v",c.name,c.masked)
        previous=got
    }
}

// What a compile took reads back as it was written; a file that is not three
// counts reads as nothing.
@(test)
the_usage_of_a_compile_reads_back_and_a_damaged_one_reads_as_none :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"compile-usage")
    if folder=="" {return}
    stamp:=project.path(folder,"plugin-fog-editor-none.stamp",allocator=context.temp_allocator)
    file:=compile_usage_file(stamp)
    testing.expect_value(t,file,project.path(folder,"plugin-fog-editor-none.usage",allocator=context.temp_allocator))
    usage:=Compile_Usage{wall=1600*time.Millisecond,cpu=2100*time.Millisecond,peak=900<<20}
    compile_usage_write(file,usage)
    read,ok:=compile_usage_read(file)
    testing.expect(t,ok)
    testing.expect_value(t,read,usage)
    for text in ([]string{"","1 2","1 2 3 4","1 -2 3","a b c","99999999999999999999 1 1"}) {
        if !testing.expect(t,os.write_entire_file(file,text)==nil) {return}
        _,damaged_ok:=compile_usage_read(file)
        testing.expectf(t,!damaged_ok,"%q reads as a usage",text)
    }
}

// The line of a build says the time at each number of compilers at once and
// its longest compile; none is said for a build that compiled nothing.
@(test)
the_summary_of_the_compilers_says_the_time_at_each_count_and_the_longest :: proc(t:^testing.T) {
    testing.expect_value(t,compile_summary_text({},context.temp_allocator),"")
    s:Compile_Summary
    s.count,s.cpu,s.peak=3,9*time.Second,3<<29
    s.at[1],s.at[4],s.at[COMPILES_COUNTED]=2*time.Second,1500*time.Millisecond,time.Second
    s.at[2]=10*time.Millisecond
    s.longest,s.longest_name=4800*time.Millisecond,"plugin-physics-runtime-none"
    testing.expect_value(t,compile_summary_text(s,context.temp_allocator),
        "3 compiles, 9.0 s of processor, peak 1.5 GiB; at once 1: 2.0 s, 4: 1.5 s, 32+: 1.0 s; longest plugin-physics-runtime-none 4.8 s")
}

// A source whose size, time and inode are those of its row in the hashes kept
// under the root is not read again: the fingerprint keeps its hash. Another
// time reads it; one written within the settling window keeps no row.
@(test)
build_fingerprint_takes_the_hash_of_an_unchanged_source_from_its_stat_row :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"fingerprint-rows")
    if folder=="" {return}
    source:=project.path(folder,"code","main.odin",allocator=context.temp_allocator)
    compiler:=project.path(folder,"compiler","odin",allocator=context.temp_allocator)
    if !testing.expect(t,base.make_directory_all(os.dir(source))==nil && os.write_entire_file(source,"package main // a")==nil) {return}
    fresh,_:=fingerprint(folder,compiler,nil,{source})
    testing.expect(t,!os.exists(source_hashes_file(folder)),"a source written now keeps no row")
    old:=time.time_add(time.now(),-time.Minute)
    if !testing.expect(t,os.change_times(source,old,old)==nil) {return}
    first,_:=fingerprint(folder,compiler,nil,{source})
    testing.expect_value(t,first,fresh)
    testing.expect(t,os.exists(source_hashes_file(folder)),"a settled source keeps its row")
    // The same size, time and inode: its row stands, and the text is not read.
    file,error:=os.open(source,{.Write})
    if !testing.expect(t,error==nil) {return}
    _,_=os.write_string(file,"package main // b")
    os.close(file)
    if !testing.expect(t,os.change_times(source,old,old)==nil) {return}
    kept,_:=fingerprint(folder,compiler,nil,{source})
    testing.expect_value(t,kept,first)
    later:=time.time_add(old,time.Second)
    if !testing.expect(t,os.change_times(source,later,later)==nil) {return}
    read,_:=fingerprint(folder,compiler,nil,{source})
    testing.expect(t,read!=first,"another time reads the text again")
}
