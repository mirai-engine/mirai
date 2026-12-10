package kai

import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:std/base"
import "mirai:store"

@(private="file")
Fixture :: struct {
    folder:string,
    s:store.Store,
}

@(private="file")
fixture :: proc(t:^testing.T,name:string) -> (f:Fixture,ok:bool) {
    f.folder=base.test_folder(t,name)
    if f.folder=="" {return}
    e:store.Error
    f.s,e=store.open(strings.concatenate({f.folder,"/store"},context.temp_allocator))
    return f,testing.expect_value(t,e,store.Error.None)
}

@(private="file")
folder_of :: proc(f:^Fixture,name:string) -> string {
    path:=strings.concatenate({f.folder,"/",name},context.temp_allocator)
    os.make_directory_all(path)
    return path
}

// Writes text at root/path with its time age in the past, so it is settled.
@(private="file")
write :: proc(t:^testing.T,root,path,text:string,age:=time.Hour,loc:=#caller_location) {
    full:=strings.concatenate({root,"/",path},context.temp_allocator)
    if dir,_:=os.split_path(full);dir!="" {os.make_directory_all(dir)}
    testing.expect(t,os.write_entire_file(full,transmute([]u8)text)==nil,loc=loc)
    if age>0 {
        old:=time.time_add(time.now(),-age)
        testing.expect(t,os.change_times(full,old,old)==nil,loc=loc)
    }
}

@(private="file")
read :: proc(root,path:string) -> string {
    bytes,e:=os.read_entire_file(strings.concatenate({root,"/",path},context.temp_allocator),context.temp_allocator)
    if e!=nil {return "<missing>"}
    return string(bytes)
}

@(private="file")
tree_of :: proc(t:^testing.T,s:^store.Store,revision:Revision) -> store.Hash {
    c,e:=change_get(s,revision,context.temp_allocator)
    testing.expect_value(t,e,Error.None)
    return c.tree
}

@(test)
a_snapshot_rehashes_only_changed_files :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-snapshot");if !ok {return}
    defer store.close(&f.s)
    root:=folder_of(&f,"work")
    write(t,root,"a.txt","alpha")
    write(t,root,"b.txt","beta")
    write(t,root,"sub/c.txt","gamma")
    w:Workspace
    testing.expect_value(t,workspace_create(&w,root,&f.s,identity_make()),Error.None)
    defer workspace_close(&w)
    first:=repo_working(&w.repo)
    op:=w.repo.op

    report,e:=workspace_snapshot(&w)
    testing.expect_value(t,e,Error.None)
    testing.expect_value(t,report.files,3)
    testing.expect_value(t,report.hashed,0)
    testing.expect(t,report.revision==first && w.repo.op==op,"an unchanged folder writes no operation")

    write(t,root,"b.txt","beta, longer now",30*time.Minute)
    report,e=workspace_snapshot(&w)
    testing.expect_value(t,e,Error.None)
    testing.expect_value(t,report.hashed,1)
    testing.expect(t,report.revision!=first)

    // A file modified just now is racy: hashed again until it settles.
    write(t,root,"d.txt","fresh",0)
    report,_=workspace_snapshot(&w)
    testing.expect_value(t,report.hashed,1)
    settled:=report.revision
    report,_=workspace_snapshot(&w)
    testing.expect_value(t,report.hashed,1)
    testing.expect(t,report.revision==settled)
    write(t,root,"d.txt","fresh",time.Hour)
    report,_=workspace_snapshot(&w)
    testing.expect_value(t,report.hashed,1)

    // Touched paths alone are stated: a change nobody reported is not seen.
    write(t,root,"a.txt","alpha two",20*time.Minute)
    write(t,root,"sub/c.txt","gamma two",20*time.Minute)
    testing.expect_value(t,workspace_touched(&w,{"a.txt"}),Error.None)
    report,_=workspace_snapshot(&w)
    testing.expect_value(t,report.hashed,1)
    files:=make([dynamic]File,context.temp_allocator)
    testing.expect_value(t,tree_files(&f.s,tree_of(t,&f.s,report.revision),&files,context.temp_allocator),Error.None)
    for file in files {
        if file.path=="sub/c.txt" {
            bytes,_:=file_bytes(&f.s,file.address,context.temp_allocator)
            testing.expect_value(t,string(bytes),"gamma")
        }
    }
    report,_=workspace_snapshot(&w)
    testing.expect_value(t,report.hashed,1)
    testing.expect_value(t,report.files,4)
}

// The paths of the tree of the working copy, in one text.
@(private="file")
tree_paths :: proc(t:^testing.T,w:^Workspace) -> string {
    report,e:=workspace_snapshot(w)
    testing.expect_value(t,e,Error.None)
    files:=make([dynamic]File,context.temp_allocator)
    testing.expect_value(t,tree_files(w.repo.s,tree_of(t,w.repo.s,report.revision),&files,context.temp_allocator),Error.None)
    paths:=make([dynamic]string,context.temp_allocator)
    for f in files {append(&paths,f.path)}
    return strings.join(paths[:]," ",context.temp_allocator)
}

// What no workspace versions never enters a tree, and a path a line of the
// list comes to name leaves the tree at the next snapshot and stays on disk,
// whether the folder is scanned or its changes are reported; a line taken out
// brings its files back, and a list with a line that does not read stops the
// snapshot rather than let in what it meant to leave out.
@(test)
an_ignored_path_leaves_the_tree_and_stays_on_disk :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-ignored");if !ok {return}
    defer store.close(&f.s)
    root:=folder_of(&f,"work")
    write(t,root,"a.txt","alpha")
    write(t,root,".env","TOKEN=1")
    write(t,root,"vendor/lib/x.txt","vendored")
    write(t,root,"plugins/unreal/plugin.mirai","{}")
    write(t,root,"art/.DS_Store","litter")
    write(t,root,"sub/.git/HEAD","ref")
    write(t,root,".mirai/cache/x","made")
    checkouts:=[1]string{"plugins/unreal"}
    w:Workspace
    testing.expect_value(t,workspace_create(&w,root,&f.s,identity_make(),{checkouts=checkouts[:]}),Error.None)
    defer workspace_close(&w)
    testing.expect_value(t,tree_paths(t,&w),".env a.txt vendor/lib/x.txt")

    write(t,root,IGNORE_FILE,".env\nvendor/\n")
    testing.expect_value(t,tree_paths(t,&w),".kaiignore a.txt")
    testing.expect_value(t,read(root,".env"),"TOKEN=1")
    testing.expect_value(t,read(root,"vendor/lib/x.txt"),"vendored")
    ignored:=make([dynamic]Ignored,context.temp_allocator)
    testing.expect_value(t,workspace_ignored(&w,&ignored),Error.None)
    said:=make([dynamic]string,context.temp_allocator)
    for x in ignored {append(&said,fmt.tprintf("%s:%d:%s",x.path,x.line,x.line>0?x.rule:""))}
    testing.expect_value(t,strings.join(said[:]," ",context.temp_allocator),".env:1:.env .mirai/:0: art/.DS_Store:0: plugins/unreal/:0: sub/.git/:0: vendor/:2:vendor/")

    // Reported changes: an ignored path that changed stays out, and a change of the list reads the folder whole.
    write(t,root,".env","TOKEN=2",30*time.Minute)
    testing.expect_value(t,workspace_touched(&w,{".env","vendor/lib/x.txt"}),Error.None)
    testing.expect_value(t,tree_paths(t,&w),".kaiignore a.txt")
    write(t,root,IGNORE_FILE,".env\n",30*time.Minute)
    testing.expect_value(t,workspace_touched(&w,{IGNORE_FILE}),Error.None)
    testing.expect_value(t,tree_paths(t,&w),".kaiignore a.txt vendor/lib/x.txt")

    write(t,root,IGNORE_FILE,".env\n!a.txt\n",20*time.Minute)
    _,e:=workspace_snapshot(&w)
    testing.expect_value(t,e,Error.Ignore)
    testing.expectf(t,strings.contains(ignore_refusal(root),"line 2 of .kaiignore"),"the refusal names the line: %s",ignore_refusal(root))
    testing.expect_value(t,workspace_ignored(&w,&ignored),Error.Ignore)
    write(t,root,IGNORE_FILE,".env\n",10*time.Minute)
    testing.expect_value(t,tree_paths(t,&w),".kaiignore a.txt vendor/lib/x.txt")
    testing.expect_value(t,read(root,".env"),"TOKEN=2")
}

// A switch between a change that versions a path and one whose list leaves
// it out neither writes nor removes it, whichever way it goes: the file of
// this machine stays as it is.
@(test)
a_checkout_over_an_ignored_path_leaves_the_file_untouched :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-ignored-checkout");if !ok {return}
    defer store.close(&f.s)
    root:=folder_of(&f,"work")
    write(t,root,"a.txt","alpha")
    write(t,root,".env","versioned by mistake")
    w:Workspace
    testing.expect_value(t,workspace_create(&w,root,&f.s,identity_make()),Error.None)
    defer workspace_close(&w)
    with:=repo_working(&w.repo)
    write(t,root,IGNORE_FILE,".env\n")
    write(t,root,".env","of this machine")
    report,_:=workspace_snapshot(&w)
    without:=report.revision
    testing.expect_value(t,tree_paths(t,&w),".kaiignore a.txt")

    _,e:=workspace_new(&w,{with})
    testing.expect_value(t,e,Error.None)
    testing.expect_value(t,read(root,".env"),"of this machine")
    testing.expect_value(t,read(root,IGNORE_FILE),"<missing>")
    _,e=workspace_new(&w,{without})
    testing.expect_value(t,e,Error.None)
    testing.expect_value(t,read(root,".env"),"of this machine")
    testing.expect_value(t,read(root,IGNORE_FILE),".env\n")
    testing.expect_value(t,tree_paths(t,&w),".kaiignore a.txt")
}

// Every way a workspace goes between a change that versions .env and one
// whose list leaves it out (a switch, an undo and its redo, a reset to an
// earlier operation) neither writes nor removes it, and where it is left out
// the stat index forgets it, so a snapshot of reported paths does not bring
// it back into the tree.
@(test)
every_checkout_route_keeps_what_a_list_leaves_out :: proc(t:^testing.T) {
    Route :: enum {Switch,Undo,Reset}
    for route in Route {
        f,ok:=fixture(t,fmt.tprintf("kai-ignored-%v",route));if !ok {return}
        defer store.close(&f.s)
        root:=folder_of(&f,"work")
        write(t,root,"a.txt","alpha")
        write(t,root,".env","versioned by mistake")
        w:Workspace
        if !testing.expect_value(t,workspace_create(&w,root,&f.s,identity_make()),Error.None) {return}
        defer workspace_close(&w)
        with:=repo_working(&w.repo)
        before:=w.repo.op
        write(t,root,IGNORE_FILE,".env\n")
        write(t,root,".env","of this machine")
        report,_:=workspace_snapshot(&w)
        without,after:=report.revision,w.repo.op
        for back in ([2]bool{true,false}) {
            e:Error
            switch route {
            case .Switch: _,e=workspace_new(&w,{back?with:without})
            case .Undo:
                if e=op_undo(&w.repo,w.repo.op);e==.None {e=workspace_update(&w)}
            case .Reset: e=workspace_reset(&w,back?before:after)
            }
            testing.expectf(t,e==.None,"%v %v: %v",route,back,e)
            testing.expectf(t,read(root,".env")=="of this machine","%v %v: the file of this machine stays",route,back)
            testing.expectf(t,read(root,IGNORE_FILE)==(back?"<missing>":".env\n"),"%v %v: the list is the change's",route,back)
        }
        _,indexed:=stat_find(&w.index,".env")
        testing.expectf(t,!indexed,"%v: no row of the index stands for a path left out",route)
        write(t,root,"a.txt","alpha two",5*time.Minute)
        testing.expect_value(t,workspace_touched(&w,{"a.txt"}),Error.None)
        testing.expectf(t,tree_paths(t,&w)==".kaiignore a.txt","%v: reported paths bring nothing left out back",route)
    }
}

