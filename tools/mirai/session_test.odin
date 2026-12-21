package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"
import ka "mirai:cook/kai"
import "mirai:cook/workspace"
import "mirai:editor/api"
import "mirai:std/serial"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/subprocess"
import "mirai:store"

// A headless session, of a copy or not, opens its API on a free port, never the default one of
// the user's editor, unless the arguments name a port or no API.
@(test)
a_session_leaves_the_default_api_port_to_the_users_editor :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    testing.expect(t,slice.equal(session_api_args({"--frames","5"}),[]string{"--frames","5","--api-port","0"}))
    testing.expect(t,slice.equal(session_api_args({}),[]string{"--api-port","0"}))
    testing.expect(t,slice.equal(session_api_args({"--api-port","7957"}),[]string{"--api-port","7957"}))
    testing.expect(t,slice.equal(session_api_args({"--no-api"}),[]string{"--no-api"}))
}

// start and restart take the mode, the flags of their own and, for the
// editor, everything else in order.
@(test)
session_options_take_their_flags_and_leave_the_rest_to_the_editor :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    options,problem:=session_options({"--release","--force","--copy","--timeout","30","--frames","5","--dev"})
    testing.expect_value(t,problem,"")
    testing.expect_value(t,options.mode,Build_Mode.Release)
    testing.expect(t,options.force && options.copy && !options.no_build && !options.orphans)
    testing.expect_value(t,options.timeout,30)
    testing.expect(t,slice.equal(options.editor_args,[]string{"--frames","5","--dev"}),"--dev is no flag of theirs: it goes to the editor")
    options,problem=session_options({})
    testing.expect_value(t,problem,"")
    testing.expect(t,options.mode==.Dev,"dev unless --release is asked for")
    testing.expect_value(t,options.timeout,180)
    testing.expect_value(t,len(options.editor_args),0)
    // --size is what the view renders: the window is the session's to choose.
    options,problem=session_options({"--size","1920x1080"})
    testing.expect(t,problem=="" && options.size==[2]int{1920,1080} &&
        slice.equal(options.editor_args,[]string{"--native-resolution"}),problem)
    options,problem=session_options({"--native-resolution","--size","1440x900"})
    testing.expect(t,problem=="" && len(options.editor_args)==1,problem)
    options,problem=session_options({"--size","1440x900","--no-native-resolution"})
    testing.expect(t,problem=="" && len(options.editor_args)==0,problem)
    _,problem=session_options({"--size","1440x900","--no-native-resolution","--native-resolution"})
    testing.expect(t,problem!="")
    // A render scale chooses the resolution itself: the view spans --size.
    options,problem=session_options({"--size","1440x900","--render-scale","67"})
    testing.expect(t,problem=="" && slice.equal(options.editor_args,[]string{"--render-scale","67"}),problem)
    for wrong in ([][]string{{"--size","1920"},{"--size","10x10"},{"--size","1920x1080","--width","800"}}) {
        _,problem=session_options(wrong)
        testing.expectf(t,problem!="","%v is refused",wrong)
    }
}

// Every command that builds or picks engine binaries takes its mode from
// build_mode_take (session through session_options): dev unless --release.
@(test)
build_mode_is_dev_unless_release_is_asked_for :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    Case :: struct {args:[]string,mode:Build_Mode}
    cases:=[]Case{{{"demo"},.Dev},{{"demo","--release"},.Release},{{"--release","demo"},.Release}}
    for c in cases {
        mode,rest:=build_mode_take(c.args)
        testing.expectf(t,mode==c.mode && slice.equal(rest,[]string{"demo"}),"build_mode_take %v: %v %v",c.args,mode,rest)
        options,problem:=session_options(c.args)
        testing.expectf(t,problem=="" && options.mode==c.mode,"session_options %v: %v %q",c.args,options.mode,problem)
    }
}

@(test)
session_options_refuse_a_timeout_that_is_no_number :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    for args in ([][]string{{"--timeout"},{"--timeout","0"},{"--timeout","x"}}) {
        _,problem:=session_options(args)
        testing.expectf(t,problem!="","%v is refused",args)
    }
}

