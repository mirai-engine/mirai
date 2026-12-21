package main

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:cook/build"
import "mirai:cook/shaders"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/subprocess"

@(test)
windowed_host_tests_run_on_the_main_thread_on_macos :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=base.test_folder(t,"test-host-video")
    if root=="" {return}
    for c in ([]struct{pkg:string,gpu,override,want:bool}{
        {"host",true,false,ODIN_OS==.Darwin},
        {"host",false,false,false},
        {"host",true,true,false},
        {"render",true,false,false},
    }) {
        flags:[]string
        if c.override {flags=[]string{"-define:ODIN_TEST_INLINE=false"}}
        result:=test_flags(root,{folder=join(root,c.pkg),gpu=c.gpu},false,flags)
        testing.expect_value(t,slice.contains(result,"-define:ODIN_TEST_INLINE=true"),c.want)
        testing.expect_value(t,slice.contains(result,"-define:ODIN_TEST_INLINE=false"),c.override)
    }
}

@(test)
checkout_sources_include_new_packages_and_skip_ignored_and_deleted_files :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=base.test_folder(t,"checkout-sources")
    if root=="" {return}
    testing.expect(t,os.write_entire_file(join(root,".gitignore"),"ignored/\n")==nil)
    for path in ([]string{"old/a.odin","old/deleted.odin","new/b.odin","ignored/c.odin"}) {
        file:=join(root,path)
        testing.expect(t,base.make_directory_all(os.dir(file))==nil)
        testing.expect(t,os.write_entire_file(file,"package example\n")==nil)
    }
    for command in ([][]string{{"git","init","-q"},{"git","add","old"}}) {
        state,_,err,error:=subprocess.exec({working_dir=root,command=command},context.temp_allocator)
        if !testing.expect(t,error==nil && state.exit_code==0,string(err)) {return}
    }
    testing.expect(t,os.remove(join(root,"old/deleted.odin"))==nil)
    paths,ok:=checkout_sources(root)
    testing.expect(t,ok && len(paths)==2)
    testing.expect(t,slice.contains(paths,"old/a.odin"))
    testing.expect(t,slice.contains(paths,"new/b.odin"))
}

// A benchmark is a define of a name with BENCH that is not off; it runs alone.
@(test)
a_benchmark_is_a_define_with_bench_that_is_on :: proc(t:^testing.T) {
    testing.expect(t,benchmark_asked({"-define:GI_BENCHMARK=true"}))
    testing.expect(t,benchmark_asked({"--release","-define:ANIM_BUDGET_BENCH_REPEATS=10"}))
    testing.expect(t,!benchmark_asked({"-define:API_BENCH=false"}))
    testing.expect(t,!benchmark_asked({"-define:COOK_BENCH=0"}))
    testing.expect(t,!benchmark_asked({"-define:ODIN_TEST_THREADS=1","-collection:bench=x"}))
}

// A check for another system generates that system's shaders too.
@(test)
a_check_for_another_system_generates_its_backend_with_the_host_one :: proc(t:^testing.T) {
    testing.expect_value(t,target_backends({"-vet"}),shaders.Backends{shaders.HOST_BACKEND})
    testing.expect_value(t,target_backends({"-target:darwin_arm64"}),shaders.Backends{shaders.HOST_BACKEND,.Metal})
    testing.expect_value(t,target_backends({"-target:linux_amd64"}),shaders.Backends{shaders.HOST_BACKEND,.Vulkan})
}

// The tests of a source are the procedures marked test, in any of the
// forms of an attribute, on their line or above it; not what a string or a
// comment holds.
@(test)
the_tests_of_a_source_are_its_procedures_marked_test :: proc(t:^testing.T) {
    text:=`package x

@(test)
first :: proc(t:^testing.T) {}

@test second :: proc(t:^testing.T) {}

@(private="file", test)
// a comment between
third :: proc(t:^testing.T) {}

@(private)
helper :: proc() {}

@(test)
Not_A_Proc :: struct {}

fourth :: proc() {}

quoted :: "@(test) in_a_string :: proc() {}"
/* @(test)
in_a_comment :: proc() {} */
`
    names:=test_procedures(text,context.temp_allocator)
    testing.expect_value(t,len(names),3)
    if len(names)==3 {
        testing.expect_value(t,names[0],"first")
        testing.expect_value(t,names[1],"second")
        testing.expect_value(t,names[2],"third")
    }
}