// A checkout that would put a file where a folder holds what no change
// versions (a folder a list leaves out, one that holds an ignored file, or
// one that holds another version control's folder) is refused before it
// writes or removes anything, saying the folder and what to do; every
// snapshot says the same until that is out of the way, then it finishes.
@(test)
a_checkout_never_removes_a_folder_that_holds_what_is_not_versioned :: proc(t:^testing.T) {
    // file: what the target holds as a file and the disk as a folder; held:
    // what the folder holds that no change versions; versioned: a file of it
    // the change on disk versions; cleared: what the user moves away.
    Case :: struct {list,file,held,versioned,cleared:string}
    cases:=[?]Case{
        {"build/\n","build","build/cache.bin","","build"},
        {".env\n","data","data/.env","data/a.txt","data/.env"},
        {"# nothing\n","data","data/.git/HEAD","data/a.txt","data/.git"},
    }
    for c,k in cases {
        f,ok:=fixture(t,fmt.tprintf("kai-blocked-%d",k));if !ok {return}
        defer store.close(&f.s)
        root:=folder_of(&f,"work")
        write(t,root,IGNORE_FILE,c.list)
        write(t,root,c.file,"a file")
        w:Workspace
        if !testing.expect_value(t,workspace_create(&w,root,&f.s,identity_make()),Error.None) {return}
        defer workspace_close(&w)
        target:=repo_working(&w.repo)
        testing.expect(t,os.remove(path_join(root,c.file))==nil)
        write(t,root,c.held,"not versioned")
        if c.versioned!="" {write(t,root,c.versioned,"versioned")}
        _,e:=workspace_snapshot(&w)
        testing.expect_value(t,e,Error.None)

        _,e=workspace_new(&w,{target})
        testing.expectf(t,e==.Blocked,"%s: refused: %v",c.held,e)
        why:=workspace_why(&w,e)
        testing.expectf(t,strings.contains(why,fmt.tprintf("puts a file at %s,",c.file)) && strings.contains(why,"move the folder out of the way"),"%s: says the folder and what to do: %s",c.held,why)
        testing.expectf(t,read(root,c.held)=="not versioned","%s: what it holds stays",c.held)
        if c.versioned!="" {testing.expectf(t,read(root,c.versioned)=="versioned","%s: nothing is removed",c.held)}
        _,e=workspace_snapshot(&w)
        testing.expectf(t,e==.Blocked,"%s: a snapshot finishes nothing meanwhile: %v",c.held,e)

        testing.expect(t,os.remove_all(path_join(root,c.cleared))==nil)
        _,e=workspace_snapshot(&w)
        testing.expectf(t,e==.None,"%s: moved away, the checkout finishes: %v",c.held,e)
        testing.expectf(t,read(root,c.file)=="a file","%s: the file is written",c.held)
    }
}

// A list in conflict leaves out what any of its sides leaves out: a merge in
// which one side's list takes a folder out of the tree keeps its files on
// disk, though the merged tree no longer holds them.
@(test)
a_list_in_conflict_keeps_what_any_side_leaves_out :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-ignored-conflict");if !ok {return}
    defer store.close(&f.s)
    root:=folder_of(&f,"work")
    write(t,root,IGNORE_FILE,".env\n")
    write(t,root,"a.txt","alpha")
    write(t,root,"bar/local.dat","of this machine")
    w:Workspace
    if !testing.expect_value(t,workspace_create(&w,root,&f.s,identity_make()),Error.None) {return}
    defer workspace_close(&w)
    start:=repo_working(&w.repo)
    _,e:=workspace_new(&w,{start})
    write(t,root,IGNORE_FILE,".env\nsecrets/\n",20*time.Minute)
    report,_:=workspace_snapshot(&w)
    alice:=report.revision
    _,e=workspace_new(&w,{start})
    write(t,root,IGNORE_FILE,".env\nbar/\n",10*time.Minute)
    report,_=workspace_snapshot(&w)
    bob:=report.revision
    testing.expect_value(t,tree_paths(t,&w),".kaiignore a.txt")
    _,e=workspace_new(&w,{alice})
    testing.expect_value(t,e,Error.None)
    _,e=workspace_new(&w,{alice,bob})
    testing.expect_value(t,e,Error.None)
    c,_:=change_get(&f.s,repo_working(&w.repo),context.temp_allocator)
    totals,_:=tree_totals(&f.s,c.tree)
    testing.expect_value(t,totals.conflicts,1)
    testing.expect_value(t,read(root,"bar/local.dat"),"of this machine")
}

// Each tree's list is asked whole: two lists whose patterns together pass the
// bound of one still leave out what the last line of either names.
@(test)
a_checkout_asks_each_list_whole :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-ignored-many");if !ok {return}
    defer store.close(&f.s)
    root:=folder_of(&f,"work")
    from,to:=strings.builder_make(context.temp_allocator),strings.builder_make(context.temp_allocator)
    for k in 0..<1000 {
        fmt.sbprintf(&from,"x%d\n",k)
        fmt.sbprintf(&to,"y%d\n",k)
    }
    strings.write_string(&to,".env\n")
    write(t,root,IGNORE_FILE,strings.to_string(from),20*time.Minute)
    write(t,root,"a.txt","alpha")
    write(t,root,".env","versioned by mistake")
    w:Workspace
    if !testing.expect_value(t,workspace_create(&w,root,&f.s,identity_make()),Error.None) {return}
    defer workspace_close(&w)
    versioned:=repo_working(&w.repo)
    write(t,root,IGNORE_FILE,strings.to_string(to),10*time.Minute)
    write(t,root,".env","of this machine")
    report,_:=workspace_snapshot(&w)
    left:=report.revision
    for target in ([2]Revision{versioned,left}) {
        _,e:=workspace_new(&w,{target})
        testing.expect_value(t,e,Error.None)
        testing.expect_value(t,read(root,".env"),"of this machine")
    }
}

// The list is the root entry spelled .kaiignore, byte for byte: one spelled
// otherwise in case alone is refused on every system, so no system reads a
// list another does not.
@(test)
a_list_spelled_in_another_case_is_refused :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-ignored-case");if !ok {return}
    defer store.close(&f.s)
    root:=folder_of(&f,"work")
    write(t,root,"a.txt","alpha")
    w:Workspace
    if !testing.expect_value(t,workspace_create(&w,root,&f.s,identity_make()),Error.None) {return}
    defer workspace_close(&w)
    write(t,root,".KAIIGNORE",".env\n")
    write(t,root,".env","TOKEN=1")
    _,e:=workspace_snapshot(&w)
    testing.expect_value(t,e,Error.Ignore)
    why:=workspace_why(&w,e)
    testing.expectf(t,strings.contains(why,"is spelled .KAIIGNORE here"),"%s",why)
    testing.expect(t,os.remove(path_join(root,".KAIIGNORE"))==nil)
    write(t,root,IGNORE_FILE,".env\n")
    testing.expect_value(t,tree_paths(t,&w),".kaiignore a.txt")
}

// A report that is not complete makes the next snapshot scan the folder,
// whatever complete report comes after it; the snapshot starts over.
@(test)
an_unreported_change_keeps_the_next_snapshot_a_scan :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-touch");if !ok {return}
    defer store.close(&f.s)
    root:=folder_of(&f,"work")
    write(t,root,"a.txt","alpha",time.Hour)
    write(t,root,"b.txt","beta",time.Hour)
    w:Workspace
    testing.expect_value(t,workspace_create(&w,root,&f.s,identity_make()),Error.None)
    defer workspace_close(&w)
    testing.expect_value(t,w.touch,Touch_Mode.Clean)
    Step :: struct {paths:[]string,complete:bool,touch:Touch_Mode}
    steps:=[]Step{
        {{"a.txt"},true,.Paths},
        {nil,false,.Full_Scan},
        {{"a.txt"},true,.Full_Scan},
    }
    for step,k in steps {
        testing.expect_value(t,workspace_touched(&w,step.paths,step.complete),Error.None)
        testing.expectf(t,w.touch==step.touch,"step %d: %v, not %v",k,w.touch,step.touch)
    }
    write(t,root,"b.txt","beta, unreported",30*time.Minute)
    report,e:=workspace_snapshot(&w)
    testing.expect_value(t,e,Error.None)
    testing.expect_value(t,report.files,2)
    testing.expect_value(t,report.hashed,1)
    testing.expect(t,w.touch==.Clean && len(w.touched)==0,"the snapshot starts over")
    testing.expect_value(t,workspace_touched(&w,{"a.txt"}),Error.None)
    testing.expect_value(t,w.touch,Touch_Mode.Paths)
}

// A checkout cut midway leaves the conflicts of the state in memory as the
// state on disk holds them: a conflict a path held stays until it is saved.
@(test)
a_cut_checkout_keeps_the_conflicts_as_on_disk :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-cut-conflicts");if !ok {return}
    defer store.close(&f.s)
    root:=folder_of(&f,"work")
    write(t,root,"a.txt","a1",time.Hour)
    write(t,root,"b.txt","b1",time.Hour)
    identity:=identity_make()
    w:Workspace
    testing.expect_value(t,workspace_create(&w,root,&f.s,identity),Error.None)
    defer workspace_close(&w)
    one:=repo_working(&w.repo)
    _,ne:=workspace_new(&w,{one})
    testing.expect_value(t,ne,Error.None)
    write(t,root,"a.txt","a2",50*time.Minute)
    write(t,root,"b.txt","b2",50*time.Minute)
    report,se:=workspace_snapshot(&w)
    testing.expect_value(t,se,Error.None)
    // a.txt holds a conflict as a checkout wrote it: its file is what was written.
    files:=make([dynamic]File,context.temp_allocator)
    testing.expect_value(t,tree_files(&f.s,tree_of(t,&f.s,report.revision),&files,context.temp_allocator),Error.None)
    written:store.Hash
    for file in files {if file.path=="a.txt" {written=file.address}}
    path,_:=strings.clone("a.txt",w.allocator)
    append(&w.state.conflicts,Materialized{path=path,conflict={0=1},written=written})
    testing.expect_value(t,state_save(&w,&w.state),Error.None)
    _,se=workspace_snapshot(&w)
    testing.expect_value(t,se,Error.None)
    if !testing.expect_value(t,len(w.state.conflicts),1) {return}

    w.cut_after=1
    testing.expect_value(t,workspace_switch(&w,one),Error.Io)
    bytes,re:=os.read_entire_file(strings.concatenate({root,"/",STATE_FOLDER,"/workspace"},context.temp_allocator),context.temp_allocator)
    testing.expect(t,re==nil,"the state reads")
    saved:Workspace_State
    saved.conflicts=make([dynamic]Materialized,context.temp_allocator)
    testing.expect_value(t,state_decode(bytes,&saved,context.temp_allocator),Error.None)
    testing.expect(t,len(saved.conflicts)==1 && saved.conflicts[0].path=="a.txt","the state on disk keeps the conflict")
    testing.expect(t,len(w.state.conflicts)==1 && w.state.conflicts[0].path=="a.txt","and the state in memory too")
    testing.expect(t,w.state.tree==saved.tree && w.state.target==saved.target,"the trees in memory are the saved ones")
}

expect_refused :: proc(t:^testing.T,bytes:[]u8,decode:proc(bytes:[]u8) -> Error,name:string,versioned:=false,loc:=#caller_location) {
    testing.expect_value(t,decode(bytes),Error.None,loc=loc)
    for n in 0..<len(bytes) {
        if decode(bytes[:n])!=.Corrupt {
            testing.expectf(t,false,"%s cut to %d bytes is not refused",name,n,loc=loc)
            return
        }
    }
    copy_bytes:=slice.clone(bytes,context.temp_allocator)
    // Any one byte changed: refused or read, never past the bytes.
    for k in 0..<len(copy_bytes) {
        before:=copy_bytes[k]
        for v in ([3]u8{0,0xff,before~0x5a}) {
            copy_bytes[k]=v
            _=decode(copy_bytes)
        }
        copy_bytes[k]=before
    }
    // Another version (of what is no object: its version is in its bytes), a reserved byte or a count past the bytes.
    if versioned {
        version:=slice.clone(bytes,context.temp_allocator)
        version[4]+=1
        testing.expectf(t,decode(version)==.Corrupt,"%s of another version is read",name,loc=loc)
    }
    noise:=make([]u8,len(bytes)+64,context.temp_allocator)
    r:=rand.create(7)
    for _ in 0..<64 {
        for &b in noise {b=u8(rand.uint32(rand.default_random_generator(&r)))}
        testing.expectf(t,decode(noise)==.Corrupt,"%s of noise is read",name,loc=loc)
        copy(noise,bytes[:8])
        _=decode(noise)
    }
}