// The project comes from --project, relative to where the program runs when
// it is not absolute; --headless says it has no window. The first argument
// may be the program or not, as each system gives them.
@(test)
an_engine_program_names_its_project_and_whether_it_has_a_window :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:="C:/m" when ODIN_OS==.Windows else "/m"
    folder,headless:=engine_arguments({"mirai-editor","--project",fmt.tprintf("%s/demo/",root),"--headless","--frames","3"},"")
    testing.expect_value(t,folder,fmt.tprintf("%s/demo",root))
    testing.expect(t,headless)
    folder,headless=engine_arguments({"--project","demo"},root)
    testing.expect_value(t,folder,fmt.tprintf("%s/demo",root))
    testing.expect(t,!headless)
    folder,headless=engine_arguments({"mirai-editor","--launcher","--project"},root)
    testing.expect_value(t,folder,"")
    testing.expect(t,!headless)
}

// A session is a headless editor that the port file and the record of its
// project name; one the port file names otherwise is reachable, and an
// editor it does not name is an orphan, with a window or without.
@(test)
an_engine_program_is_told_by_the_files_of_its_project :: proc(t:^testing.T) {
    editor:="C:/m/.mirai/engine/dev/mirai-editor.exe" when ODIN_OS==.Windows else "/m/.mirai/engine/dev/mirai-editor"
    player:="C:/m/.mirai/engine/dev/mirai-player.exe" when ODIN_OS==.Windows else "/m/.mirai/engine/dev/mirai-player"
    headless:=Engine_Process{pid=10,program=editor,project="/p",headless=true,read=true}
    window:=Engine_Process{pid=20,program=editor,project="/p",read=true}
    testing.expect_value(t,engine_role(headless,10,10),Engine_Role.Session)
    testing.expect_value(t,engine_role(headless,10,0),Engine_Role.Reachable)
    testing.expect_value(t,engine_role(headless,10,99),Engine_Role.Reachable)
    testing.expect_value(t,engine_role(window,20,20),Engine_Role.Reachable)
    testing.expect_value(t,engine_role(headless,11,10),Engine_Role.Orphan)
    testing.expect_value(t,engine_role(window,0,0),Engine_Role.Orphan)
    testing.expect_value(t,engine_role({pid=30,program=player,project="/p",read=true},0,0),Engine_Role.Program)
    testing.expect_value(t,engine_role({pid=40,program=editor},40,40),Engine_Role.Unknown)
}

// The role reads <project>/.mirai/api.json and session.json; the record
// keeps the mode and the arguments restart repeats.
@(test)
the_role_and_the_record_come_from_the_files_of_the_project :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    folder:=base.test_folder(t,"session")
    if folder=="" {return}
    testing.expect(t,base.make_directory_all(project.path(folder,".mirai"))==nil)
    pid:=os.get_pid()
    testing.expect(t,os.write_entire_file(project.path(folder,".mirai","api.json"),fmt.tprintf(`{{"port":7999,"pid":%d,"manual":true}}`,pid))==nil)
    editor:=Engine_Process{pid=pid,program="mirai-editor",project=folder,headless=true,read=true}
    testing.expect_value(t,engine_process_role(editor),Engine_Role.Reachable)
    testing.expect(t,os.write_entire_file(project.path(folder,".mirai",SESSION_FILE),fmt.tprintf(`{{"pid":%d,"args":["--frames","2"]}}`,pid))==nil)
    testing.expect_value(t,engine_process_role(editor),Engine_Role.Session)
    other:=editor
    other.pid=pid+1
    testing.expect_value(t,engine_process_role(other),Engine_Role.Orphan)
    record,found:=session_record(folder)
    testing.expect(t,found)
    testing.expect(t,slice.equal(record.args,[]string{"--frames","2"}))
    file,alive:=session_find(folder)
    testing.expect(t,alive && file.port==7999 && file.manual,"this process is the one the port file names")
}