// A source builds for the system its name or its #+build lines say.
@(test)
a_source_builds_for_the_system_its_name_and_build_lines_say :: proc(t:^testing.T) {
    sample :: "package x\n@(test) check :: proc() {}"
    testing.expect(t,native_test_file("relink_windows_test.odin",sample,.Windows))
    testing.expect(t,!native_test_file("relink_windows_test.odin",sample,.Darwin))
    testing.expect(t,!native_test_file("helper_windows_test.odin","package x",.Windows))
    testing.expect(t,native_test_file("x_test.odin","#+build !linux\n"+sample,.Darwin))
    testing.expect(t,source_for_system("x_windows_test.odin","package x",.Windows))
    testing.expect(t,!source_for_system("x_windows_test.odin","package x",.Linux))
    testing.expect(t,!source_for_system("x_darwin.odin","package x",.Windows))
    testing.expect(t,source_for_system("x_render.odin","package x",.Linux))
    testing.expect(t,!source_for_system("x.odin","#+build !windows\npackage x",.Windows))
    testing.expect(t,source_for_system("x.odin","#+build !windows\npackage x",.Darwin))
    testing.expect(t,source_for_system("x.odin","#+build linux, darwin\n#+private\npackage x",.Darwin))
    testing.expect(t,!source_for_system("x.odin","#+build linux, darwin\npackage x",.Windows))
    testing.expect(t,source_for_system("x.odin","#+build windows amd64\npackage x",.Windows))
}