@(test)
hostile_kai_records_are_refused :: proc(t:^testing.T) {
    identity:=identity_make()
    parent:=Revision{0=1}
    other:=Revision{0=2}
    c:=Change{id={0=9},tree={0=3},author=identity.key,created=5,written=6,parents={parent,other},coauthors={Key{0=4}},attachments={{1,{0=7}},{1,{0=8}},{2,{0=1}}},description="fix the door"}
    change_bytes,e:=change_encode(&c,&identity,context.temp_allocator)
    testing.expect_value(t,e,Error.None)
    // An attachment list out of order, repeated, untyped, of no object or past its bound is refused.
    head_size:=size_of(Change_Head)+len(c.parents)*size_of(Revision)+len(c.coauthors)*size_of(Key)
    for bad in ([]Attachment{{1,{0=7}},{1,{0=6}},{0,{0=9}},{1,{}}}) {
        forged_list:=slice.clone(change_bytes,context.temp_allocator)
        (^Attachment)(&forged_list[head_size+size_of(Attachment)])^=bad
        _,de:=change_decode(forged_list,context.temp_allocator)
        testing.expectf(t,de==.Corrupt,"an attachment list with %v second is refused",bad)
    }
    listed:=make([]Attachment,ATTACHMENTS_MAX+1,context.temp_allocator)
    for &a,i in listed {a={1,{0=u8(i+1),1=u8(i>>8)+1}}}
    past:=c
    past.attachments=listed
    _,e=change_encode(&past,&identity,context.temp_allocator)
    testing.expect_value(t,e,Error.Too_Large)
    past_bytes:=slice.clone(change_bytes,context.temp_allocator)
    (^Change_Head)(raw_data(past_bytes)).attachments=ATTACHMENTS_MAX+1
    _,e=change_decode(past_bytes,context.temp_allocator)
    testing.expect_value(t,e,Error.Corrupt)
    testing.expect(t,change_verify(change_bytes),"a change verifies by its author")
    forged:=slice.clone(change_bytes,context.temp_allocator)
    forged[size_of(Change_Head)+3]~=1
    testing.expect(t,!change_verify(forged),"a changed parent breaks the signature")
    expect_refused(t,change_bytes,proc(b:[]u8) -> Error {_,e:=change_decode(b,context.temp_allocator);return e},"a change")

    adds:=[]Term{{address={0=1},size=1,kind=.File},{address={0=2},size=2,kind=.File}}
    removes:=[]Term{{address={0=3},size=3,kind=.File}}
    conflict_bytes,_:=conflict_encode(adds,removes,context.temp_allocator)
    expect_refused(t,conflict_bytes,proc(b:[]u8) -> Error {
        terms:=terms_make(Term,context.temp_allocator)
        e:=conflict_decode(b,&terms)
        return e
    },"a conflict")
    unsimplified,_:=conflict_encode(adds,[]Term{adds[1]},context.temp_allocator)
    terms:=terms_make(Term,context.temp_allocator)
    e=conflict_decode(unsimplified,&terms)
    testing.expect_value(t,e,Error.Corrupt)
    _,e=conflict_encode(adds[:1],nil,context.temp_allocator)
    testing.expect_value(t,e,Error.Invalid_Argument)

    v:View
    view_init(&v,context.temp_allocator)
    append(&v.heads,parent,other)
    append(&v.workspaces,View_Workspace{{0=1},parent})
    bookmark_add(&v,"main",{parent},nil)
    bookmark_add(&v,"split",{parent,other},{Revision{0=5}})
    view_bytes,_:=view_encode(&v,context.temp_allocator)
    expect_refused(t,view_bytes,proc(b:[]u8) -> Error {
        v:View
        view_init(&v,context.temp_allocator)
        return view_decode(b,&v)
    },"a view")

    op:=Operation{kind=.Bookmark,parents={store.Hash{0=8}},view={0=9},workspace={0=1},time=10,rewrites={Rewrite{parent,other}},description="move main"}
    op_bytes,_:=op_encode(&op,context.temp_allocator)
    expect_refused(t,op_bytes,proc(b:[]u8) -> Error {_,e:=op_decode(b,context.temp_allocator);return e},"an operation")

    entries:=[]Tree_Entry{
        {name="a.txt",kind=.File,address={0=1},size=3,files=1},
        {name="b",kind=.Folder,address={0=2},size=10,files=4,conflicts=1},
        {name="c",kind=.Conflict,address={0=3},files=1,conflicts=1},
        {name="d",kind=.Mount,address={0=4},files=1},
    }
    folder_bytes,totals,_:=folder_encode(entries,context.temp_allocator)
    @(static) folder_totals:Totals
    folder_totals=totals
    expect_refused(t,folder_bytes,proc(b:[]u8) -> Error {
        out:=make([dynamic]Tree_Entry,context.temp_allocator)
        return folder_decode(b,folder_totals,&out)
    },"a folder",versioned=false)
    out:=make([dynamic]Tree_Entry,context.temp_allocator)
    // A mount is one file of no bytes and no conflict that names its record.
    for bad in ([]Tree_Entry{{kind=.Mount,files=1},{kind=.Mount,address={0=4},files=2},{kind=.Mount,address={0=4},files=1,size=1},{kind=.Mount,address={0=4},files=1,conflicts=1}}) {
        forged:=bad
        forged.name="d"
        forged_bytes,forged_totals,_:=folder_encode({forged},context.temp_allocator)
        testing.expectf(t,folder_decode(forged_bytes,forged_totals,&out)==.Corrupt,"a folder with the mount %v decodes",bad)
    }
    // A mount's record: its size, its flags, its reserved bytes, and a repository and a revision that are some.
    pin:=Mount_Pin{repo={0=1},revision={0=2}}
    mount_bytes,me:=mount_encode(pin,MOUNT_FILE)
    testing.expect_value(t,me,Error.None)
    @(static) mount_kept:[size_of(Mount_Record)]u8
    mount_kept=mount_bytes
    expect_refused(t,mount_kept[:],proc(b:[]u8) -> Error {_,_,e:=mount_decode(b);return e},"a mount")
    read_pin,read_flags,_:=mount_decode(mount_bytes[:])
    testing.expect(t,read_pin==pin && read_flags==MOUNT_FILE,"a mount reads as it was written")
    for forge in ([]proc(r:^Mount_Record){
        proc(r:^Mount_Record) {r.flags=2},
        proc(r:^Mount_Record) {r.reserved[1]=1},
        proc(r:^Mount_Record) {r.repo={}},
        proc(r:^Mount_Record) {r.revision={}},
        proc(r:^Mount_Record) {r.magic+=1},
    }) {
        forged:=mount_bytes
        forge((^Mount_Record)(&forged))
        _,_,de:=mount_decode(forged[:])
        testing.expect_value(t,de,Error.Corrupt)
    }
    longer:=make([]u8,size_of(Mount_Record)+1,context.temp_allocator)
    copy(longer,mount_bytes[:])
    _,_,e=mount_decode(longer)
    testing.expect_value(t,e,Error.Corrupt)
    for bad in ([]struct{pin:Mount_Pin,flags:u8}{{{revision={0=2}},0},{{repo={0=1}},0},{pin,2}}) {
        _,e=mount_encode(bad.pin,bad.flags)
        testing.expect_value(t,e,Error.Invalid_Argument)
    }
    // A conflict takes a mount for a side by its record alone, with no size.
    mounted,_:=conflict_encode({{address={0=1},size=1,kind=.File},{address={0=2},size=1,kind=.Mount}},removes,context.temp_allocator)
    e=conflict_decode(mounted,&terms)
    testing.expect_value(t,e,Error.Corrupt)
    // Names that differ only in case, side by side in byte order or apart ("Ab" < "B" < "aB").
    f,opened:=fixture(t,"kai-hostile-fold")
    if !opened {return}
    defer store.close(&f.s)
    // A kind's version is in the meta of its object's root, from VERSIONS: one of another is refused there.
    for kind in ([]Object_Kind{.Change,.Operation,.Told}) {
        p,_:=store.put_begin(&f.s)
        store.put_write(&p,change_bytes)
        meta:=object_meta(kind)
        meta[offset_of(Meta,version)]+=1
        address,_,_:=store.put_finish(&p,meta[:])
        _,ge:=object_get(&f.s,address,kind,context.temp_allocator)
        testing.expectf(t,ge==.Corrupt,"an object of kind %v of another version is read",kind)
        meta[offset_of(Meta,version)]-=1
        p,_=store.put_begin(&f.s)
        store.put_write(&p,change_bytes)
        address,_,_=store.put_finish(&p,meta[:])
        _,ge=object_get(&f.s,address,kind,context.temp_allocator)
        testing.expectf(t,ge==.None,"an object of kind %v of its version is not read",kind)
    }
    for names in ([?][3]string{{"A","a","b"},{"Ab","B","aB"},{"\u00c9t\u00e9","b","\u00e9t\u00e9"}}) {
        folded:=[3]Tree_Entry{}
        for name,k in names {folded[k]={name=name,kind=.File,address={0=u8(k+1)},size=1,files=1}}
        folded_bytes,folded_totals,_:=folder_encode(folded[:],context.temp_allocator)
        testing.expectf(t,folder_decode(folded_bytes,folded_totals,&out)==.Corrupt,"%v decodes",names)
        files:=[3]File{}
        for name,k in names {files[k]={path=name,kind=.File,address=empty_address()}}
        slice.sort_by(files[:],proc(a,b:File) -> bool {return a.path<b.path})
        clash:[2]string
        _,e:=tree_build(&f.s,files[:],clash=&clash)
        testing.expectf(t,e==.Invalid_Argument && clash[0]!="" && strings.equal_fold(clash[0],clash[1]),"%v builds: %v %v",names,e,clash)
    }

    index:Stat_Index
    index.rows=make([dynamic]Stat_Row,context.temp_allocator)
    index.pool=make([dynamic]u8,context.temp_allocator)
    append(&index.pool,"a.txtb/c")
    append(&index.rows,Stat_Row{size=3,mtime_ns=1,inode=2,address={0=1},path_at=0,path_len=5},Stat_Row{size=4,address={0=2},path_at=5,path_len=3,flags=STAT_RACY})
    stat_bytes,_:=stat_encode(&index,context.temp_allocator)
    expect_refused(t,stat_bytes,proc(b:[]u8) -> Error {
        index:Stat_Index
        index.rows=make([dynamic]Stat_Row,context.temp_allocator)
        index.pool=make([dynamic]u8,context.temp_allocator)
        return stat_decode(b,&index)
    },"a stat index")

    st:=Workspace_State{repo={0=1},id={0=2},op={0=3},tree={0=4},conflicts=make([dynamic]Materialized,context.temp_allocator)}
    append(&st.conflicts,Materialized{path="x/y.txt",conflict={0=5},written={0=6}})
    st.only=make([dynamic]string,context.temp_allocator)
    append(&st.only,"assets","levels/one.txt")
    state_bytes,_:=state_encode(&st,context.temp_allocator)
    back:Workspace_State
    back.conflicts=make([dynamic]Materialized,context.temp_allocator)
    back.only=make([dynamic]string,context.temp_allocator)
    testing.expect_value(t,state_decode(state_bytes,&back,context.temp_allocator),Error.None)
    testing.expectf(t,len(back.only)==2 && back.only[0]=="assets" && back.only[1]=="levels/one.txt" && len(back.conflicts)==1,"a state keeps its list: %v",back.only[:])
    expect_refused(t,state_bytes,proc(b:[]u8) -> Error {
        st:Workspace_State
        st.conflicts=make([dynamic]Materialized,context.temp_allocator)
        st.only=make([dynamic]string,context.temp_allocator)
        return state_decode(b,&st,context.temp_allocator)
    },"a workspace state",versioned=true)
    testing.expect(t,only_holds(back.only[:],"levels/one.txt") && only_holds(back.only[:],"assets/x/y.png") && only_holds(back.only[:],IGNORE_FILE) && !only_holds(back.only[:],"levels/two.txt") && !only_holds(back.only[:],"assetsx") && only_holds(nil,"any"),"what a list holds")
}

// Copies into to every chunk of what revisions reach in from: what a pull
// of them brings.
@(private="file")
objects_copy :: proc(from,to:^store.Store,revisions:[]Revision) {
    present,missing:=make([dynamic]store.Hash,context.temp_allocator),make([dynamic]store.Hash,context.temp_allocator)
    closure_walk(from,revisions,&present,&missing)
    buffer:=scratch_make()
    stack:=make([dynamic]store.Hash,context.temp_allocator)
    append(&stack,..present[:])
    for len(stack)>0 {
        x:=pop(&stack)
        bytes,e:=store.chunk_read(from,x,buffer)
        if e!=.None {continue}
        store.chunk_put(to,x,bytes)
        if n,ne:=store.node_parse(bytes);ne==.None {
            for entry in n.entries {append(&stack,entry.address)}
        }
    }
    store.commit(to)
}