// A session is an orphan of its owner once the process it was opened from
// ended, and never while its owner is unknown. The owner is an ancestor of
// the command that is no launcher, and the record of the project keeps it.
@(test)
a_session_is_an_orphan_once_its_owner_ended :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    state,_,_,error:=subprocess.exec({command={"git","--version"}},context.temp_allocator)
    testing.expect(t,error==nil && state.exited,"a process that ended")
    Case :: struct {name:string,owner:int,gone:bool}
    cases:=[]Case{
        {"its owner ended",state.pid,true},
        {"its owner runs",os.get_pid(),false},
        {"its owner is unknown",0,false},
    }
    for c in cases {testing.expectf(t,session_owner_gone({owner=c.owner})==c.gone,"%s",c.name)}
    owner:=session_owner()
    lineage:=workspace.process_lineage()
    // A container may have only launchers above this test. The test executable
    // itself is a known non-launcher when it is the parent of a session.
    testing.expect_value(t,session_owner_of({}),0)
    testing.expect_value(t,session_owner_of({os.get_pid()}),os.get_pid())
    launchers:=SESSION_LAUNCHERS
    expected:=0
    for pid in lineage[1:] {
        info,error:=os.process_info_by_pid(pid,{.Executable_Path},context.temp_allocator)
        if !testing.expect(t,error==nil && info.executable_path!="") {return}
        if slice.contains(launchers[:],strings.to_lower(filepath.stem(info.executable_path))) {continue}
        expected=pid
        break
    }
    testing.expect_value(t,owner,expected)
    folder:=base.test_folder(t,"session")
    if folder=="" {return}
    testing.expect(t,base.make_directory_all(project.path(folder,".mirai"))==nil)
    testing.expect(t,os.write_entire_file(project.path(folder,".mirai",SESSION_FILE),fmt.tprintf(`{{"pid":%d,"args":[],"owner":%d}}`,os.get_pid(),state.pid))==nil)
    record,found:=session_record(folder)
    testing.expect(t,found && record.owner==state.pid && session_owner_gone(record),"the record keeps its owner")
}

@(test)
a_path_is_inside_a_folder_only_past_a_separator :: proc(t:^testing.T) {
    testing.expect(t,path_inside("/a/b/c","/a/b"))
    testing.expect(t,path_inside("/a/b/c","/a/b/"))
    testing.expect(t,!path_inside("/a/b","/a/b"))
    testing.expect(t,!path_inside("/a/bc","/a/b"))
    testing.expect(t,!path_inside("/a/b/c",""))
    when ODIN_OS==.Windows {
        testing.expect(t,path_inside(`C:\M\.mirai\engine\dev\mirai-editor.exe`,"c:/m/.mirai/engine"))
    }
}

// A copy for a session takes the sources, the assets, the list of its packages, the caches, the
// shader generation (which it opens with --no-build) and what the builds of the project left, naming the copy where they name the project, so its build keeps
// the libraries its sources still give; never the files of the editor that holds the project, nor
// its locks. Stop knows it by its place.
@(test)
a_session_copy_takes_the_project_its_caches_and_its_builds_without_the_files_of_its_editor :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    folder:=base.test_folder(t,"copy")
    if folder=="" {return}
    library:=fmt.tprintf(".mirai/%s",project.library_file("editor"))
    kept:=[]string{project.PROJECT_FILE,"assets/scenes/main.scene","game/game.odin","assets/props/art.fbx",
        ".mirai/cache/registry/index",".mirai/thumbs/main.png",".mirai/gen/editor/world.odin",library,
        ".mirai/plugins/lib/libgame-minimal-1.dylib",".mirai/build/o/editor-1/editor.o",
        ".mirai/shader-cache/generation.json",".mirai/shaders/manifest.json",".mirai/shaders/mirai_ddc_0123.frag.metal"}
    left:=[]string{".git/HEAD",".mirai/api.json",".mirai/session.json",".mirai/session.lock",
        ".mirai/shader-cache/bindings.lock",".mirai/session.log",".mirai/editor-live-12-0.dll",".mirai/tmp/probe.scene",".mirai/cache/textures.lock",
        ".mirai/build-turn.lock",".mirai/build-turn.lock.owner",".mirai/plugins/minimal/build.lock"}
    for files in ([][]string{kept,left}) {
        for file in files {
            path:=project.path(folder,file)
            testing.expect(t,base.make_directory_all(os.dir(path))==nil)
            testing.expect(t,os.write_entire_file(path,file)==nil)
        }
    }
    // What a build read and where it published, by their whole paths.
    named:=[]string{".mirai/build/editor.sources.json",".mirai/build/editor.stamp",".mirai/plugins/minimal/game.stamp"}
    for file in named {testing.expect(t,os.write_entire_file(project.path(folder,file),fmt.tprintf("%s/game/game.odin",folder))==nil)}
    copy,lock,problem:=session_copy(folder)
    if !testing.expect_value(t,problem,"") {return}
    workspace.lock_release(&lock)
    testing.expect(t,path_inside(copy,project.path(folder,".mirai","tmp")),"under .mirai/tmp/ of the project")
    for file in kept {
        data,read:=os.read_entire_file(project.path(copy,file),context.temp_allocator)
        testing.expectf(t,read==nil && string(data)==file,"%s is copied",file)
    }
    for file in left {testing.expectf(t,!os.exists(project.path(copy,file)),"%s stays out",file)}
    for file in named {
        data,_:=os.read_entire_file(project.path(copy,file),context.temp_allocator)
        testing.expectf(t,string(data)==fmt.tprintf("%s/game/game.odin",copy),"%s names the copy: %s",file,string(data))
        original,_:=os.read_entire_file(project.path(folder,file),context.temp_allocator)
        testing.expectf(t,string(original)==fmt.tprintf("%s/game/game.odin",folder),"%s of the project stays as it was",file)
    }
    testing.expect(t,session_copied(copy) && !session_copied(folder))
    testing.expect(t,!session_copied(project.path(folder,".mirai","tmp","other")),"only what session_copy names")
    testing.expect(t,session_copy_remove(copy,"test") && !os.exists(copy))
    testing.expect(t,os.is_file(project.path(folder,".mirai","api.json")),"the project keeps its own files")
}