// The tests of this package are listed from its sources, all of them or those of some files.
@(test)
the_tests_of_a_package_are_listed_without_compiling :: proc(t:^testing.T) {
    declared:=test_declared(#directory,allocator=context.temp_allocator)
    found:=false
    for test in declared {
        if test.name=="a_benchmark_is_a_define_with_bench_that_is_on" {found=test.file=="test_test.odin" && test.here}
        // Declared in a string of a test above.
        testing.expect(t,test.name!="first")
    }
    testing.expect(t,found)
    files:=[]string{"deps_test.odin","shell_test.odin"}
    of_files:=test_declared(#directory,files,allocator=context.temp_allocator)
    seen:[2]bool
    for test in of_files {
        at,among:=slice.linear_search(files,test.file)
        if testing.expectf(t,among,"%s is of %s",test.name,test.file) {seen[at]=true}
    }
    testing.expect(t,seen==[2]bool{true,true})
}

// A test reaches the device of the GPU tests when its procedure names the
// shared device or makes one, itself or through the declarations of the test
// files of its package; what a comment, a string, a member of something else
// or a file that is no test says is no reach.
@(test)
the_tests_that_reach_the_gpu_device_are_told_from_the_sources :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    folder:=base.test_folder(t,"test-device")
    if folder=="" {return}
    sources:=[?][2]string{
        {"fixture_test.odin",`package x

Fixture :: struct {device:rawptr}

fixture_init :: proc(t:^testing.T,f:^Fixture) -> bool {
    f.device=shared_device.take_or_skip(t)
    return f.device!=nil
}

@(deferred_out=scene_end)
scene_begin :: proc(
    t:^testing.T,
    f:^Fixture,
) -> bool {
    return fixture_init(t,f)
}

CASES :: [?]proc(t:^testing.T,f:^Fixture) -> bool{scene_begin}
`},
        {"gpu_test.odin",`package x

@(test)
through_two_helpers :: proc(t:^testing.T) {
    f:Fixture
    if !scene_begin(t,&f) {return}
}

@(test)
through_a_table :: proc(t:^testing.T) {
    for c in CASES {c(t,nil)}
}

when #config(X_BENCH,false) {
@(test)
inside_a_when :: proc(t:^testing.T) {
    device,_:=rhi.device_create({})
}
}
`},
        {"app.odin",`package x

app_start :: proc(gpu:bool) {
    if gpu {device,_:=rhi.device_create({})}
}
`},
        {"cpu_test.odin",`package x

// shared_device.take_or_skip is not taken here.
@(test)
names_it_in_words_only :: proc(t:^testing.T) {
    text:="rhi.device_create and fixture_init"
    testing.expect(t,table.fixture_init==nil && other.device_create==nil)
}

@(test)
starts_a_program_without_a_device :: proc(t:^testing.T) {
    app_start(false)
}
`},
    }
    for source in sources {testing.expect(t,os.write_entire_file(join(folder,source[0]),source[1])==nil)}
    declared:=test_declared(folder,device=true)
    testing.expect_value(t,len(declared),5)
    for test in declared {
        testing.expectf(t,test.device==(test.file=="gpu_test.odin"),"%s of %s: device %v",test.name,test.file,test.device)
    }
    for test in test_declared(folder) {testing.expectf(t,!test.device,"%s is told without being asked",test.name)}
}

// A package with no test to run is left out before anything is built, and is
// no error: it declares none, or --no-gpu leaves none. A name asked of it is
// still a wrong name.
@(test)
a_package_with_no_test_to_run_is_not_built :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=base.test_folder(t,"test-nothing")
    if root=="" {return}
    sources:=[?][3]string{
        {"empty","empty.odin","package empty\n\nvalue :: proc() -> int {return 1}\n"},
        {"cpu","cpu_test.odin","package cpu\n\n@(test)\nadds :: proc(t:^testing.T) {}\n"},
        {"gpu","gpu_test.odin","package gpu\n\n@(test)\ndraws :: proc(t:^testing.T) {device:=shared_device.take_or_skip(t)}\n"},
    }
    for source in sources {
        testing.expect(t,base.make_directory_all(join(root,source[0]))==nil)
        testing.expect(t,os.write_entire_file(join(root,source[0],source[1]),source[2])==nil)
    }
    cases:=[?]struct{folder,name:string,no_gpu,ok,nothing:bool}{
        {"empty","",false,true,true},
        {"empty","adds",false,false,false},
        {"cpu","",false,true,false},
        {"cpu","",true,true,false},
        {"gpu","",false,true,false},
        {"gpu","",true,true,true},
    }
    for c in cases {
        packages:=[1]Test_Package{{path=c.folder,folder=join(root,c.folder)}}
        if c.name!="" {append(&packages[0].names,c.name)}
        ok:=test_names_check(root,packages[:],false,c.no_gpu)
        testing.expectf(t,ok==c.ok,"%v: ok %v",c,ok)
        if ok {testing.expectf(t,packages[0].nothing==c.nothing,"%v: nothing %v",c,packages[0].nothing)}
    }
}

// A name that is not there gets the ones that share its words or most of its letters.
@(test)
a_missing_name_gets_the_similar_ones :: proc(t:^testing.T) {
    names:=[]string{"a_benchmark_is_a_define_with_bench_that_is_on","the_tests_of_a_source_are_its_procedures_marked_test","render_judge_finds_the_regressions"}
    similar:=test_similar("benchmark_define",names,context.temp_allocator)
    testing.expect(t,len(similar)>0 && similar[0]==names[0],"a shared word")
    similar=test_similar("render_judge_finds_the_regresions",names,context.temp_allocator)
    testing.expect(t,len(similar)>0 && similar[0]==names[2],"a typo")
    testing.expect_value(t,len(test_similar("zzz",names,context.temp_allocator)),0)
}

@(test)
failed_names_outlive_the_project_test_job :: proc(t:^testing.T) {
    output:=[4]u8{'p','.','x','1'}
    failed:=test_failed_bare({string(output[:])})
    output[2]='z'
    testing.expectf(t,slice.equal(failed,[]string{"x1"}),"%v",failed)
}