// A tree that holds a mount: every walk carries its record with the folders
// and lists what it pins without following it, a list and a diff of its
// files name it by its record, and a merge takes the pin that comes after the
// other in the mounted history and leaves a conflict on pins apart. In a
// workspace the mount is the files of what it pins: written when the store
// holds them, else absent with the entry kept whole, and written once they
// come; an edit of them goes to a working change of the mounted repository
// this workspace keeps, which the mount then pins, and a commit closes it.
@(test)
a_mount_is_the_files_of_what_it_pins_and_its_edits_go_to_its_repository :: proc(t:^testing.T) {
    f,opened:=fixture(t,"kai-mount")
    if !opened {return}
    defer store.close(&f.s)
    identity:=identity_make()
    // The mounted repository, worked on in a workspace of its own: v1, then v2 on it.
    lib:=folder_of(&f,"engine")
    write(t,lib,"engine.txt","v1\n")
    m:Workspace
    if !testing.expect_value(t,workspace_create(&m,lib,&f.s,identity),Error.None) {return}
    first:=repo_working(&m.repo)
    workspace_new(&m,{first})
    write(t,lib,"engine.txt","v2\n")
    workspace_snapshot(&m)
    second:=repo_working(&m.repo)
    workspace_new(&m,{second})
    mounted:=m.repo.id
    workspace_close(&m)

    root:=folder_of(&f,"game")
    write(t,root,"a.txt","alpha")
    w:Workspace
    if !testing.expect_value(t,workspace_create(&w,root,&f.s,identity),Error.None) {return}
    defer workspace_close(&w)
    _,se:=workspace_mount_set(&w,"lib/engine",{mounted,first})
    testing.expect_value(t,se,Error.None)
    testing.expect_value(t,read(root,"lib/engine/engine.txt"),"v1\n")
    entry,_:=tree_entry(&f.s,w.state.tree,"lib/engine")
    testing.expect_value(t,entry.kind,Entry_Kind.Mount)
    files:=make([dynamic]File,context.temp_allocator)
    testing.expect_value(t,tree_files(&f.s,w.state.tree,&files,context.temp_allocator),Error.None)
    testing.expectf(t,len(files)==2 && files[1].path=="lib/engine" && files[1].kind==.Mount,"a list names the mount by its record: %v",files)
    span:=span_make()
    span_history(&f.s,&span,{repo_working(&w.repo)})
    testing.expect(t,len(span.mounts)==1 && span.mounts[0]==Mount_Pin{mounted,first} && slice.contains(span.folders[:],entry.address),"a walk carries the record and lists what it pins")
    testing.expect(t,(Walk_Item{second,.Change}) not_in span.seen,"what it pins is not walked")
    diffs:=make([dynamic]Diff,context.temp_allocator)
    testing.expect_value(t,tree_diff(&f.s,tree_of(t,&f.s,first),w.state.tree,&diffs,context.temp_allocator),Error.None)

    // A snapshot leaves the mounted files out of the tree; an edit of them
    // goes to a working change of the mounted repository on what it pinned.
    status,ste:=workspace_status(&w,context.temp_allocator)
    testing.expect_value(t,ste,Error.None)
    for d in status.changes {testing.expectf(t,!strings.has_prefix(d.path,"lib/engine/"),"no file of the mount is the workspace's: %s",d.path)}
    write(t,root,"lib/engine/engine.txt","mine\n")
    workspace_snapshot(&w)
    edited,_:=tree_entry(&f.s,w.state.tree,"lib/engine")
    pin,_,_:=mount_get(&f.s,edited.address)
    c,_:=change_get(&f.s,pin.revision,context.temp_allocator)
    testing.expectf(t,pin.repo==mounted && len(c.parents)==1 && c.parents[0]==first,"the edit is a change on the pinned one: %v",c.parents)
    testing.expect_value(t,workspace_mounts_close(&w),Error.None)
    kept,_:=tree_entry(&f.s,w.state.tree,"lib/engine")
    testing.expect(t,kept.address==edited.address,"closing the mounted change keeps the pin")

    // Pins merge by the mounted history.
    record :: proc(s:^store.Store,repo:Repo_Id,revision:Revision) -> store.Hash {
        e,_:=mount_put(s,{repo,revision})
        built,_:=tree_build(s,[]File{{path="lib/engine",kind=.Mount,address=e.address}})
        return built
    }
    base:=record(&f.s,mounted,first)
    ahead:=record(&f.s,mounted,second)
    apart:=record(&f.s,mounted,pin.revision)
    merger:=Merger{s=&f.s}
    taken,me:=tree_merge3(&merger,base,ahead,base)
    testing.expect(t,me==.None && taken==ahead,"the side that moved the pin is taken")
    taken,me=tree_merge3(&merger,ahead,ahead,base)
    testing.expect(t,me==.None && taken==base,"a pin moved back by one side is taken")
    taken,me=tree_merge3(&merger,record(&f.s,mounted,first),record(&f.s,mounted,first),ahead)
    testing.expect(t,me==.None && taken==ahead,"of two pins, the one after the other")
    taken,me=tree_merge3(&merger,base,ahead,apart)
    totals,_:=tree_totals(&f.s,taken)
    testing.expect(t,me==.None && totals.conflicts==1,"pins apart are a conflict on the entry")

    // A mount of what the store does not hold is absent, kept whole by every
    // snapshot, and written once its objects come.
    other:Fixture
    other,opened=fixture(t,"kai-mount-other")
    if !opened {return}
    defer store.close(&other.s)
    away_root:=folder_of(&other,"away")
    write(t,away_root,"x.txt","far")
    away:Workspace
    if !testing.expect_value(t,workspace_create(&away,away_root,&other.s,identity),Error.None) {return}
    far:=repo_working(&away.repo)
    workspace_new(&away,{far})
    far_repo:=away.repo.id
    workspace_close(&away)
    _,se=workspace_mount_set(&w,"vendor",{far_repo,far})
    testing.expect_value(t,se,Error.None)
    testing.expect(t,!os.exists(strings.concatenate({root,"/vendor"},context.temp_allocator)),"what the store lacks is not written")
    write(t,root,"b.txt","beta")
    workspace_snapshot(&w)
    absent,_:=tree_entry(&f.s,w.state.tree,"vendor")
    testing.expect_value(t,absent.kind,Entry_Kind.Mount)
    mounts:=make([dynamic]Mount_At,context.temp_allocator)
    gone:=make([dynamic]bool,context.temp_allocator)
    workspace_mounts(&w,&mounts,&gone)
    testing.expectf(t,len(mounts)==2 && mounts[1].path=="vendor" && gone[1] && !gone[0],"the index keeps it absent: %v %v",mounts,gone)
    objects_copy(&other.s,&f.s,{far})
    written,he:=workspace_hydrate(&w,nil)
    testing.expect(t,he==.None && written==1,"what came is written")
    testing.expect_value(t,read(root,"vendor/x.txt"),"far")
    status,ste=workspace_status(&w,context.temp_allocator)
    paths:=make([dynamic]string,context.temp_allocator)
    for d in status.changes {append(&paths,d.path)}
    testing.expectf(t,ste==.None && slice.equal(paths[:],[]string{"a.txt","b.txt","lib/engine","vendor"}),"the files of the workspace are its own and its mounts: %v",paths)

    // A mount a workspace's only leaves out leaves the disk with what it
    // drops and comes back with the list taken off.
    testing.expect_value(t,workspace_only(&w,{"a.txt"}),Error.None)
    dropped,de:=workspace_drop_unused(&w)
    testing.expectf(t,de==.None && dropped==3,"b.txt and the files of both mounts leave: %v %d",de,dropped)
    testing.expect(t,!os.exists(strings.concatenate({root,"/vendor/x.txt"},context.temp_allocator)),"a mount left out leaves the disk")
    gone_mounts:=make([dynamic]Mount_At,context.temp_allocator)
    left:=make([dynamic]bool,context.temp_allocator)
    workspace_mounts(&w,&gone_mounts,&left)
    testing.expectf(t,len(left)==2 && left[0] && left[1],"their entries stay, absent: %v",left)
    workspace_snapshot(&w)
    kept,_=tree_entry(&f.s,w.state.tree,"lib/engine")
    testing.expect(t,kept.address==edited.address,"a snapshot keeps an absent mount's pin")
    testing.expect_value(t,workspace_only(&w,{}),Error.None)
    written,he=workspace_hydrate(&w,nil)
    testing.expectf(t,he==.None && written==3,"what was dropped comes back: %v %d",he,written)
    testing.expect_value(t,read(root,"lib/engine/engine.txt"),"mine\n")
    testing.expect_value(t,read(root,"vendor/x.txt"),"far")

    // Taken out, its files leave the disk and the tree.
    _,se=workspace_mount_set(&w,"vendor",{})
    testing.expect_value(t,se,Error.None)
    testing.expect(t,!os.exists(strings.concatenate({root,"/vendor/x.txt"},context.temp_allocator)),"the files of a mount taken out leave")
}

// An address is walked once per kind it is named as: bytes that went by as a
// file hide neither the record a later entry names them as nor what that
// record names, whether the file came with the same tree, with a change's
// attachments or with what the other end is known to hold.
@(test)
an_address_named_as_two_kinds_is_walked_as_each :: proc(t:^testing.T) {
    f,opened:=fixture(t,"kai-two-kinds")
    if !opened {return}
    defer store.close(&f.s)
    identity:=identity_make()
    change :: proc(t:^testing.T,s:^store.Store,identity:^Identity,entries:[]Tree_Entry,parents:[]Revision={},attachments:[]Attachment={}) -> Revision {
        root,fe:=folder_put(s,entries)
        testing.expect_value(t,fe,Error.None)
        c:=Change{id=random_id(Change_Id),tree=root.address,author=identity.key,created=1,written=1,parents=parents,attachments=attachments,description="work"}
        revision,ce:=change_put(s,&c,identity)
        testing.expect_value(t,ce,Error.None)
        return revision
    }
    text:="alpha"
    plain,_:=store.put(&f.s,transmute([]u8)text)
    // A folder whose one file is not here.
    hollow,he:=folder_put(&f.s,{{name="gone.bin",kind=.File,address={0=5},size=9,files=1}})
    testing.expect_value(t,he,Error.None)
    hollow.name="a"
    file_of :: proc(name:string,address:store.Hash) -> Tree_Entry {return {name=name,kind=.File,address=address,size=1,files=1}}
    // A walk takes the last entry of a folder first, so `z` goes by before `a`.
    held:=change(t,&f.s,&identity,{file_of("z",hollow.address)})
    under:=change(t,&f.s,&identity,{hollow})
    cases:=[]struct{name:string,known:[]Revision,target:Revision,closure:bool}{
        {"a file and a folder of one tree",{},change(t,&f.s,&identity,{hollow,file_of("z",hollow.address)}),true},
        {"an attachment and a folder of a parent",{},change(t,&f.s,&identity,{file_of("z",plain)},{under},{{1,hollow.address}}),true},
        {"a file the other end holds and a folder",{held},under,false},
        {"a file named as a folder too",{},change(t,&f.s,&identity,{{name="a",kind=.Folder,address=plain,size=1,files=1},file_of("z",plain)}),false},
    }
    testing.expect_value(t,store.commit(&f.s),store.Error.None)
    for c in cases {
        lacking,le:=history_lacking(&f.s,c.known,c.target)
        testing.expectf(t,le==.None && lacking==1,"%s: %d lacking (%v), not the one the record hides",c.name,lacking,le)
        if !c.closure {continue}
        missing:=make([dynamic]store.Hash,context.temp_allocator)
        closure_walk(&f.s,{c.target},nil,&missing)
        testing.expectf(t,len(missing)==1 && missing[0]==store.Hash{0=5},"%s: a closure misses %d",c.name,len(missing))
    }
}

@(test)
conflicts_simplify_and_resolve_by_edit :: proc(t:^testing.T) {
    a,b,c:=Revision{0=1},Revision{0=2},Revision{0=3}
    m:=terms_make(Revision,context.temp_allocator)
    append(&m.adds,a,b)
    append(&m.removes,b)
    terms_simplify(&m)
    value,resolved:=terms_resolved(&m)
    testing.expect(t,resolved && value==a,"a side equal to the base cancels")
    clear(&m.adds);clear(&m.removes)
    append(&m.adds,a,a)
    append(&m.removes,c)
    value,resolved=terms_resolved(&m)
    testing.expect(t,resolved && value==a,"both sides made the same change")
    clear(&m.adds);clear(&m.removes)
    append(&m.adds,a,b)
    append(&m.removes,c)
    terms_simplify(&m)
    _,resolved=terms_resolved(&m)
    testing.expect(t,!resolved)

    f,ok:=fixture(t,"kai-conflicts");if !ok {return}
    defer store.close(&f.s)
    root:=folder_of(&f,"work")
    write(t,root,"f.txt","1\n2\n3\n4\n5\n")
    write(t,root,"g.txt","a\nb\nc\nd\ne\n")
    w:Workspace
    testing.expect_value(t,workspace_create(&w,root,&f.s,identity_make()),Error.None)
    defer workspace_close(&w)
    base_change:=repo_working(&w.repo)

    left,e:=workspace_new(&w,{base_change},"left")
    testing.expect_value(t,e,Error.None)
    write(t,root,"f.txt","one\n2\n3\n4\n5\n",50*time.Minute)
    write(t,root,"g.txt","A\nb\nc\nd\ne\n",50*time.Minute)
    report,_:=workspace_snapshot(&w)
    left=report.revision
    right,_:=workspace_new(&w,{base_change},"right")
    testing.expect_value(t,read(root,"f.txt"),"1\n2\n3\n4\n5\n")
    write(t,root,"f.txt","uno\n2\n3\n4\n5\n",40*time.Minute)
    write(t,root,"g.txt","a\nb\nc\nd\nE\n",40*time.Minute)
    report,_=workspace_snapshot(&w)
    right=report.revision

    merged,_:=workspace_new(&w,{left,right},"merge")
    totals,_:=tree_totals(&f.s,tree_of(t,&f.s,merged))
    testing.expect_value(t,totals.conflicts,1)
    testing.expect_value(t,read(root,"g.txt"),"A\nb\nc\nd\nE\n")
    text:=read(root,"f.txt")
    testing.expect(t,strings.contains(text,"<<<<<<< ours\none\n") && strings.contains(text,"=======\nuno\n>>>>>>> theirs\n"),text)

    // Rebasing the conflict back onto one side composes its terms: they cancel.
    tree:=tree_of(t,&f.s,merged)
    rebased,re:=tree_rebase(&w.repo.merger,tree,tree_of(t,&f.s,right),tree_of(t,&f.s,left))
    testing.expect_value(t,re,Error.None)
    rebased_totals,_:=tree_totals(&f.s,rebased)
    testing.expect_value(t,rebased_totals.conflicts,0)
    testing.expect(t,rebased==tree_of(t,&f.s,left),"the conflict and the side it came from cancel into the other side")

    // A snapshot of the untouched markers keeps the conflict; an edit resolves it.
    status,se:=workspace_status(&w,context.temp_allocator)
    testing.expect_value(t,se,Error.None)
    testing.expect_value(t,status.conflicts,1)
    write(t,root,"f.txt","both\n2\n3\n4\n5\n",30*time.Minute)
    status,_=workspace_status(&w,context.temp_allocator)
    testing.expect_value(t,status.conflicts,0)
    testing.expect_value(t,len(w.state.conflicts),0)
    files:=make([dynamic]File,context.temp_allocator)
    tree_files(&f.s,tree_of(t,&f.s,status.revision),&files,context.temp_allocator)
    testing.expect_value(t,len(files),2)
    for file in files {testing.expect(t,file.kind==.File,file.path)}
}