// A copy for a command that never writes its assets (bench, play audit) shares the assets folder
// of the project through a link, and deleting the copy, or sweeping it, deletes the link alone:
// every file of the project's assets stays as it was, in content, size and time. The rest of the
// project is still its own copy, whether its volume clones files or not.
@(test)
a_copy_with_shared_assets_deletes_its_link_and_never_the_projects_assets :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    folder:=base.test_folder(t,"shared-assets")
    if folder=="" {return}
    listing :: proc(folder:string) -> string {
        b:=strings.builder_make(context.temp_allocator)
        walker:=os.walker_create(folder)
        defer os.walker_destroy(&walker)
        for info in os.walker_walk(&walker) {
            data,_:=os.read_entire_file(info.fullpath,context.temp_allocator)
            // The time of a folder as its parent lists it lags behind its own on NTFS.
            changed:=info.modification_time if info.type!=.Directory else {}
            fmt.sbprintfln(&b,"%s %v %d %v %s",info.fullpath,info.type,info.size,changed,string(data))
        }
        return strings.to_string(b)
    }
    files:=[]string{project.PROJECT_FILE,"game/game.odin","assets/scenes/main.scene","assets/props/deep/art.fbx","assets/top.tex"}
    for file in files {
        path:=project.path(folder,file)
        testing.expect(t,base.make_directory_all(os.dir(path))==nil)
        testing.expect(t,os.write_entire_file(path,file)==nil)
    }
    assets:=project.path(folder,"assets")
    before:=listing(assets)
    for remove in ([]proc(copy:string) -> bool{
        proc(copy:string) -> bool {return session_copy_remove(copy,"test")},
        proc(copy:string) -> bool {swept,_:=scratch_sweep(os.dir(os.dir(os.dir(copy))));return swept==1},
    }) {
        copy,lock,problem:=session_copy(folder,read_only_assets=true)
        if !testing.expect_value(t,problem,"") {return}
        workspace.lock_release(&lock)
        shared,_:=os.lstat(project.path(copy,"assets"),context.temp_allocator)
        testing.expect_value(t,shared.type,os.File_Type.Symlink)
        for file in files {
            data,_:=os.read_entire_file(project.path(copy,file),context.temp_allocator)
            testing.expectf(t,string(data)==file,"%s reads through the copy",file)
        }
        own,_:=os.lstat(project.path(copy,"game/game.odin"),context.temp_allocator)
        testing.expect_value(t,own.type,os.File_Type.Regular)
        testing.expect(t,remove(copy) && !os.exists(copy),"the copy goes")
        testing.expect(t,listing(assets)==before,"the assets of the project stay untouched")
    }
}