// --failed keeps what failed before and did not run now, and what failed now.
@(test)
the_failed_tests_are_those_of_before_that_did_not_run_and_those_that_failed_now :: proc(t:^testing.T) {
    merged:=test_failed_merge({"a","b","c"},{"b","c"},{"c","d"},context.temp_allocator)
    testing.expectf(t,slice.equal(merged[:],[]string{"a","c","d"}),"%v",merged[:])
    merged=test_failed_merge({"a","b"},{},{"c"},context.temp_allocator)
    testing.expectf(t,slice.equal(merged[:],[]string{"c"}),"%v",merged[:])
}

// A package is found relative to the working folder before the engine.
@(test)
a_package_is_found_relative_to_the_working_folder :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    folder:=project.path_absolute(fmt.tprintf("mirai-package-%d",os.get_pid()),context.temp_allocator)
    testing.expect(t,base.make_directory_all(folder)==nil)
    defer os.remove_all(folder)
    testing.expect(t,os.write_entire_file(fmt.tprintf("%s/a.odin",folder),`package a`)==nil)
    testing.expect_value(t,package_folder("/nowhere",os.base(folder)),folder)
}

@(test)
test_subtrees_select_each_package_once_in_folder_order :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=base.test_folder(t,"test-subtrees")
    if root=="" {return}
    for file in ([]string{
        "root_test.odin","src/z/z_test.odin","src/a/sub/first_test.odin",
        "src/a/sub/second_test.odin","src/a/a_test.odin","empty/main.odin",
        "src/.git/x_test.odin","src/a/.mirai/x_test.odin","src/.cache/x_test.odin",
        "src/bin/x_test.odin","src/assets/x_test.odin","src/shaders/build/x_test.odin",
        "src/cook/build/x_test.odin","src/plain.odin",
    }) {
        path:=project.path(root,file)
        testing.expect(t,base.make_directory_all(os.dir(path))==nil)
        testing.expect(t,os.write_entire_file(path,"package example\n")==nil)
    }
    src:=[]string{"src/a","src/a/sub","src/cook/build","src/z"}
    all:=[]string{"","src/a","src/a/sub","src/cook/build","src/z"}
    absolute:=project.path(root,"src/a/...")
    cases:=[?]struct{args,want:[]string,problem:string}{
        {{"src/..."},src,""},
        {{absolute},{"src/a","src/a/sub"},""},
        {{"src/z","src/...",absolute,"src/a","src/..."},src,""},
        {{"..."},all,""},
        {{"./..."},all,""},
        {{"missing/..."},{},"not an existing directory"},
        {{"empty/main.odin/..."},{},"not an existing directory"},
        {{"src/...","empty/..."},{},"no packages with *_test.odin"},
        {{"src\x00/..."},{},"invalid subtree"},
    }
    for c in cases {
        asked:=make([dynamic]Test_Package)
        for arg in c.args {testing.expect(t,test_package_take(root,arg,&asked))}
        packages,problem:=test_packages_expand(root,root,asked,false)
        if c.problem!="" {
            testing.expectf(t,strings.contains(problem,c.problem),"%v: %s",c.args,problem)
            continue
        }
        if !testing.expectf(t,problem=="" && len(packages)==len(c.want),"%v: %s %v",c.args,problem,packages) {continue}
        for p,i in packages {testing.expect_value(t,p.folder,project.path(root,c.want[i]))}
    }
    source:="package example\n@(test)\nchosen :: proc(t:^testing.T) {}\n"
    testing.expect(t,os.write_entire_file(project.path(root,"src/a/a_test.odin"),source)==nil)
    for failed_only in ([]bool{false,true}) {
        asked:=make([dynamic]Test_Package)
        testing.expect(t,test_package_take(root,"src/a",&asked))
        append(&asked[0].names,"chosen")
        testing.expect(t,test_package_take(root,"src/a/...",&asked))
        packages,problem:=test_packages_expand(root,project.path(root,"empty"),asked,failed_only)
        if testing.expect(t,problem=="" && len(packages)==2) {
            testing.expect(t,test_names_check(root,packages[:],failed_only,false))
            testing.expect_value(t,len(packages[0].names),failed_only?1:0)
        }
    }
    testing.expect(t,os.write_entire_file(project.path(root,"src/a/empty_test.odin"),"package example\n")==nil)
    for filter in ([]string{"missing_test","a_test.odin","empty_test.odin","missing_test.odin"}) {
        for subtree_first in ([]bool{false,true}) {
            asked:=make([dynamic]Test_Package)
            if subtree_first {testing.expect(t,test_package_take(root,"src/...",&asked))}
            testing.expect(t,test_package_take(root,"src/a",&asked))
            explicit:=&asked[len(asked)-1]
            if strings.has_suffix(filter,".odin") {append(&explicit.files,filter)} else {append(&explicit.names,filter)}
            if !subtree_first {testing.expect(t,test_package_take(root,"src/...",&asked))}
            packages,problem:=test_packages_expand(root,root,asked,false)
            if !testing.expect(t,problem=="" && len(packages)==len(src)) {continue}
            valid:=test_names_check(root,packages[:],false,false)
            testing.expectf(t,valid==(filter=="a_test.odin"),"%s, subtree first %v",filter,subtree_first)
            if valid {testing.expect(t,len(packages[0].names)==0 && !packages[0].nothing)}
        }
    }
}