@(test)
every_operation_undoes :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-undo");if !ok {return}
    defer store.close(&f.s)
    r:Repo
    testing.expect_value(t,repo_create(&r,&f.s,identity_make(),random_id(Workspace_Id)),Error.None)
    defer repo_close(&r)
    first:=repo_working(&r)
    file,_:=store.put(&f.s,transmute([]u8)string("hello\n"))
    tree,_:=tree_build(&f.s,{File{path="hello.txt",kind=.File,address=file,size=6},File{path="world.txt",kind=.File,address=file,size=6}})
    other:Revision

    Step :: enum {Snapshot,Split,New,Describe,Restore,Bookmark,Rebase,Merge,Workspace,Abandon,Move_Bookmark}
    for step in Step {
        before:=r.view_address
        e:Error
        switch step {
        case .Snapshot: _,e=change_snapshot(&r,tree)
        case .Split: _,_,e=change_split(&r,repo_working(&r),{"hello.txt"})
        case .New: other,e=change_new(&r,{repo_working(&r)},"second")
        case .Describe: _,e=change_describe(&r,repo_working(&r),"described")
        case .Restore:
            c,_:=change_get(&f.s,repo_working(&r),context.temp_allocator)
            _,e=change_restore(&r,repo_working(&r),c.parents[0])
        case .Bookmark: e=bookmark_set(&r,"main",repo_working(&r))
        case .Rebase:
            side,_:=change_new(&r,{r.view.heads[0]},"side")
            before=r.view_address
            other,e=change_rebase(&r,side,{first})
        case .Merge:
            x,_:=change_new(&r,{first},"x")
            before=r.view_address
            _,e=change_new(&r,{x,other},"merge")
        case .Workspace: _,e=workspace_add_to_view(&r,random_id(Workspace_Id),r.view.heads[0])
        case .Abandon: e=change_abandon(&r,repo_working(&r))
        case .Move_Bookmark: e=bookmark_set(&r,"main",other)
        }
        testing.expectf(t,e==.None,"%v: %v",step,e)
        after:=r.view_address
        testing.expectf(t,after!=before,"%v changes the view",step)
        testing.expectf(t,op_undo(&r,r.op)==.None,"%v undoes",step)
        testing.expectf(t,r.view_address==before,"undoing %v gives the view before it",step)
        testing.expectf(t,op_undo(&r,r.op)==.None,"the undo of %v undoes",step)
        testing.expectf(t,r.view_address==after,"undoing the undo of %v gives the view after it",step)
    }

    // A merge of operations two workspaces wrote apart is the engine's: it is not undone, and an
    // undo in a workspace takes back its own operation under the merge, keeping the other's.
    second:Repo
    testing.expect_value(t,repo_open(&second,&f.s,r.id,random_id(Workspace_Id),identity_make()),Error.None)
    defer repo_close(&second)
    testing.expect_value(t,bookmark_set(&second,"theirs",first),Error.None)
    testing.expect_value(t,bookmark_set(&r,"ours",first),Error.None)
    own:=r.op
    testing.expect_value(t,repo_refresh(&r),Error.None)
    merge,_:=op_get(&f.s,r.op,context.temp_allocator)
    testing.expect_value(t,merge.kind,Op_Kind.Merge)
    merged:=r.view_address
    testing.expect_value(t,op_undo(&r,r.op),Error.Merged)
    testing.expect(t,r.view_address==merged,"a refused undo changes nothing")
    target,te:=op_undo_target(&r)
    testing.expect(t,te==.None && target==own,"the undo takes back this workspace's operation under the merge")
    testing.expect_value(t,op_undo(&r,target),Error.None)
    testing.expect(t,view_bookmark(&r.view,"ours")==nil && view_bookmark(&r.view,"theirs")!=nil,"what the other workspace did stays")

    // A restore of paths refuses one that is no path of a project or that names no file of either
    // change, says which, and runs no operation.
    Refused :: struct {path,says:string}
    op:=r.op
    for x in ([]Refused{{"../hello.txt","not a path"},{"hello.txt/","not a path"},{"nope.txt","neither change holds"}}) {
        why:string
        _,e:=change_restore(&r,repo_working(&r),first,{x.path},&why)
        testing.expectf(t,e==.Invalid_Argument && strings.contains(why,x.path) && strings.contains(why,x.says) && r.op==op,"%s: %v %q",x.path,e,why)
    }
}

// A row of undos walks back one operation each and a row of redos walks
// forward again, to any depth: each gives the view the repository had there.
// A redo with no undo under it is Missing, an undo past the first operation
// is refused, new work after an undo leaves nothing to redo, and the log of
// operations marks those a redo would bring again.
@(test)
undo_walks_back_and_redo_walks_forward :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-undo-deep");if !ok {return}
    defer store.close(&f.s)
    r:Repo
    testing.expect_value(t,repo_create(&r,&f.s,identity_make(),random_id(Workspace_Id)),Error.None)
    defer repo_close(&r)
    STEPS :: 5
    views,ops:[STEPS+1]store.Hash
    views[0],ops[0]=r.view_address,r.op
    for k in 1..=STEPS {
        _,e:=change_describe(&r,repo_working(&r),fmt.tprintf("step %d",k))
        testing.expect_value(t,e,Error.None)
        views[k],ops[k]=r.view_address,r.op
    }
    step :: proc(r:^Repo,redo:bool) -> Error {
        target:store.Hash
        if redo {target=op_redo_target(r) or_return} else {target=op_undo_target(r) or_return}
        return op_undo(r,target)
    }
    // back and forward: how many of each, and the step the repository is on after them.
    Walk :: struct {back,forward,at:int}
    walks:=[?]Walk{{1,1,STEPS},{3,3,STEPS},{STEPS,STEPS,STEPS},{3,1,STEPS-2},{2,0,STEPS-4},{0,4,STEPS},{STEPS,2,2},{0,3,STEPS}}
    at:=STEPS
    for w,i in walks {
        for _ in 0..<w.back {
            testing.expectf(t,step(&r,false)==.None,"walk %d: undo from step %d",i,at)
            at-=1
            testing.expectf(t,r.view_address==views[at],"walk %d: an undo gives the view of step %d",i,at)
        }
        for _ in 0..<w.forward {
            testing.expectf(t,step(&r,true)==.None,"walk %d: redo from step %d",i,at)
            at+=1
            testing.expectf(t,r.view_address==views[at],"walk %d: a redo gives the view of step %d",i,at)
        }
        testing.expectf(t,at==w.at,"walk %d ends on step %d, not %d",i,w.at,at)
    }
    testing.expect_value(t,step(&r,true),Error.Missing)
    testing.expect(t,r.view_address==views[STEPS],"a refused redo changes nothing")

    // Down to an operation: one undo takes back every operation since it, the log marks each,
    // and one redo does them all again. Standing there, or named an operation the walk does
    // not pass, it is refused and changes nothing.
    for to in ([]int{STEPS-1,2,0}) {
        steps,e:=op_undo_to(&r,ops[to])
        testing.expectf(t,e==.None && steps==STEPS-to && r.view_address==views[to],"down to step %d: %v, %d taken back",to,e,steps)
        rows:=make([dynamic]Op_Row,context.temp_allocator)
        testing.expect_value(t,op_log(&r,0,&rows,context.temp_allocator),Error.None)
        marked:=0
        for row in rows {marked+=int(row.undone)}
        testing.expectf(t,marked==steps,"down to step %d: the log marks %d of the %d taken back",to,marked,steps)
        _,again:=op_undo_to(&r,ops[to])
        testing.expectf(t,again==.Invalid_Argument && r.view_address==views[to],"standing on step %d, nothing is since it: %v",to,again)
        testing.expectf(t,step(&r,true)==.None && r.view_address==views[STEPS],"one redo is back from step %d",to)
        testing.expect_value(t,step(&r,true),Error.Missing)
    }
    _,off:=op_undo_to(&r,store.Hash{0=1})
    testing.expect(t,off==.Invalid_Argument && r.view_address==views[STEPS],"an operation the walk does not pass")

    for _ in 0..<2 {testing.expect_value(t,step(&r,false),Error.None)}
    rows:=make([dynamic]Op_Row,context.temp_allocator)
    testing.expect_value(t,op_log(&r,0,&rows,context.temp_allocator),Error.None)
    undone:=0
    for row in rows {undone+=int(row.undone)}
    testing.expectf(t,undone==2 && rows[0].address==r.op && strings.has_prefix(rows[0].op.description,"undo: "),"the log marks what two undos took back: %d of %d rows",undone,len(rows))
    for row,i in rows[1:] {testing.expectf(t,row.op.time<=rows[i].op.time,"the log is newest first at row %d",i+1)}
    short:=make([dynamic]Op_Row,context.temp_allocator)
    testing.expect_value(t,op_log(&r,3,&short,context.temp_allocator),Error.None)
    testing.expect_value(t,len(short),3)

    // New work on top of two undos: what they took back is no longer redone, and an undo takes the new work back first.
    testing.expect_value(t,bookmark_set(&r,"kept",repo_working(&r)),Error.None)
    testing.expect_value(t,step(&r,true),Error.Missing)
    testing.expect_value(t,step(&r,false),Error.None)
    testing.expect(t,r.view_address==views[STEPS-2] && view_bookmark(&r.view,"kept")==nil,"the undo takes back the new work")
    testing.expect_value(t,step(&r,false),Error.None)
    testing.expect(t,r.view_address==views[STEPS-3],"then goes on back from where the undos had left it")
    for _ in 0..<STEPS-3 {testing.expect_value(t,step(&r,false),Error.None)}
    testing.expect(t,r.view_address==views[0],"down to the view the repository began with")
    testing.expect_value(t,step(&r,false),Error.Invalid_Argument)
}

// A working change a new one leaves behind goes from the view when it holds
// nothing: no file of its own, no description, no bookmark, and the new change
// is not on it. Anything else stays visible.
@(test)
a_working_change_left_empty_goes_from_the_view :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-left-empty");if !ok {return}
    defer store.close(&f.s)
    file,_:=store.put(&f.s,transmute([]u8)string("hello\n"))
    tree,_:=tree_build(&f.s,{File{path="hello.txt",kind=.File,address=file,size=6}})
    Left :: enum {Empty,Described,With_A_File,Bookmarked,Under_The_New_One}
    stays:=[Left]bool{.Empty=false,.Described=true,.With_A_File=true,.Bookmarked=true,.Under_The_New_One=true}
    for left in Left {
        r:Repo
        testing.expect_value(t,repo_create(&r,&f.s,identity_make(),random_id(Workspace_Id)),Error.None)
        defer repo_close(&r)
        root:=repo_working(&r)
        _,se:=change_snapshot(&r,tree)
        testing.expect_value(t,se,Error.None)
        base:=repo_working(&r)
        testing.expect(t,base!=root)
        working,ne:=change_new(&r,{base})
        testing.expect_value(t,ne,Error.None)
        on:=base
        switch left {
        case .Empty:
        case .Described: working,_=change_describe(&r,working,"kept")
        case .With_A_File:
            empty,_:=tree_empty(&f.s)
            working,_=change_snapshot(&r,empty)
        case .Bookmarked: testing.expect_value(t,bookmark_set(&r,"here",working),Error.None)
        case .Under_The_New_One: on=working
        }
        next,e:=change_new(&r,{on})
        testing.expectf(t,e==.None,"%v: %v",left,e)
        testing.expectf(t,slice.contains(r.view.heads[:],working)==(stays[left] && left!=.Under_The_New_One),"%v: whether the change left is a head",left)
        testing.expectf(t,len(r.view.heads)==(stays[left] && left!=.Under_The_New_One?2:1) && slice.contains(r.view.heads[:],next),"%v: the heads are %d",left,len(r.view.heads))
        if !stays[left] {
            testing.expectf(t,op_undo(&r,r.op)==.None && slice.contains(r.view.heads[:],working),"%v: an undo brings the change back",left)
        }
    }
}