// A sweep deletes the copies a killed run left behind: those whose editor ended. A copy that a
// session start is still making or opening stays, and so does one whose port file or record names
// a process that runs and opens it; a pid that another process took again does not keep it.
@(test)
a_sweep_deletes_only_the_copies_whose_editor_ended :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    folder:=base.test_folder(t,"sweep")
    if folder=="" {return}
    testing.expect(t,os.write_entire_file(project.path(folder,project.PROJECT_FILE),"")==nil)
    opening,opening_lock,opening_problem:=session_copy(folder)
    killed,killed_lock,killed_problem:=session_copy(folder)
    reused,reused_lock,reused_problem:=session_copy(folder)
    if !testing.expect(t,opening_problem=="" && killed_problem=="" && reused_problem=="") {return}
    workspace.lock_release(&killed_lock)
    workspace.lock_release(&reused_lock)
    record :: proc(copy:string,pid:int) -> bool {
        path:=project.path(copy,".mirai",SESSION_FILE)
        return os.write_entire_file(path,fmt.tprintf(`{{"pid": %d, "mode": "dev", "args": []}}`,pid))==nil
    }
    // No process opens a copy as its project: this test's own pid stands for a pid taken again.
    testing.expect(t,record(killed,1<<30) && record(reused,os.get_pid()))
    swept,kept:=scratch_sweep(folder)
    testing.expect_value(t,swept,2)
    testing.expect_value(t,kept,0)
    testing.expect(t,os.is_dir(opening),"a copy still being opened stays")
    testing.expect(t,!os.exists(killed) && !os.exists(reused))
    workspace.lock_release(&opening_lock)
    swept,kept=scratch_sweep(folder)
    testing.expect(t,swept==1 && !os.exists(opening),"once its start ends without an editor, it goes")
    testing.expect(t,os.is_file(project.path(folder,project.PROJECT_FILE)),"the project stays")
}

// A sync brings into a copy only the files named: one another session is
// editing in the project stays out. A file gone from the project leaves the
// copy; a path outside the project or of what a copy never takes is refused;
// code asks for a restart and assets only for a reload, relative to assets/.
@(test)
a_sync_brings_only_the_files_named_into_a_copy :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    folder:=base.test_folder(t,"sync")
    if folder=="" {return}
    write :: proc(t:^testing.T,root,file,text:string) {
        path:=project.path(root,file)
        testing.expect(t,os.make_directory_all(os.dir(path))==nil || os.is_dir(os.dir(path)))
        testing.expect(t,os.write_entire_file(path,text)==nil)
    }
    read :: proc(root,file:string) -> string {
        data,_:=os.read_entire_file(project.path(root,file),context.temp_allocator)
        return string(data)
    }
    for file in ([]string{project.PROJECT_FILE,"game/blade.odin","game/game.odin","assets/items/Blade.scene","assets/old.tex"}) {write(t,folder,file,"before")}
    copy,lock,problem:=session_copy(folder)
    if !testing.expect_value(t,problem,"") {return}
    workspace.lock_release(&lock)
    defer session_copy_remove(copy,"test")
    // Another session half-edits game.odin; this one changes blade.odin and the prefab and deletes old.tex.
    write(t,folder,"game/game.odin","half edited")
    write(t,folder,"game/blade.odin","after")
    write(t,folder,"assets/items/Blade.scene","after")
    testing.expect(t,os.remove(project.path(folder,"assets/old.tex"))==nil)

    plan,refused:=session_sync_plan(folder,copy,{"assets/items/Blade.scene",`assets\old.tex`})
    if !testing.expect_value(t,refused,"") {return}
    testing.expect(t,!plan.rebuild,"assets alone are read again")
    plan,refused=session_sync_plan(folder,copy,{"game/blade.odin","assets/items/Blade.scene","assets/old.tex"})
    if !testing.expect_value(t,refused,"") {return}
    testing.expect(t,plan.rebuild,"code asks for a restart")
    testing.expect_value(t,session_sync_apply(folder,copy,plan),"")
    testing.expect_value(t,read(copy,"game/blade.odin"),"after")
    testing.expect_value(t,read(copy,"assets/items/Blade.scene"),"after")
    testing.expect_value(t,read(copy,"game/game.odin"),"before")
    testing.expect(t,!os.exists(project.path(copy,"assets/old.tex")),"what the project deleted leaves the copy")

    for wrong in ([]string{"../outside.odin","C:/abs.odin","/abs.odin",".mirai/api.json","game","game/missing.odin"}) {
        _,refused=session_sync_plan(folder,copy,{wrong})
        testing.expectf(t,refused!="","%s is refused",wrong)
    }
    _,refused=session_sync_plan(folder,copy,{})
    testing.expect(t,refused!="","a sync names its files")
}