// Every worktree of a repository shares one GPU test pipeline store under the
// main checkout's cache folder.
@(test)
gpu_tests_share_one_pipeline_store_across_worktrees :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    folder:=base.test_folder(t,"test-pipelines")
    if folder=="" {return}
    main:=project.path(folder,"main")
    tree:=project.path(main,".git","worktrees","side")
    side:=project.path(folder,"side")
    testing.expect(t,base.make_directory_all(tree)==nil && base.make_directory_all(side)==nil)
    testing.expect(t,os.write_entire_file(project.path(tree,"commondir"),"../..\n")==nil)
    testing.expect(t,os.write_entire_file(project.path(side,".git"),fmt.tprintf("gitdir: %s\n",tree))==nil)
    expected:=project.path(main,".mirai","cache","tests",project.TEST_PIPELINES_FILE)
    testing.expect_value(t,test_pipelines_path(main),expected)
    testing.expect_value(t,test_pipelines_path(side),expected)
}

// Passing output with only the runner's info banner condenses to one line;
// any warning, leak, error or missing-test notice preserves full output.
@(test)
passing_test_output_condenses_unless_it_has_warnings_or_leaks :: proc(t:^testing.T) {
    clean:=[]string{
        "[INFO ] --- [2026-12-15 10:00:00] Starting test runner with 4 threads.",
        "[INFO ] --- [2026-12-15 10:00:00] The random seed sent to every test is: 42.",
        "[INFO ] --- [2026-12-15 10:00:00] Memory tracking is enabled.",
        "[INFO ] --- [2026-12-15 10:00:00] < Final Mem/ Total Mem> < Peak Mem> (#Free/Alloc) :: [test.name]",
        "[WARN ] --- [2026-12-15 10:00:00] [hierarchy.odin:166:hierarchy_place()] expected cycle warning",
        "Finished 3 tests in 12.5ms. All tests were successful.",
    }
    testing.expect(t,!test_output_has_issue(clean))
    testing.expect_value(t,test_pass_summary("core",clean,{total=3,passed=3},15*time.Millisecond,context.temp_allocator),"core: Finished 3 tests in 12.5ms. All tests were successful.")

    batched:=[]string{
        "Finished 2 tests in 5ms. All tests were successful.",
        "Finished 1 test in 3ms. All tests were successful.",
    }
    testing.expect_value(t,test_pass_summary("core",batched,{total=3,passed=3},250*time.Millisecond,context.temp_allocator),"core: Finished 3 tests in 0.25s. All tests were successful.")

    issues:=[]string{
        "        +++ leak 64B @ 0x1 [foo_test.odin:10:foo()]",
        "        +++ bad free @ 0x2 [foo_test.odin:11:foo()]",
        "[ERROR] --- [2026-12-15 10:00:00] expected true",
        "[FATAL] --- [2026-12-15 10:00:00] crash",
        "No tests to run.",
        "foo_test.odin(12:5) Assertion Failure",
    }
    for line in issues {
        testing.expectf(t,test_output_has_issue({line}),"issue line not detected: %q",line)
    }
}