// A prune keeps what the workspaces' refs name and the operations of the
// last OP_RETENTION: the sweep after it reclaims the operations past it and
// the revisions only they reached, keeps what a view or a device's ref
// reaches, and undo works after the prune and refuses to cross it.
@(test)
a_prune_drops_old_operations_and_the_sweep_reclaims_what_only_they_reached :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-prune");if !ok {return}
    defer store.close(&f.s)
    identity:=identity_make()
    r:Repo
    testing.expect_value(t,repo_create(&r,&f.s,identity,random_id(Workspace_Id)),Error.None)
    defer repo_close(&r)
    tree :: proc(s:^store.Store,text:string) -> store.Hash {
        file,_:=store.put(s,transmute([]u8)text)
        root,_:=tree_build(s,{File{path="a.txt",kind=.File,address=file,size=u64(len(text))}})
        return root
    }
    // The working copy written twice: old operations alone reach its first revision.
    first,_:=change_snapshot(&r,tree(&f.s,"first\n"))
    kept,_:=change_snapshot(&r,tree(&f.s,"kept\n"))
    testing.expect_value(t,bookmark_set(&r,"main",kept),Error.None)
    // What a change attaches is kept as its tree is, and so is what a kept view's change attaches.
    attached,ae:=store.put(&f.s,transmute([]u8)string("an agent's turn"))
    testing.expect_value(t,ae,store.Error.None)
    attached_kept,ake:=store.put(&f.s,transmute([]u8)string("a turn of the working copy"))
    testing.expect_value(t,ake,store.Error.None)
    working:=change_get(&f.s,repo_working(&r),context.temp_allocator) or_else Change{}
    working.attachments={{1,attached_kept}}
    rewrite_tx,_:=tx_begin(&r)
    testing.expect_value(t,change_sign_as(&working,&r.identity),Error.None)
    working_revision,we:=change_put(&f.s,&working,&r.identity)
    testing.expect_value(t,we,Error.None)
    testing.expect_value(t,tx_rewrite(&rewrite_tx,repo_working(&r),working_revision),Error.None)
    testing.expect_value(t,tx_commit(&rewrite_tx,.Snapshot,"attach"),Error.None)
    kept=working_revision
    published_change:=Change{id=random_id(Change_Id),tree=tree(&f.s,"published\n"),author=identity.key,created=1,written=1,attachments={{1,attached}},description="only the shared bookmarks name it"}
    published,_:=change_put(&f.s,&published_change,&identity)
    sealed :: proc(t:^testing.T,s:^store.Store,text:string) -> store.Hash {
        address,e:=store.put(s,transmute([]u8)text)
        testing.expect_value(t,e,store.Error.None)
        return address
    }
    // What a server said of a repository names a revision no view does.
    testing.expect_value(t,told_set(&f.s,"refs-test",{published},{1,2,3}),Error.None)
    loose:=sealed(t,&f.s,"what nothing names")
    before:=r.op
    old:=make([dynamic]store.Hash,context.temp_allocator)
    testing.expect_value(t,op_retained(&f.s,{r.op},&old),Error.None)
    testing.expect_value(t,store.commit(&f.s),store.Error.None)

    // A day past the retention, every operation so far is old.
    later:=time.now()._nsec+OP_RETENTION+i64(24*time.Hour)
    prune :: proc(t:^testing.T,s:^store.Store,now:i64) {
        testing.expect_value(t,store_prune(s,now),Error.None)
        live:=make([dynamic]store.Hash,context.temp_allocator)
        testing.expect_value(t,store_live(s,&live),Error.None)
        _,e:=store.sweep(s,live[:],{now=time.Time{_nsec=now},reclaim=true})
        testing.expect_value(t,e,store.Error.None)
    }
    prune(t,&f.s,later)
    testing.expect_value(t,repo_refresh(&r),Error.None)
    newest,_:=op_get(&f.s,r.op,context.temp_allocator)
    testing.expect_value(t,newest.kind,Op_Kind.Prune)
    for op in old {testing.expectf(t,object_present(&f.s,op)==(op==before),"%v: only the operation the workspace's ref names stays",op)}
    testing.expect(t,!object_present(&f.s,first),"a revision only old operations reached is reclaimed")
    testing.expect(t,!object_present(&f.s,loose),"an object nothing reaches is reclaimed")
    told,doc,te:=told_get(&f.s,"refs-test")
    testing.expect(t,te==.None && len(told)==1 && told[0]==published && len(doc)==3,"what a server said stays as it was kept")
    testing.expect(t,object_present(&f.s,attached) && object_present(&f.s,attached_kept),"what a kept change attaches survives the sweep")
    for revision in ([]Revision{kept,published,repo_working(&r)}) {
        files:=make([dynamic]File,context.temp_allocator)
        c,ce:=change_get(&f.s,revision,context.temp_allocator)
        testing.expect(t,ce==.None && tree_files(&f.s,c.tree,&files,context.temp_allocator)==.None,"what a view or the shared bookmarks reach stays whole")
    }

    // After the prune every operation undoes; the prune and what came before it do not,
    // one at a time or down to an operation.
    testing.expect_value(t,op_undo(&r,r.op),Error.Pruned)
    testing.expect_value(t,op_undo(&r,before),Error.Pruned)
    _,walked:=op_undo_target(&r)
    testing.expect_value(t,walked,Error.Pruned)
    view:=r.view_address
    _,e:=change_describe(&r,repo_working(&r),"after the prune")
    testing.expect_value(t,e,Error.None)
    after:=r.view_address
    _,across:=op_undo_to(&r,before)
    testing.expect(t,across==.Pruned && r.view_address==after,"an undo down to an operation before the prune is refused and changes nothing")
    testing.expect_value(t,op_undo(&r,r.op),Error.None)
    testing.expect(t,r.view_address==view,"the operation after the prune undoes")
    testing.expect_value(t,op_undo(&r,r.op),Error.None)
    testing.expect(t,r.view_address==after,"and its undo too")
    // A second prune within the retention keeps what the first kept since.
    prune(t,&f.s,later+1)
    testing.expect_value(t,repo_refresh(&r),Error.None)
    testing.expect(t,object_present(&f.s,newest.view),"the operations of the last 30 days stay")
}

@(test)
op_heads_of_two_workspaces_merge :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-op-heads");if !ok {return}
    defer store.close(&f.s)
    root_a,root_b:=folder_of(&f,"a"),folder_of(&f,"b")
    write(t,root_a,"readme.txt","shared\n")
    a,b:Workspace
    testing.expect_value(t,workspace_create(&a,root_a,&f.s,identity_make()),Error.None)
    defer workspace_close(&a)
    testing.expect_value(t,workspace_add(&b,root_b,&f.s,root_a,identity_make()),Error.None)
    defer workspace_close(&b)
    testing.expect_value(t,read(root_b,"readme.txt"),"shared\n")
    testing.expect_value(t,repo_refresh(&a.repo),Error.None)
    testing.expect(t,a.repo.view_address==b.repo.view_address)

    // Each writes an operation without seeing the other's.
    testing.expect_value(t,bookmark_set(&a.repo,"from-a",repo_working(&a.repo)),Error.None)
    testing.expect_value(t,bookmark_set(&b.repo,"from-b",repo_working(&b.repo)),Error.None)
    refs,_:=store.ref_list(&f.s,a.repo.namespace,context.temp_allocator)
    ops:=0
    for ref in refs {if strings.has_prefix(ref.name,"ws-") {ops+=1}}
    testing.expect_value(t,ops,2)

    testing.expect_value(t,repo_refresh(&a.repo),Error.None)
    merged,_:=op_get(&f.s,a.repo.op,context.temp_allocator)
    testing.expect_value(t,merged.kind,Op_Kind.Merge)
    testing.expect_value(t,len(merged.parents),2)
    testing.expect(t,view_bookmark(&a.repo.view,"from-a")!=nil && view_bookmark(&a.repo.view,"from-b")!=nil,"the merged view keeps both")
    testing.expect_value(t,len(a.repo.view.workspaces),2)

    // The other workspace reads the merge as its newest operation.
    testing.expect_value(t,repo_refresh(&b.repo),Error.None)
    testing.expect(t,b.repo.op==a.repo.op && b.repo.view_address==a.repo.view_address)

    // Undoing the merge itself would drop what one side did: it is refused. An undo in a
    // workspace takes back its own operation under it, and the view keeps the other's.
    testing.expect_value(t,op_undo(&b.repo,b.repo.op),Error.Merged)
    target,te:=op_undo_target(&b.repo)
    testing.expect_value(t,te,Error.None)
    undone,_:=op_get(&f.s,target,context.temp_allocator)
    testing.expect(t,undone.workspace==b.repo.workspace && undone.kind==.Bookmark,"b's own bookmark")
    testing.expect_value(t,op_undo(&b.repo,target),Error.None)
    testing.expect(t,view_bookmark(&b.repo.view,"from-b")==nil && view_bookmark(&b.repo.view,"from-a")!=nil,"only b's operation is taken back")
    testing.expect_value(t,len(b.repo.view.workspaces),2)

    // a writes another operation apart and b reads both: under that merge b's redo still
    // takes its own undo back and keeps what a did, and the undo after it is b's bookmark again.
    testing.expect_value(t,bookmark_set(&a.repo,"later-a",repo_working(&a.repo)),Error.None)
    testing.expect_value(t,repo_refresh(&b.repo),Error.None)
    merged,_=op_get(&f.s,b.repo.op,context.temp_allocator)
    testing.expect_value(t,merged.kind,Op_Kind.Merge)
    redo,re:=op_redo_target(&b.repo)
    redone,_:=op_get(&f.s,redo,context.temp_allocator)
    testing.expect(t,re==.None && redone.kind==.Undo && redone.workspace==b.repo.workspace,"b's undo, under the merge")
    testing.expect_value(t,op_undo(&b.repo,redo),Error.None)
    testing.expect(t,view_bookmark(&b.repo.view,"from-b")!=nil && view_bookmark(&b.repo.view,"from-a")!=nil && view_bookmark(&b.repo.view,"later-a")!=nil,"the redo brings b's bookmark and keeps a's")
    _,re=op_redo_target(&b.repo)
    testing.expect_value(t,re,Error.Missing)
    target,te=op_undo_target(&b.repo)
    undone,_=op_get(&f.s,target,context.temp_allocator)
    testing.expect(t,te==.None && undone.workspace==b.repo.workspace && undone.kind==.Bookmark,"b's own bookmark again, past its undo, its redo and both merges")
    // a, which undid nothing, has nothing to redo under what it read of b.
    testing.expect_value(t,repo_refresh(&a.repo),Error.None)
    _,re=op_redo_target(&a.repo)
    testing.expect_value(t,re,Error.Missing)
    target,te=op_undo_target(&a.repo)
    undone,_=op_get(&f.s,target,context.temp_allocator)
    testing.expect(t,te==.None && undone.workspace==a.repo.workspace && undone.description!="" && undone.kind==.Bookmark,"a's own newest bookmark")
}

@(test)
a_switch_cut_midway_recovers_on_status :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-switch");if !ok {return}
    defer store.close(&f.s)
    root:=folder_of(&f,"work")
    write(t,root,"a.txt","a1")
    write(t,root,"b.txt","b1")
    write(t,root,"c/d.txt","d1")
    identity:=identity_make()
    w:Workspace
    testing.expect_value(t,workspace_create(&w,root,&f.s,identity),Error.None)
    one:=repo_working(&w.repo)
    two,_:=workspace_new(&w,{one})
    write(t,root,"a.txt","a2",50*time.Minute)
    write(t,root,"b.txt","b2",50*time.Minute)
    write(t,root,"c/d.txt","d2",50*time.Minute)
    write(t,root,"e.txt","e2",50*time.Minute)
    report,_:=workspace_snapshot(&w)
    two=report.revision

    w.cut_after=2
    testing.expect_value(t,workspace_switch(&w,one),Error.Io)
    workspace_close(&w)
    changed:=0
    for p in ([]string{"a.txt","b.txt","c/d.txt","e.txt"}) {
        if strings.has_suffix(read(root,p),"1") || read(root,p)=="<missing>" {changed+=1}
    }
    testing.expect_value(t,changed,2)

    testing.expect_value(t,workspace_open(&w,root,&f.s,identity),Error.None)
    defer workspace_close(&w)
    status,e:=workspace_status(&w,context.temp_allocator)
    testing.expect_value(t,e,Error.None)
    testing.expect(t,status.recovered,"the cut switch is finished")
    testing.expect(t,status.revision==one,"the working copy is the change switched to")
    testing.expect_value(t,read(root,"a.txt"),"a1")
    testing.expect_value(t,read(root,"b.txt"),"b1")
    testing.expect_value(t,read(root,"c/d.txt"),"d1")
    testing.expect_value(t,read(root,"e.txt"),"<missing>")
    testing.expect(t,w.state.target=={},"no switch is left under way")
    _=two

    // What a list of projects shows of the workspace, read without opening it: its working
    // change, and a bookmark on it once one points there.
    change,bookmark,on:=workspace_working_of(&f.s,root)
    one_change,_:=change_get(&f.s,one,context.temp_allocator)
    testing.expect(t,on && change==one_change.id && bookmark=="","the working change, read without opening the workspace")
    testing.expect_value(t,bookmark_set(&w.repo,"main",one),Error.None)
    _,bookmark,on=workspace_working_of(&f.s,root)
    testing.expect_value(t,bookmark,"main")
    _,_,on=workspace_working_of(&f.s,folder_of(&f,"none"))
    testing.expect(t,!on,"a folder that is no workspace shows nothing")

    // A snapshot whose commit is cut leaves the index in memory as it was.
    write(t,root,"a.txt","a1")
    write(t,root,"b.txt","b1")
    write(t,root,"c/d.txt","d1")
    _,e=workspace_snapshot(&w)
    testing.expect_value(t,e,Error.None)
    rows:=slice.clone(w.index.rows[:],context.temp_allocator)
    write(t,root,"b.txt","b3",40*time.Minute)
    w.repo.cut_commit=true
    _,e=workspace_snapshot(&w)
    testing.expect(t,e!=.None,"a snapshot whose commit is cut fails")
    testing.expect(t,slice.equal(rows,w.index.rows[:]),"the index is the one before the failed snapshot")
    write(t,root,"b.txt","b1")
    _,e=workspace_snapshot(&w)
    testing.expect_value(t,e,Error.None)

    // A workspace whose sibling is this one clones a file the sibling's index row says it
    // holds without reading it (a.txt, rewritten in place with the row's size, time and
    // inode, comes as the sibling has it), and takes from the store one edited since (b.txt).
    row,_:=stat_find(&w.index,"a.txt")
    a_path:=strings.concatenate({root,"/a.txt"},context.temp_allocator)
    testing.expect(t,os.write_entire_file(a_path,transmute([]u8)string("A1"))==nil)
    settled:=time.unix(0,row.mtime_ns)
    testing.expect(t,os.change_times(a_path,settled,settled)==nil)
    write(t,root,"b.txt","bX",20*time.Minute)
    sibling_root:=folder_of(&f,"sibling")
    v:Workspace
    testing.expect_value(t,workspace_add(&v,sibling_root,w.repo.s,root,identity,{sibling=root}),Error.None)
    testing.expect_value(t,workspace_switch(&v,one),Error.None)
    // Where the file system clones, the sibling's file is taken by its row with no read of its
    // bytes; where it does not, the store writes it.
    probe:=strings.concatenate({sibling_root,"/probe"},context.temp_allocator)
    cloned:=file_clone(a_path,probe)==.None
    os.remove(probe)
    testing.expect_value(t,read(sibling_root,"a.txt"),cloned?"A1":"a1")
    testing.expect_value(t,read(sibling_root,"b.txt"),"b1")
    testing.expect_value(t,read(sibling_root,"c/d.txt"),"d1")
    workspace_close(&v)

    // A switch between trees whose names sort apart by folder and by whole path (a folder's
    // walk gives a/x before a-b, the bytes after it) keeps the stat index in order, both ways:
    // the workspace opens again and snapshots.
    order_root:=folder_of(&f,"order")
    names:=[]string{"a-b","a/x","a.b","a0","Z/x","a/y/z","Z-"}
    for p in names {write(t,order_root,p,"1")}
    u:Workspace
    testing.expect_value(t,workspace_create(&u,order_root,&f.s,identity),Error.None)
    first:=repo_working(&u.repo)
    _,ne:=workspace_new(&u,{first})
    testing.expect_value(t,ne,Error.None)
    for p in names {write(t,order_root,p,"2",50*time.Minute)}
    write(t,order_root,"a/w","2",50*time.Minute)
    write(t,order_root,"a-c","2",50*time.Minute)
    later_report,le:=workspace_snapshot(&u)
    testing.expect_value(t,le,Error.None)
    for target in ([]Revision{first,later_report.revision}) {
        testing.expect_value(t,workspace_switch(&u,target),Error.None)
        saved:Stat_Index
        saved.rows.allocator,saved.pool.allocator=context.temp_allocator,context.temp_allocator
        testing.expect(t,index_read(&f.s,u.repo.namespace,u.repo.workspace,&saved) && len(saved.rows)==len(u.index.rows),"the index a switch saved reads again")
        kept:=0
        for row in u.index.rows {kept+=int(row.path_len)}
        testing.expect(t,len(u.index.pool)<=2*kept,"the paths of removed rows leave the pool")
        workspace_close(&u)
        testing.expect_value(t,workspace_open(&u,order_root,&f.s,identity),Error.None)
        report,se:=workspace_snapshot(&u)
        testing.expect_value(t,se,Error.None)
        testing.expect(t,report.revision==target,"the switched files snapshot as the target's")
        for row,k in u.index.rows {
            if k>0 {testing.expect(t,stat_path(&u.index,u.index.rows[k-1])<stat_path(&u.index,row),"the index is in the order of its paths")}
        }
    }
    testing.expect_value(t,read(order_root,"a-c"),"2")
    workspace_close(&u)

    // The folder opened with a store that never held its repository says so.
    workspace_close(&w)
    other,oe:=store.open(strings.concatenate({f.folder,"/other"},context.temp_allocator))
    testing.expect_value(t,oe,store.Error.None)
    defer store.close(&other)
    testing.expect_value(t,workspace_open(&w,root,&other,identity_make()),Error.Other_Store)
}