// What session start reads of the log of an editor that starts: the last
// count of pipelines it compiled, and nothing before one or from a broken line.
@(test)
session_reads_the_last_count_of_shaders_compiled :: proc(t:^testing.T) {
    Case :: struct {text:string,made,total:int,found:bool}
    line :: project.PIPELINES_PROGRESS
    cases:=[]Case{
        {"",0,0,false},
        {"mirai editor: loading\n",0,0,false},
        {"x\n"+line+"3/120\n",3,120,true},
        {line+"3/120\r\n"+line+"47/120\nother\n",47,120,true},
        {line+"47/120",47,120,true},
        {line+"47/12\n",0,0,false},
        {line+"/120\n",0,0,false},
        {line+"47\n",0,0,false},
    }
    for c in cases {
        made,total,found:=session_compiling(c.text)
        testing.expectf(t,made==c.made && total==c.total && found==c.found,"%q: %d/%d %v",c.text,made,total,found)
    }
}

// --sandbox enters a Kai sandbox on the project in place, refuses --copy beside
// it, and restores every edited file on leave without creating any copy folder.
@(test)
a_session_sandbox_restores_edits_in_place_without_copying :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    _,conflict:=session_options({"--copy","--sandbox"})
    testing.expect(t,conflict!="","--copy and --sandbox are mutually exclusive")
    opts,ok_problem:=session_options({"--sandbox"})
    testing.expect(t,ok_problem=="" && opts.sandbox,"--sandbox parses")

    root:=base.test_folder(t,"session-sandbox")
    if root=="" {return}
    proj:=project.path(root,"proj")
    sr:=project.path(root,"store")
    if !testing.expect(t,os.make_directory_all(project.path(proj,"assets"))==nil) {return}
    if !testing.expect(t,os.write_entire_file(project.path(proj,project.PROJECT_FILE),`{"name":"Demo","plugins":[]}`)==nil) {return}
    asset_file:=project.path(proj,"assets","note.txt")
    if !testing.expect(t,os.write_entire_file(asset_file,"original")==nil) {return}
    s,se:=store.open(sr)
    if !testing.expect_value(t,se,store.Error.None) {return}
    kp:ka.Project
    if !testing.expect(t,ka.project_create(&kp,proj,&s)==.None) {
        store.close(&s)
        return
    }
    ka.project_close(&kp)
    store.close(&s)

    if !testing.expect_value(t,session_sandbox_enter(proj,sr),"") {return}
    testing.expect(t,session_sandboxed(proj))
    testing.expect(t,os.write_entire_file(asset_file,"mutated")==nil)
    testing.expect(t,!os.exists(project.path(proj,".mirai","tmp")))
    testing.expect(t,session_sandbox_leave(proj,"session stop"))
    testing.expect(t,!session_sandboxed(proj))
    got,_:=os.read_entire_file(asset_file,context.temp_allocator)
    testing.expect_value(t,string(got),"original")
}

@(test)
author_routing_requires_the_same_editor_process_and_workspace :: proc(t:^testing.T) {
    root:=base.test_folder(t,"author-route")
    if root=="" {return}
    context.allocator=context.temp_allocator
    _,found:=session_find(root)
    testing.expect(t,!found)
    testing.expect(t,os.make_directory_all(project.path(root,".mirai"))==nil)
    pid:=os.get_pid()
    data,encoded:=serial.text_encode(api.Port_File{project=root,pid=pid,port=8000},.Line,context.allocator)
    if !testing.expect(t,encoded && os.write_entire_file(project.path(root,".mirai",api.PORT_FILE),data)==nil) {return}
    file,alive:=session_find(root)
    testing.expect(t,alive && session_matches(root,file,{root,pid,"one"}))
    testing.expect(t,!session_matches(root,file,{root,pid+1,"one"}))
    testing.expect(t,!session_matches(root,file,{project.path(root,"other"),pid,"one"}))
    testing.expect(t,!session_matches(root,file,{root,pid,""}))
}