// A change splits by paths in one operation: the first half keeps its id,
// parents and description with the files picked over its parents and a
// conflict it inherits; the second, on it, keeps the whole tree, and what
// pointed at the change follows it. What is not a file the change touched is
// refused with why. One undo gives the view before; an edit on disk after the
// last snapshot reaches the next one.
@(test)
a_change_splits_by_paths_and_undoes_in_one_operation :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-split");if !ok {return}
    defer store.close(&f.s)
    alice,bob:=identity_make(),identity_make()
    root,other:=folder_of(&f,"a"),folder_of(&f,"b")
    for file in ([][2]string{{"keep.txt","keep"},{"edit.txt","v1"},{"gone.txt","bye"},{"art/a.txt","a1"},{"art/b.txt","b1"},{"d","dee"},{"f.txt","1\n2\n3\n"}}) {
        write(t,root,file[0],file[1])
    }
    w,b:Workspace
    if !testing.expect_value(t,workspace_create(&w,root,&f.s,alice),Error.None) {return}
    defer workspace_close(&w)
    origin:=repo_working(&w.repo)

    // A merge whose f.txt is in conflict, and on it the work to split.
    left,_:=workspace_new(&w,{origin})
    write(t,root,"f.txt","one\n2\n3\n",50*time.Minute)
    report,_:=workspace_snapshot(&w)
    left=report.revision
    _,_=workspace_new(&w,{origin})
    write(t,root,"f.txt","uno\n2\n3\n",50*time.Minute)
    report,_=workspace_snapshot(&w)
    right:=report.revision
    _,e:=workspace_new(&w,{left,right},"work")
    testing.expect_value(t,e,Error.None)
    write(t,root,"edit.txt","v2",40*time.Minute)
    write(t,root,"new.txt","new",40*time.Minute)
    write(t,root,"art/a.txt","a2",40*time.Minute)
    write(t,root,"art/c.txt","c2",40*time.Minute)
    os.remove(strings.concatenate({root,"/gone.txt"},context.temp_allocator))
    os.remove(strings.concatenate({root,"/d"},context.temp_allocator))
    write(t,root,"d/x.txt","x",40*time.Minute)
    report,e=workspace_snapshot(&w)
    testing.expect_value(t,e,Error.None)
    split:=report.revision
    before_split,_:=change_get(&f.s,split,context.temp_allocator)
    totals,_:=tree_totals(&f.s,before_split.tree)
    testing.expect_value(t,totals.conflicts,1)

    // A bookmark and a child on it, and another workspace, of another key, on it too.
    testing.expect_value(t,bookmark_set(&w.repo,"wip",split),Error.None)
    child,_:=change_new(&w.repo,{split},"child")
    testing.expect_value(t,workspace_switch(&w,split),Error.None)
    testing.expect_value(t,workspace_add(&b,other,w.repo.s,w.root,bob),Error.None)
    defer workspace_close(&b)
    testing.expect_value(t,workspace_switch(&b,split),Error.None)

    Refusal :: struct {paths:[]string,says:string}
    refusals:=[]Refusal{
        {nil,"no path picked"},
        {{"art/../x"},"not a path"},
        {{"missing.txt"},"did not add, change or remove"},
        {{"f.txt"},"did not add, change or remove"},          // a conflict it inherits
        {{"edit.txt","gone.txt","new.txt","art","d","d/x.txt"},"leave at least one"},
        {{"d/x.txt"},"d and d/x.txt"},
    }
    for refusal in refusals {
        why:string
        _,_,re:=change_split(&b.repo,split,refusal.paths,nil,&why)
        testing.expectf(t,re==.Invalid_Argument && strings.contains(why,refusal.says),"%v: %v %q",refusal.paths,re,why)
    }

    // An edit on disk after the last snapshot.
    write(t,root,"edit.txt","v3, on disk",30*time.Minute)
    before:=b.repo.view_address
    why:string
    // A split cut after its objects and before its commit moved nothing.
    b.repo.cut_commit=true
    cut_first,_,ce:=change_split(&b.repo,split,{"new.txt","gone.txt","art","d","d/x.txt"},nil,&why)
    testing.expect_value(t,ce,Error.Io)
    testing.expect(t,b.repo.view_address==before && cut_first!={},"the view is the one before the cut split")
    first,second,se:=change_split(&b.repo,split,{"new.txt","gone.txt","art","d","d/x.txt"},nil,&why)
    if !testing.expectf(t,se==.None,"%v %s",se,why) {return}
    after:=b.repo.view_address
    op,_:=op_get(&f.s,b.repo.op,context.temp_allocator)
    testing.expect(t,op.kind==.Rewrite && len(op.parents)==1,"one operation")
    a,_:=change_get(&f.s,first,context.temp_allocator)
    z,_:=change_get(&f.s,second,context.temp_allocator)
    testing.expect(t,a.id==before_split.id && a.created==before_split.created && a.description=="work" && slice.equal(a.parents,before_split.parents),"the first keeps the change's id, parents and text")
    testing.expect(t,a.author==bob.key && slice.contains(a.coauthors,alice.key),"the author that did not sign is a coauthor")
    testing.expect(t,z.id!=a.id && z.description=="" && len(z.parents)==1 && z.parents[0]==first && z.tree==before_split.tree,"the second is the whole tree on the first")
    paths_of :: proc(s:^store.Store,from,to:store.Hash) -> string {
        diffs:=make([dynamic]Diff,context.temp_allocator)
        tree_diff(s,from,to,&diffs,context.temp_allocator)
        names:=make([dynamic]string,context.temp_allocator)
        for d in diffs {append(&names,d.path)}
        return strings.join(names[:]," ",context.temp_allocator)
    }
    base,_:=parents_tree(&b.repo,a.parents)
    testing.expect_value(t,paths_of(&f.s,base,a.tree),"art/a.txt art/c.txt d d/x.txt gone.txt new.txt")
    testing.expect_value(t,paths_of(&f.s,a.tree,z.tree),"edit.txt")
    totals,_=tree_totals(&f.s,a.tree)
    testing.expect_value(t,totals.conflicts,1)
    testing.expect(t,view_workspace(&b.repo.view,w.repo.workspace)==second && view_workspace(&b.repo.view,b.repo.workspace)==second,"both workspaces are on the second")
    mark:=view_bookmark(&b.repo.view,"wip")
    value,_:=terms_resolved(&mark.terms)
    testing.expect(t,value==second,"the bookmark follows the second")
    testing.expect(t,!slice.contains(b.repo.view.heads[:],split) && !slice.contains(b.repo.view.heads[:],first))
    moved:Revision
    for h in b.repo.view.heads {
        if c,_:=change_get(&f.s,h,context.temp_allocator);c.description=="child" {moved=h}
    }
    moved_change,_:=change_get(&f.s,moved,context.temp_allocator)
    testing.expect(t,moved!=child && len(moved_change.parents)==1 && moved_change.parents[0]==second && moved_change.tree==tree_of(t,&f.s,child),"the child moves onto the second as it was")

    testing.expect_value(t,op_undo(&b.repo,b.repo.op),Error.None)
    testing.expect(t,b.repo.view_address==before,"one undo gives the view before the split")
    testing.expect_value(t,op_undo(&b.repo,b.repo.op),Error.None)
    testing.expect(t,b.repo.view_address==after,"undoing the undo splits again")

    // The working copy kept its files, and the edit on disk reaches the second.
    testing.expect_value(t,read(root,"edit.txt"),"v3, on disk")
    report,e=workspace_snapshot(&w)
    testing.expect_value(t,e,Error.None)
    now,_:=change_get(&f.s,report.revision,context.temp_allocator)
    testing.expect(t,now.id==z.id && now.parents[0]==first,"the working copy is the second")
    testing.expect_value(t,paths_of(&f.s,z.tree,now.tree),"edit.txt")
}

@(test)
kai_imports_stay_engine_agnostic :: proc(t:^testing.T) {
    folder,_:=os.split_path(#file)
    listed,e:=os.read_all_directory_by_path(folder,context.temp_allocator)
    testing.expect(t,e==nil)
    allowed_exact:=[]string{"mirai:store","mirai:net"}
    sources:=0
    for info in listed {
        if !strings.has_suffix(info.name,".odin") {continue}
        sources+=1
        bytes,_:=os.read_entire_file(info.fullpath,context.temp_allocator)
        for line in strings.split_lines(string(bytes),context.temp_allocator) {
            trimmed:=strings.trim_space(line)
            if !strings.has_prefix(trimmed,"import ") {continue}
            quote:=strings.index_byte(trimmed,'"')
            end:=strings.last_index_byte(trimmed,'"')
            if quote<0 || end<=quote {continue}
            path:=trimmed[quote+1:end]
            ok:=strings.has_prefix(path,"base:") || strings.has_prefix(path,"core:") || strings.has_prefix(path,"mirai:std/") || slice.contains(allowed_exact,path)
            testing.expectf(t,ok,"%s imports %s: kai stays engine-agnostic",info.name,path)
        }
    }
    testing.expect(t,sources>5)
}

// Moves revision onto other parents.
change_rebase :: proc(r:^Repo,revision:Revision,onto:[]Revision) -> (rewritten:Revision,error:Error) {
    if len(onto)==0 || len(onto)>PARENTS_MAX {return {},.Invalid_Argument}
    c:=change_get(r.s,revision,context.temp_allocator) or_return
    from_tree:=parents_tree(r,c.parents) or_return
    onto_tree:=parents_tree(r,onto) or_return
    tree:=tree_rebase(&r.merger,c.tree,from_tree,onto_tree) or_return
    tx:=tx_begin(r) or_return
    c.parents=onto
    c.tree=tree
    c.written=time.now()._nsec
    change_sign_as(&c,&r.identity) or_return
    rewritten=change_put(r.s,&c,&r.identity) or_return
    tx_rewrite(&tx,revision,rewritten) or_return
    if _,e:=append(&tx.view.heads,rewritten);e!=nil {return {},.Out_Of_Memory}
    tx_commit(&tx,.Rewrite,"rebase change") or_return
    return
}

// Abandons revision: its children move onto its parents, a bookmark on it
// moves to its first parent, and a workspace on it gets a new empty change on
// its parents.
change_abandon :: proc(r:^Repo,revision:Revision) -> Error {
    c:=change_get(r.s,revision,context.temp_allocator) or_return
    tx:=tx_begin(r) or_return
    if _,e:=append(&tx.rewrites,Rewrite{revision,{}});e!=nil {return .Out_Of_Memory}
    parents,e:=slice.clone(c.parents,context.temp_allocator)
    if e!=nil {return .Out_Of_Memory}
    tx.mapping[revision]=parents
    for &h,k in tx.view.heads {
        if h!=revision {continue}
        ordered_remove(&tx.view.heads,k)
        break
    }
    for p in c.parents {
        if _,f:=append(&tx.view.heads,p);f!=nil {return .Out_Of_Memory}
    }
    for &b in tx.view.bookmarks {
        parent:=len(c.parents)>0 ? c.parents[0] : Revision{}
        for &a in b.terms.adds {if a==revision {a=parent}}
        for &x in b.terms.removes {if x==revision {x=parent}}
        terms_simplify(&b.terms)
    }
    bookmarks_prune(&tx.view)
    for &w in tx.view.workspaces {
        if w.revision!=revision {continue}
        tree:=parents_tree(r,c.parents) or_return
        w.revision=change_create(&tx,c.parents,tree,"") or_return
    }
    return tx_commit(&tx,.Rewrite,"abandon change")
}

// Makes revision this workspace's working copy and writes its files, after a
// snapshot keeps what was on disk.
workspace_switch :: proc(w:^Workspace,revision:Revision) -> Error {
    workspace_snapshot(w) or_return
    c:=change_get(w.repo.s,revision,context.temp_allocator) or_return
    tx:=tx_begin(&w.repo) or_return
    workspace_point(&tx,w.repo.workspace,revision) or_return
    tx_commit(&tx,.Workspace,"switch workspace") or_return
    return checkout(w,c.tree)
}

// A workspace added beside another, which an editor may hold, clones its
// files and starts on the parent of its working copy; once forgotten its
// edits stay a visible change (none when it had none), the view no longer
// lists it, its state leaves the folder while its files stay, and the next
// prune drops its ref.
@(test)
a_workspace_added_beside_another_is_forgotten_and_pruned :: proc(t:^testing.T) {
    Case :: struct {name:string,edit:bool}
    for c in ([]Case{{"edited",true},{"untouched",false}}) {
        f,ok:=fixture(t,strings.concatenate({"kai-workspace-",c.name},context.temp_allocator));if !ok {return}
        defer store.close(&f.s)
        root_a,root_b:=folder_of(&f,"a"),strings.concatenate({f.folder,"/b"},context.temp_allocator)
        write(t,root_a,"readme.txt","shared\n")
        a,b:Workspace
        testing.expect_value(t,workspace_create(&a,root_a,&f.s,identity_make()),Error.None)
        defer workspace_close(&a)
        _,ne:=workspace_new(&a,{repo_working(&a.repo)},"")
        testing.expect_value(t,ne,Error.None)
        write(t,root_a,"draft.txt","not committed\n")
        testing.expect_value(t,workspace_add(&b,root_a,&f.s,root_a,identity_make()),Error.Invalid_Argument)
        testing.expect_value(t,workspace_add(&b,root_b,&f.s,f.folder,identity_make()),Error.Missing)
        // a holds its lock all along, as an editor would.
        if !testing.expect_value(t,workspace_add(&b,root_b,&f.s,root_a,identity_make(),{sibling=root_a}),Error.None) {return}
        testing.expect_value(t,read(root_b,"readme.txt"),"shared\n")
        testing.expect_value(t,read(root_b,"draft.txt"),"<missing>")
        id:=b.repo.workspace
        if c.edit {write(t,root_b,"b.txt","from b\n")}
        kept,fe:=workspace_forget(&b)
        testing.expect_value(t,fe,Error.None)
        testing.expect(t,(kept!={})==c.edit,"an edited workspace leaves its change, an untouched one none")
        testing.expect_value(t,read(root_b,"readme.txt"),"shared\n")
        _,still:=workspace_repo_of(root_b)
        testing.expect(t,!still,"the folder is no workspace any more")
        testing.expect_value(t,repo_refresh(&a.repo),Error.None)
        testing.expect(t,view_workspace(&a.repo.view,id)=={},"the view no longer lists it")
        if c.edit {testing.expect(t,slice.contains(a.repo.view.heads[:],kept),"its edits stay a visible change")}
        hex:[32]u8
        ref:=strings.concatenate({"ws-",hex_text(id[:],hex[:])},context.temp_allocator)
        _,re:=store.ref_get(&f.s,a.repo.namespace,ref)
        testing.expect_value(t,re,store.Error.None)
        testing.expect_value(t,store_prune(&f.s,time.now()._nsec),Error.None)
        _,re=store.ref_get(&f.s,a.repo.namespace,ref)
        testing.expect_value(t,re,store.Error.Missing)
        testing.expect_value(t,repo_refresh(&a.repo),Error.None)
        testing.expect(t,view_workspace(&a.repo.view,a.repo.workspace)!={},"the workspace that stays is whole after the prune")
    }
}

@(test)
a_checkout_settles_the_files_it_wrote_long_ago :: proc(t:^testing.T) {
    now:=i64(100)*SETTLED_NANOSECONDS
    updates:=[?]Index_Update{
        {path="old",row={mtime_ns=now-SETTLED_NANOSECONDS-1,flags=STAT_RACY|STAT_EXECUTABLE}},
        {path="edge",row={mtime_ns=now-SETTLED_NANOSECONDS,flags=STAT_RACY}},
        {path="new",row={mtime_ns=now,flags=STAT_RACY}},
        {path="ahead",row={mtime_ns=now+SETTLED_NANOSECONDS*4,flags=STAT_RACY}},
    }
    updates_settle(updates[:],now)
    testing.expect_value(t,updates[0].row.flags,STAT_EXECUTABLE)
    for u in updates[1:] {testing.expect_value(t,u.row.flags,STAT_RACY)}
}

// A checkout of many files writes them at once: each holds its bytes, what
// was at its path goes whatever it was, and its row says what a stat of the
// file says.
@(test)
a_checkout_of_many_files_writes_each_whole :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-checkout-many")
    if !ok {return}
    defer store.close(&f.s)
    root:=strings.concatenate({f.folder,"/work"},context.temp_allocator)
    os.make_directory_all(root)
    w:Workspace
    if !testing.expect_value(t,workspace_create(&w,root,&f.s,identity_make()),Error.None) {return}
    defer workspace_close(&w)
    Entry :: struct {path,text:string}
    trees:[2][dynamic]Entry
    for &list in trees {list=make([dynamic]Entry,context.temp_allocator)}
    for k in 0..<PARALLEL_MIN {
        append(&trees[0],Entry{fmt.tprintf("keep/f%03d.txt",k),fmt.tprintf("before %d",k)})
        append(&trees[1],Entry{fmt.tprintf("keep/f%03d.txt",k),fmt.tprintf("after %d, longer",k)})
        append(&trees[1],Entry{fmt.tprintf("new/deep/n%03d.txt",k),fmt.tprintf("new %d",k)})
    }
    // A folder becomes a file, a file a folder, a file goes and one stays.
    append(&trees[0],Entry{"turns/a.txt","in a folder"},Entry{"turned","a file"},Entry{"gone/x.txt","x"},Entry{"same.txt","same"})
    append(&trees[1],Entry{"turns","a file now"},Entry{"turned/b.txt","in a folder now"},Entry{"same.txt","same"})
    for list in trees {
        files:=make([dynamic]File,context.temp_allocator)
        for e in list {
            address,pe:=store.put(&f.s,transmute([]u8)e.text)
            testing.expect_value(t,pe,store.Error.None)
            append(&files,File{path=e.path,kind=.File,address=address,size=u64(len(e.text))})
        }
        slice.sort_by(files[:],proc(a,b:File) -> bool {return a.path<b.path})
        target,te:=tree_build(&f.s,files[:])
        if !testing.expect_value(t,te,Error.None) {return}
        if !testing.expect_value(t,checkout(&w,target),Error.None) {return}
        for e in list {
            testing.expect_value(t,read(root,e.path),e.text)
            row,found:=stat_find(&w.index,e.path)
            info,se:=os.lstat(strings.concatenate({root,"/",e.path},context.temp_allocator),context.temp_allocator)
            testing.expectf(t,found && se==nil && row.size==u64(info.size) && row.mtime_ns==time.to_unix_nanoseconds(info.modification_time),"the row of %s is its stat",e.path)
        }
    }
    testing.expect(t,!os.exists(strings.concatenate({root,"/gone"},context.temp_allocator)),"the folder a removal empties goes")
}

// A change is reached from tips when it is one of them or an ancestor of
// one, in one walk whatever the tips; a tip or a change the index does not
// hold reaches and is reached by nothing.
@(test)
a_graph_reaches_a_change_from_any_of_its_tips :: proc(t:^testing.T) {
    g:Graph_Index
    graph_init(&g,context.temp_allocator)
    rev :: proc(n:int) -> (r:Revision) {
        r[0]=u8(n+1)
        return
    }
    // 0 - 1 - 2 - 4, 1 - 3 - 4, and 5 alone.
    for parents,n in ([][]u32{{},{0},{1},{1},{2,3},{}}) {
        generation:=u32(0)
        for p in parents {generation=max(generation,g.generation[p])}
        append(&g.parent_ranges,[2]u32{u32(len(g.parents)),u32(len(parents))})
        append(&g.parents,..parents)
        append(&g.generation,generation+1)
        append(&g.change_id,Change_Id{})
        append(&g.trees,store.Hash{})
        g.lookup[rev(n)]=u32(n)
        append(&g.revisions,rev(n))
    }
    cases:=[]struct {tips:[]int,a:int,expect:bool} {
        {{4},0,true},{{4},3,true},{{4},4,true},{{2},3,false},{{3},2,false},{{2,3},3,true},{{2,3},0,true},
        {{5},0,false},{{5,2},1,true},{{0},4,false},{{},0,false},{{9},0,false},{{9,2},1,true},{{4},9,false},{{1,5},2,false},
    }
    for c in cases {
        tips:=make([]Revision,len(c.tips),context.temp_allocator)
        for n,i in c.tips {tips[i]=rev(n)}
        testing.expectf(t,graph_reaches(&g,tips,rev(c.a))==c.expect,"%v",c)
        if len(tips)==1 {testing.expectf(t,graph_is_ancestor(&g,rev(c.a),tips[0])==c.expect,"as an ancestor: %v",c)}
    }
}

// A file a driver, or the text driver, merges is told apart from one only the
// binary driver takes, which conflicts whole: what is locked once edited.
// A path of a tree is found through its folders, and nothing past a file.
@(test)
what_no_driver_merges_is_told_apart_and_found_by_path :: proc(t:^testing.T) {
    testing.expect(t,drivers_merge_file(nil,"a.txt",transmute([]u8)string("one\n")),"text merges")
    testing.expect(t,!drivers_merge_file(nil,"a.bin",{0,1,2}),"binary does not")
    knows:=Driver{merge=proc(_:rawptr,input:^Driver_Input,out:^[dynamic]u8) -> Driver_Result {
        return len(input.ours)>0 && input.ours[0]==0?.Resolved:.Unsupported
    }}
    testing.expect(t,drivers_merge_file({knows},"a.bin",{0,1,2}),"a driver that knows it merges it")
    f,ok:=fixture(t,"kai-tree-entry")
    if !ok {return}
    defer store.close(&f.s)
    files:=make([dynamic]File,context.temp_allocator)
    for x in ([][2]string{{"art/hero.bin","\x00hero"},{"art/maps/a.scene","a"},{"readme.txt","hi"}}) {
        address,e:=store.put(&f.s,transmute([]u8)x[1])
        testing.expect_value(t,e,store.Error.None)
        append(&files,File{path=x[0],kind=.File,address=address,size=u64(len(x[1]))})
    }
    root,te:=tree_build(&f.s,files[:])
    if !testing.expect_value(t,te,Error.None) {return}
    for x in files {
        entry,e:=tree_entry(&f.s,root,x.path)
        testing.expectf(t,e==.None && entry.kind==.File && entry.address==x.address,"%s: %v",x.path,e)
    }
    entry,e:=tree_entry(&f.s,root,"art/maps")
    testing.expect(t,e==.None && entry.kind==.Folder && entry.files==1)
    for path in ([]string{"art/none.bin","readme.txt/x","none/a","art/hero.bin/x"}) {
        entry,e=tree_entry(&f.s,root,path)
        testing.expectf(t,e==.None && entry.address=={},"%s: %v",path,e)
    }
    entry,e=tree_entry(&f.s,{},"a")
    testing.expect(t,e==.None && entry.address=={},"an empty tree holds nothing")
    _,e=tree_entry(&f.s,root,"../a")
    testing.expect_value(t,e,Error.Invalid_Argument)
}
