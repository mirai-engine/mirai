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
    c,e:=commit_get(s,revision,context.temp_allocator)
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
    testing.expect_value(t,strings.join(said[:]," ",context.temp_allocator),".env:1:.env .kai/:0: .mirai/:0: art/.DS_Store:0: plugins/unreal/:0: sub/.git/:0: vendor/:2:vendor/")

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

// What a snapshot cannot version is listed with why: links, special files,
// names one system refuses and empty folders, also when only the changes are
// reported, until it is versioned or gone.
@(test)
what_a_snapshot_cannot_version_is_listed :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-skipped");if !ok {return}
    defer store.close(&f.s)
    root:=folder_of(&f,"work")
    write(t,root,"a.txt","alpha")
    write(t,root,".DS_Store","litter")
    write(t,root,"._a.txt","what macOS keeps beside a file of a volume of another system")
    write(t,root,"a.txt.0123456789abcdef.kai-tmp","half of a")
    testing.expect(t,os.make_directory_all(path_join(root,"art/empty"))==nil)
    when ODIN_OS!=.Windows {
        write(t,root,"art/what?/x.txt","x")
        testing.expect(t,os.symlink("a.txt",path_join(root,"link"))==nil)
        said:=[?]string{"art/empty/ art/what?/ link","art/what?/ link","art/empty/one.txt/ art/what?/ later link","art/empty/ art/what?/ later"}
    } else {
        said:=[?]string{"art/empty/","","art/empty/one.txt/","art/empty/"}
    }
    w:Workspace
    testing.expect_value(t,workspace_create(&w,root,&f.s,identity_make()),Error.None)
    defer workspace_close(&w)
    listed :: proc(t:^testing.T,w:^Workspace,at:string,want:string) {
        paths:=make([dynamic]string,context.temp_allocator)
        for x in w.skipped {
            testing.expectf(t,x.rule!="" && x.line==0,"%s says why",x.path)
            append(&paths,x.path)
        }
        testing.expectf(t,strings.join(paths[:]," ",context.temp_allocator)==want,"%s: %v, not %s",at,paths[:],want)
    }
    testing.expect_value(t,tree_paths(t,&w),"a.txt")
    listed(t,&w,"scanned",said[0])
    ignored:=make([dynamic]Ignored,context.temp_allocator)
    testing.expect_value(t,workspace_ignored(&w,&ignored),Error.None)
    for x in w.skipped {
        found:=false
        for i in ignored {found||=i==x}
        testing.expectf(t,found,"%s is among what is not versioned",x.path)
    }

    write(t,root,"art/empty/one.txt","one")
    testing.expect_value(t,workspace_touched(&w,{"art/empty/one.txt"}),Error.None)
    testing.expect_value(t,tree_paths(t,&w),"a.txt art/empty/one.txt")
    listed(t,&w,"a file in the empty folder",said[1])
    testing.expect(t,os.remove(path_join(root,"art/empty/one.txt"))==nil && os.make_directory(path_join(root,"art/empty/one.txt"))==nil)
    when ODIN_OS!=.Windows {testing.expect(t,os.symlink("a.txt",path_join(root,"later"))==nil)}
    testing.expect_value(t,workspace_touched(&w,{"art/empty/one.txt","later"}),Error.None)
    testing.expect_value(t,tree_paths(t,&w),"a.txt")
    listed(t,&w,"reported",said[2])
    testing.expect(t,os.remove(path_join(root,"art/empty/one.txt"))==nil)
    when ODIN_OS!=.Windows {testing.expect(t,os.remove(path_join(root,"link"))==nil)}
    testing.expect_value(t,tree_paths(t,&w),"a.txt")
    listed(t,&w,"scanned again",said[3])
}

// A switch between a commit that versions a path and one whose list leaves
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

// Every way a workspace goes between a commit that versions .env and one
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
            testing.expectf(t,read(root,IGNORE_FILE)==(back?"<missing>":".env\n"),"%v %v: the list is the commit's",route,back)
        }
        _,indexed:=stat_find(&w.index,".env")
        testing.expectf(t,!indexed,"%v: no row of the index stands for a path left out",route)
        write(t,root,"a.txt","alpha two",5*time.Minute)
        testing.expect_value(t,workspace_touched(&w,{"a.txt"}),Error.None)
        testing.expectf(t,tree_paths(t,&w)==".kaiignore a.txt","%v: reported paths bring nothing left out back",route)
    }
}

// A checkout that would put a file where a folder holds what no commit
// versions (a folder a list leaves out, one that holds an ignored file, or
// one that holds another version control's folder, a link or a name that is
// not portable) is refused before it writes or removes anything, saying the
// folder and what to do, and so is one over a link or under it. The workspace
// works on, and the same command goes through once that is out of the way.
@(test)
a_checkout_never_removes_a_folder_that_holds_what_is_not_versioned :: proc(t:^testing.T) {
    // file: what the target holds as a file and the disk as a folder; held:
    // what the folder holds that no commit versions; versioned: a file of it
    // the commit on disk versions; cleared: what the user moves away; link:
    // held is a link.
    Case :: struct {list,file,held,versioned,cleared:string,link:bool}
    cases:=[?]Case{
        {"build/\n","build","build/cache.bin","","build",false},
        {".env\n","data","data/.env","data/a.txt","data/.env",false},
        {"# nothing\n","data","data/.git/HEAD","data/a.txt","data/.git",false},
        {"# nothing\n","data","data/deep/notes?.txt","data/a.txt","data/deep/notes?.txt",false},
        {"# nothing\n","data","data/deep/link","data/a.txt","data/deep/link",true},
        {"# nothing\n","data","data","","data",true},
        {"# nothing\n","data/a.txt","data","","data",true},
    }
    for c,k in cases {
        when ODIN_OS==.Windows {
            if c.link || strings.contains(c.held,"?") {continue}
        }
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
        if c.link {
            os.remove(path_join(root,c.held))
            if at:=strings.last_index_byte(c.held,'/');at>=0 {os.make_directory_all(path_join(root,c.held[:at]))}
            write(t,f.folder,"elsewhere/a.txt","not versioned")
            testing.expect(t,os.symlink(path_join(f.folder,"elsewhere"),path_join(root,c.held))==nil)
        } else {
            write(t,root,c.held,"not versioned")
        }
        held :: proc(root:string,c:Case) -> bool {
            info,e:=os.lstat(path_join(root,c.held),context.temp_allocator)
            return e==nil && (c.link?info.type==.Symlink && read(root,strings.concatenate({c.held,"/a.txt"},context.temp_allocator))=="not versioned":read(root,c.held)=="not versioned")
        }
        if c.versioned!="" {write(t,root,c.versioned,"versioned")}
        _,e:=workspace_snapshot(&w)
        testing.expect_value(t,e,Error.None)
        stays:=repo_working(&w.repo)

        _,e=workspace_new(&w,{target})
        testing.expectf(t,e==.Blocked,"%s: refused: %v",c.held,e)
        why:=workspace_why(&w,e)
        testing.expectf(t,strings.contains(why,fmt.tprintf("puts a file at %s,",c.file)) && strings.contains(why,c.cleared) && strings.contains(why," out of the way"),"%s: says the folder and what to do: %s",c.held,why)
        testing.expectf(t,held(root,c),"%s: what it holds stays",c.held)
        if c.versioned!="" {testing.expectf(t,read(root,c.versioned)=="versioned","%s: nothing is removed",c.held)}
        testing.expectf(t,repo_working(&w.repo)==stays && w.state.target=={},"%s: refused, the workspace stays where it was",c.held)
        write(t,root,"later.txt","edited since")
        _,se:=workspace_snapshot(&w)
        testing.expectf(t,se==.None && w.waiting=="" && strings.contains(tree_paths(t,&w),"later.txt"),"%s: and works on: %v %s",c.held,se,w.waiting)

        testing.expect(t,(c.link?os.remove(path_join(root,c.cleared)):os.remove_all(path_join(root,c.cleared)))==nil)
        testing.expect(t,!c.link || read(f.folder,"elsewhere/a.txt")=="not versioned","what a link leads to stays")
        _,e=workspace_new(&w,{target})
        testing.expectf(t,e==.None,"%s: moved away, the same command goes through: %v",c.held,e)
        testing.expectf(t,read(root,c.file)=="a file","%s: the file is written",c.held)
    }
}

// What a program saves as a file goes stays, whatever takes the file away: a
// close, or a checkout that removes it, replaces it or puts a conflict there;
// and whenever it is saved: before it is taken, once it is, or both.
@(test)
a_file_saved_as_it_goes_stays :: proc(t:^testing.T) {
    How :: enum {Close,Remove,Replace,Conflict}
    Save :: enum {Before,After,Both}
    f,ok:=fixture(t,"kai-saved");if !ok {return}
    defer store.close(&f.s)
    save :: proc(w:^Workspace,path,text:string,last:bool) {
        if !strings.has_suffix(path,"/a.txt") {return}
        _=os.write_entire_file(path,transmute([]u8)text)
        if last {w.meanwhile={}}
    }
    saves:=[Save]proc(w:^Workspace,path:string,taken:bool){
        .Before=proc(w:^Workspace,path:string,taken:bool) {if !taken {save(w,path,"saved first\n",true)}},
        .After=proc(w:^Workspace,path:string,taken:bool) {if taken {save(w,path,"saved second\n",true)}},
        .Both=proc(w:^Workspace,path:string,taken:bool) {save(w,path,taken?"saved second\n":"saved first\n",taken)},
    }
    for how in How {
        for when_ in Save {
            name:=fmt.tprintf("%v-%v",how,when_)
            root:=folder_of(&f,name)
            write(t,root,"a.txt","one\n",50*time.Minute)
            write(t,root,"sub/b.txt","b\n",50*time.Minute)
            w,b:Workspace
            if !testing.expect_value(t,workspace_create(&w,root,&f.s,identity_make()),Error.None) {return}
            defer workspace_close(&w)
            one:=repo_working(&w.repo)
            workspace_new(&w,{one})
            target,at:=one,root
            switch how {
            case .Close:
                at=strings.concatenate({root,"-beside"},context.temp_allocator)
                if !testing.expect_value(t,workspace_add(&b,at,&f.s,root,identity_make()),Error.None) {return}
                b.meanwhile=saves[when_]
                _,stays,e:=workspace_forget(&b)
                testing.expectf(t,e==.None && slice.contains(stays,"a.txt") && len(stays)==(when_==.Both?2:1),"%s: %v %v",name,e,stays)
                testing.expectf(t,!os.exists(path_join(at,"sub")),"%s: what a commit holds goes",name)
            case .Remove:
                os.remove(path_join(root,"a.txt"))
                report,_:=workspace_snapshot(&w)
                target=report.revision
            case .Replace,.Conflict:
                write(t,root,"a.txt","two\n",40*time.Minute)
                report,_:=workspace_snapshot(&w)
                target=report.revision
            }
            if how!=.Close {
                testing.expect_value(t,workspace_switch(&w,one),Error.None)
                w.meanwhile=saves[when_]
                if how==.Conflict {
                    workspace_new(&w,{one})
                    write(t,root,"a.txt","three\n",30*time.Minute)
                    workspace_snapshot(&w)
                    _,_=workspace_new(&w,{repo_working(&w.repo),target})
                } else {
                    _=workspace_switch(&w,target)
                }
                testing.expectf(t,w.meanwhile=={},"%s: the save came as the file went",name)
                _,e:=workspace_snapshot(&w)
                testing.expectf(t,e==.None,"%s: %v",name,e)
            }
            all:=strings.builder_make(context.temp_allocator)
            listed,_:=os.read_all_directory_by_path(at,context.temp_allocator)
            for x in listed {
                testing.expectf(t,!strings.has_suffix(x.name,TEMP_SUFFIX),"%s: %s is left",name,x.name)
                if x.type==.Regular {strings.write_string(&all,read(at,x.name))}
            }
            text:=strings.to_string(all)
            testing.expectf(t,when_==.After || strings.contains(text,"saved first"),"%s: the first save stays: %s",name,text)
            testing.expectf(t,when_==.Before || strings.contains(text,"saved second"),"%s: the second save stays: %s",name,text)
        }
    }
}

// A switch cut midway, by a kill or by what came to stand in its way, is
// finished by the next command over what is on disk then: an edit made since
// is merged into the commit switched to, never written over, and a file cut
// short is written again. While something stands in the way the workspace works
// on, says what waits, and an undo goes back.
@(test)
a_cut_switch_never_writes_over_an_edit_made_since :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-cut-edit");if !ok {return}
    defer store.close(&f.s)
    root:=folder_of(&f,"work")
    names:=[?]string{"a.txt","b.txt","c.txt","d.txt"}
    for name in names {write(t,root,name,"1\n2\n3\n4\n5\n")}
    identity:=identity_make()
    w:Workspace
    if !testing.expect_value(t,workspace_create(&w,root,&f.s,identity),Error.None) {return}
    one:=repo_working(&w.repo)
    _,e:=workspace_new(&w,{one})
    testing.expect_value(t,e,Error.None)
    for name in names {write(t,root,name,"1\n2\n3\n4\nfive\n",50*time.Minute)}
    write(t,root,"new.txt","a file only this commit has",50*time.Minute)
    report,_:=workspace_snapshot(&w)
    two:=report.revision
    testing.expect_value(t,workspace_switch(&w,one),Error.None)

    // Cut after some files; every file is edited and the new one is cut short.
    w.cut_after=3
    testing.expect_value(t,workspace_switch(&w,two),Error.Io)
    workspace_close(&w)
    for name in names {
        text,_:=strings.replace(read(root,name),"1","one",1,context.temp_allocator)
        write(t,root,name,text,40*time.Minute)
    }
    write(t,root,"new.txt","a file on",40*time.Minute)
    write(t,root,"b.txt.0123456789abcdef.kai-tmp","1\n2",40*time.Minute)
    // The cut came as c.txt was taken away to be looked at.
    testing.expect(t,os.rename(path_join(root,"c.txt"),path_join(root,"c.txt.0123456789abcdef.old.kai-tmp"))==nil)
    if !testing.expect_value(t,workspace_open(&w,root,&f.s,identity),Error.None) {return}
    defer workspace_close(&w)
    status,se:=workspace_status(&w,context.temp_allocator)
    testing.expect_value(t,se,Error.None)
    testing.expect(t,status.recovered && w.waiting=="" && status.conflicts==0,w.waiting)
    testing.expect(t,!os.exists(path_join(root,"b.txt.0123456789abcdef.kai-tmp")),"what the cut left half written goes")
    for name in names {testing.expect_value(t,read(root,name),"one\n2\n3\n4\nfive\n")}
    testing.expect_value(t,read(root,"new.txt"),"a file only this commit has")
    commit,_:=commit_get(&f.s,status.revision,context.temp_allocator)
    was,_:=commit_get(&f.s,two,context.temp_allocator)
    testing.expect(t,commit.id==was.id && commit.tree==w.state.tree,"the working copy is the commit switched to, with the edits")

    // A folder with what is not versioned comes to stand where the commit puts a file, after
    // the operation is recorded.
    root_b:=folder_of(&f,"blocked")
    write(t,root_b,"data","a file")
    write(t,root_b,"b.txt","b")
    b:Workspace
    if !testing.expect_value(t,workspace_create(&b,root_b,&f.s,identity),Error.None) {return}
    defer workspace_close(&b)
    with_file:=repo_working(&b.repo)
    os.remove(path_join(root_b,"data"))
    on:Revision
    on,e=workspace_new(&b,{with_file})
    testing.expect_value(t,e,Error.None)
    os.remove(path_join(root_b,"data"))
    write(t,root_b,"data/.git/HEAD","not versioned")
    kept,_:=workspace_snapshot(&b)
    on=kept.revision
    b.repo.fits=nil
    _,e=workspace_new(&b,{with_file})
    testing.expect_value(t,e,Error.Blocked)
    write(t,root_b,"b.txt","edited while it waits",30*time.Minute)
    kept,e=workspace_snapshot(&b)
    testing.expect_value(t,e,Error.None)
    testing.expect(t,strings.contains(b.waiting,"puts a file at data,") && strings.contains(b.waiting,PROGRAM+" undo"),b.waiting)
    testing.expect_value(t,read(root_b,"data/.git/HEAD"),"not versioned")
    testing.expect_value(t,tree_paths(t,&b),"b.txt data")
    _,e=workspace_new(&b,{kept.revision},closing="committed while it waits")
    testing.expect_value(t,e,Error.None)
    for _ in 0..<2 {
        target,te:=op_undo_target(&b.repo)
        if !testing.expect_value(t,te,Error.None) {return}
        testing.expect_value(t,op_undo(&b.repo,target),Error.None)
    }
    testing.expect_value(t,workspace_update(&b),Error.None)
    kept,e=workspace_snapshot(&b)
    before,_:=commit_get(&f.s,on,context.temp_allocator)
    commit,_=commit_get(&f.s,kept.revision,context.temp_allocator)
    testing.expect(t,e==.None && b.waiting=="" && commit.id==before.id && slice.equal(commit.parents,before.parents),"undone, nothing waits")
    testing.expect_value(t,read(root_b,"b.txt"),"edited while it waits")
    testing.expect(t,!strings.contains(tree_paths(t,&b),"data"))
    testing.expect_value(t,read(root_b,"data/.git/HEAD"),"not versioned")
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
    c,_:=commit_get(&f.s,repo_working(&w.repo),context.temp_allocator)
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
    c:=Commit{id={0=9},tree={0=3},author=identity.key,created=5,written=6,parents={parent,other},coauthors={Key{0=4}},attachments={{1,{0=7}},{1,{0=8}},{2,{0=1}}},description="fix the door"}
    commit_bytes,e:=commit_encode(&c,&identity,context.temp_allocator)
    testing.expect_value(t,e,Error.None)
    // An attachment list out of order, repeated, untyped, of no object or past its bound is refused.
    head_size:=size_of(Commit_Head)+len(c.parents)*size_of(Revision)+len(c.coauthors)*size_of(Key)
    for bad in ([]Attachment{{1,{0=7}},{1,{0=6}},{0,{0=9}},{1,{}}}) {
        forged_list:=slice.clone(commit_bytes,context.temp_allocator)
        (^Attachment)(&forged_list[head_size+size_of(Attachment)])^=bad
        _,de:=commit_decode(forged_list,context.temp_allocator)
        testing.expectf(t,de==.Corrupt,"an attachment list with %v second is refused",bad)
    }
    listed:=make([]Attachment,ATTACHMENTS_MAX+1,context.temp_allocator)
    for &a,i in listed {a={1,{0=u8(i+1),1=u8(i>>8)+1}}}
    past:=c
    past.attachments=listed
    _,e=commit_encode(&past,&identity,context.temp_allocator)
    testing.expect_value(t,e,Error.Too_Large)
    past_bytes:=slice.clone(commit_bytes,context.temp_allocator)
    (^Commit_Head)(raw_data(past_bytes)).attachments=ATTACHMENTS_MAX+1
    _,e=commit_decode(past_bytes,context.temp_allocator)
    testing.expect_value(t,e,Error.Corrupt)
    testing.expect(t,commit_verify(commit_bytes),"a commit verifies by its author")
    forged:=slice.clone(commit_bytes,context.temp_allocator)
    forged[size_of(Commit_Head)+3]~=1
    testing.expect(t,!commit_verify(forged),"a changed parent breaks the signature")
    expect_refused(t,commit_bytes,proc(b:[]u8) -> Error {_,e:=commit_decode(b,context.temp_allocator);return e},"a commit")

    adds:=[]Term{{address={0=1},size=1,kind=.File},{address={0=2},size=2,kind=.File,path="art/b.txt"}}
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
    // A term from a path no tree holds, and one of nothing that says where it was.
    for bad in ([]Term{{address={0=2},size=2,kind=.File,path="../b.txt"},{address={0=2},size=2,kind=.File,path="a//b"},{path="b.txt"}}) {
        placed,_:=conflict_encode({adds[0],bad},removes,context.temp_allocator)
        testing.expectf(t,conflict_decode(placed,&terms)==.Corrupt,"a term at %s is read",bad.path)
    }
    _,e=conflict_encode(adds[:1],nil,context.temp_allocator)
    testing.expect_value(t,e,Error.Invalid_Argument)

    v:View
    view_init(&v,context.temp_allocator)
    append(&v.heads,parent,other)
    append(&v.workspaces,View_Workspace{{0=1},parent})
    branch_add(&v,"main",{parent},nil)
    branch_add(&v,"split",{parent,other},{Revision{0=5}},protected=true)
    view_bytes,_:=view_encode(&v,context.temp_allocator)
    flagged:=slice.clone(view_bytes,context.temp_allocator)
    record:=(^Branch_Record)(&flagged[size_of(View_Head)+len(v.heads)*size_of(Revision)+len(v.workspaces)*size_of(View_Workspace)])
    record.flags=transmute(bit_set[Branch_Flag;u8])u8(2)
    unread:View
    view_init(&unread,context.temp_allocator)
    testing.expect_value(t,view_decode(flagged,&unread),Error.Corrupt)
    expect_refused(t,view_bytes,proc(b:[]u8) -> Error {
        v:View
        view_init(&v,context.temp_allocator)
        return view_decode(b,&v)
    },"a view")

    op:=Operation{kind=.Branch,parents={store.Hash{0=8}},view={0=9},workspace={0=1},time=10,rewrites={Rewrite{parent,other}},description="move main"}
    op_bytes,_:=op_encode(&op,context.temp_allocator)
    expect_refused(t,op_bytes,proc(b:[]u8) -> Error {_,e:=op_decode(b,context.temp_allocator);return e},"an operation")

    entries:=[]Tree_Entry{
        {name="a.txt",kind=.File,address={0=1},size=3,files=1,id={0=1}},
        {name="b",kind=.Folder,address={0=2},size=10,files=4,conflicts=1},
        {name="c",kind=.Conflict,address={0=3},files=1,conflicts=1,id={0=3}},
    }
    folder_bytes,totals,_:=folder_encode(entries,context.temp_allocator)
    @(static) folder_totals:Totals
    folder_totals=totals
    expect_refused(t,folder_bytes,proc(b:[]u8) -> Error {
        out:=make([dynamic]Tree_Entry,context.temp_allocator)
        return folder_decode(b,folder_totals,&out)
    },"a folder",versioned=false)
    // A file or a conflict of no id and a folder with one are neither written nor read.
    for k in 0..<len(entries) {
        wrong:=slice.clone(entries,context.temp_allocator)
        wrong[k].id=wrong[k].kind==.Folder?File_Id{0=9}:File_Id{}
        _,_,fe:=folder_encode(wrong,context.temp_allocator)
        testing.expectf(t,fe==.Invalid_Argument,"%s of a wrong id is written",wrong[k].name)
        forged:=slice.clone(folder_bytes,context.temp_allocator)
        at:=strings.index(string(forged),entries[k].name)+len(entries[k].name)+ENTRY_FIXED-2-size_of(File_Id)
        (^File_Id)(&forged[at])^=wrong[k].id
        out:=make([dynamic]Tree_Entry,context.temp_allocator)
        testing.expectf(t,folder_decode(forged,totals,&out)==.Corrupt,"%s of a wrong id is read",wrong[k].name)
    }
    // Names that differ only in case, side by side in byte order or apart ("Ab" < "B" < "aB").
    f,opened:=fixture(t,"kai-hostile-fold")
    if !opened {return}
    defer store.close(&f.s)
    // A kind's version is in the meta of its object's root, from VERSIONS: one of another is refused there.
    for kind in ([]Object_Kind{.Commit,.Operation,.Told}) {
        p,_:=store.put_begin(&f.s)
        store.put_write(&p,commit_bytes)
        meta:=object_meta(kind)
        meta[offset_of(Meta,version)]+=1
        address,_,_:=store.put_finish(&p,meta[:])
        _,ge:=object_get(&f.s,address,kind,context.temp_allocator)
        testing.expectf(t,ge==.Corrupt,"an object of kind %v of another version is read",kind)
        meta[offset_of(Meta,version)]-=1
        p,_=store.put_begin(&f.s)
        store.put_write(&p,commit_bytes)
        address,_,_=store.put_finish(&p,meta[:])
        _,ge=object_get(&f.s,address,kind,context.temp_allocator)
        testing.expectf(t,ge==.None,"an object of kind %v of its version is not read",kind)
    }
    for names in ([?][3]string{{"A","a","b"},{"Ab","B","aB"},{"\u00c9t\u00e9","b","\u00e9t\u00e9"}}) {
        out:=make([dynamic]Tree_Entry,context.temp_allocator)
        folded:=[3]Tree_Entry{}
        for name,k in names {folded[k]={name=name,kind=.File,address={0=u8(k+1)},size=1,files=1,id={0=u8(k+1)}}}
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

// An address is walked once per kind it is named as: bytes that went by as a
// file hide neither the record a later entry names them as nor what that
// record names, whether the file came with the same tree, with a commit's
// attachments or with what the other end is known to hold.
@(test)
an_address_named_as_two_kinds_is_walked_as_each :: proc(t:^testing.T) {
    f,opened:=fixture(t,"kai-two-kinds")
    if !opened {return}
    defer store.close(&f.s)
    identity:=identity_make()
    commit :: proc(t:^testing.T,s:^store.Store,identity:^Identity,entries:[]Tree_Entry,parents:[]Revision={},attachments:[]Attachment={}) -> Revision {
        root,fe:=folder_put(s,entries)
        testing.expect_value(t,fe,Error.None)
        c:=Commit{id=random_id(Commit_Id),tree=root.address,author=identity.key,created=1,written=1,parents=parents,attachments=attachments,description="work"}
        revision,ce:=commit_put(s,&c,identity)
        testing.expect_value(t,ce,Error.None)
        return revision
    }
    text:="alpha"
    plain,_:=store.put(&f.s,transmute([]u8)text)
    // A folder whose one file is not here.
    hollow,he:=folder_put(&f.s,{{name="gone.bin",kind=.File,address={0=5},size=9,files=1,id={0=1}}})
    testing.expect_value(t,he,Error.None)
    hollow.name="a"
    file_of :: proc(name:string,address:store.Hash) -> Tree_Entry {return {name=name,kind=.File,address=address,size=1,files=1,id={0=1}}}
    // A walk takes the last entry of a folder first, so `z` goes by before `a`.
    held:=commit(t,&f.s,&identity,{file_of("z",hollow.address)})
    under:=commit(t,&f.s,&identity,{hollow})
    cases:=[]struct{name:string,known:[]Revision,target:Revision,closure:bool}{
        {"a file and a folder of one tree",{},commit(t,&f.s,&identity,{hollow,file_of("z",hollow.address)}),true},
        {"an attachment and a folder of a parent",{},commit(t,&f.s,&identity,{file_of("z",plain)},{under},{{1,hollow.address}}),true},
        {"a file the other end holds and a folder",{held},under,false},
        {"a file named as a folder too",{},commit(t,&f.s,&identity,{{name="a",kind=.Folder,address=plain,size=1,files=1},file_of("z",plain)}),false},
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

// The code of a Nexus change is a tree its attachment names: a server that
// does not hold all of it takes no ref to the change, and once it does a sweep
// leaves it whole.
@(test)
what_a_nexus_change_attaches_stays_whole :: proc(t:^testing.T) {
    f,opened:=fixture(t,"kai-nexus-code")
    if !opened {return}
    defer store.close(&f.s)
    identity:=identity_make()
    record,_:=store.put(&f.s,transmute([]u8)string("NXAS a declaration"))
    folder :: proc(t:^testing.T,s:^store.Store,name:string,kind:Entry_Kind,address:store.Hash) -> Tree_Entry {
        made,e:=folder_put(s,{{name=name,kind=kind,address=address,size=1,files=1,id=kind==.Folder?{}:{0=1}}})
        testing.expect_value(t,e,Error.None)
        return made
    }
    root,_:=tree_empty(&f.s)
    change :: proc(t:^testing.T,s:^store.Store,identity:^Identity,root,code:store.Hash,type:u32) -> Revision {
        c:=Commit{id=random_id(Commit_Id),tree=root,author=identity.key,created=1,written=1,attachments={{type,code}},description="code"}
        revision,e:=commit_put(s,&c,identity)
        testing.expect_value(t,e,Error.None)
        return revision
    }
    module:=folder(t,&f.s,"m",.File,record)
    code:=folder(t,&f.s,"m-main",.Folder,module.address)
    hollow:=folder(t,&f.s,"m-main",.Folder,{0=9})
    target:=change(t,&f.s,&identity,root,code.address,ATTACHED_NEXUS_CODE)
    testing.expect_value(t,store.commit(&f.s),store.Error.None)
    for c in ([]struct {name:string,code:store.Hash,type:u32,lacking:int}{
        {"whole",code.address,ATTACHED_NEXUS_CODE,0},{"a module that is not here",hollow.address,ATTACHED_NEXUS_CODE,1},
        {"code that is not here",{0=8},ATTACHED_NEXUS_CODE,1},{"no folder",record,ATTACHED_NEXUS_CODE,1},
        {"bytes of another writer",record,7,0},{"a folder of another writer",hollow.address,7,1},
    }) {
        lacking,e:=history_lacking(&f.s,nil,change(t,&f.s,&identity,root,c.code,c.type))
        testing.expectf(t,e==.None && lacking==c.lacking,"%s: %d lacking, %v",c.name,lacking,e)
    }
    span:=span_make()
    span_skip(&f.s,&span,{target})
    span_history(&f.s,&span,{change(t,&f.s,&identity,root,code.address,ATTACHED_NEXUS_CODE)})
    testing.expectf(t,len(span.folders)==0 && len(span.files)==0,"the code the other end holds is not walked again: %v",span.folders)
    // As the sweep of a server: what the refs reach, and nothing else.
    testing.expect_value(t,store.ref_set(&f.s,"kai-test","main",target),store.Error.None)
    live:=make([dynamic]store.Hash,context.temp_allocator)
    testing.expect_value(t,store_live(&f.s,&live),Error.None)
    _,se:=store.sweep(&f.s,live[:],{now=time.time_add(time.now(),2*store.GRACE),reclaim=true})
    testing.expect_value(t,se,store.Error.None)
    for address in ([]store.Hash{code.address,module.address,record}) {testing.expect(t,object_present(&f.s,address),"the code survives the sweep")}
    testing.expect(t,!object_present(&f.s,hollow.address),"which took what nothing names")
}

// Work whose only change is the code of a Nexus change is taken all the same,
// and a commit never has two codes: the one of the side that changed it stays,
// and one each side changed apart is said, with nothing written.
@(test)
the_code_of_a_nexus_change_is_taken_once :: proc(t:^testing.T) {
    f,opened:=fixture(t,"kai-nexus-take")
    if !opened {return}
    defer store.close(&f.s)
    w:Workspace
    if !testing.expect_value(t,workspace_create(&w,folder_of(&f,"work"),&f.s,identity_make()),Error.None) {return}
    defer workspace_close(&w)
    r:=&w.repo
    codes:[4]store.Hash // none, then three
    for &code,i in codes[1:] {
        record,_:=store.put(&f.s,{u8(i)})
        entry,_:=folder_put(&f.s,{{name="m",kind=.File,address=record,size=1,files=1,id={0=1}}})
        code=entry.address
    }
    other:=identity_make()
    commit_with :: proc(t:^testing.T,s:^store.Store,by:^Identity,id:Commit_Id,tree:store.Hash,parents:[]Revision,code:store.Hash,wip:bool) -> Revision {
        list:=make([dynamic]Attachment,context.temp_allocator)
        if wip {
            mark,_:=store.put(s,transmute([]u8)string(WIP_MARK))
            attachment_add(&list,{ATTACHED_WIP,mark})
        }
        if code!={} {attachment_add(&list,{ATTACHED_NEXUS_CODE,code})}
        c:=Commit{id=id,tree=tree,author=by.key,created=1,written=1,parents=parents,attachments=list[:]}
        revision,e:=commit_put(s,&c,by)
        testing.expect_value(t,e,Error.None)
        return revision
    }
    tree,_:=tree_empty(&f.s)
    for c in ([]struct {name:string,base,ours,theirs,want:int,error:Error}{
        {"new there",0,0,1,1,.None},{"new there over a parent's",1,0,2,2,.None},{"changed there",1,1,2,2,.None},
        {"changed here",1,2,1,2,.None},{"the same",0,1,1,1,.None},{"none there",0,1,0,1,.None},
        {"changed apart",1,2,3,2,.Code_Apart},{"new on both",0,1,2,1,.Code_Apart},
    }) {
        parent:=commit_with(t,&f.s,&r.identity,random_id(Commit_Id),tree,nil,codes[c.base],false)
        ours:=commit_with(t,&f.s,&r.identity,random_id(Commit_Id),tree,{parent},codes[c.ours],false)
        theirs:=commit_with(t,&f.s,&other,random_id(Commit_Id),tree,{parent},codes[c.theirs],true)
        testing.expect_value(t,repo_enter(r),Error.None)
        tx,te:=tx_begin(r)
        testing.expect_value(t,te,Error.None)
        testing.expect_value(t,tx_rewrite(&tx,repo_working(r),ours),Error.None)
        testing.expect_value(t,tx_commit(&tx,.Restore,"set up"),Error.None)
        repo_leave(r)
        taken,e:=commit_take(r,ours,theirs,"take")
        testing.expectf(t,e==c.error,"%s: %v",c.name,e)
        if e!=.None {
            testing.expectf(t,repo_working(r)==ours,"%s: nothing is written",c.name)
            continue
        }
        testing.expectf(t,(taken==ours)==(c.want==c.ours) && repo_working(r)==taken,"%s: written only for what it brings",c.name)
        got,_:=commit_get(&f.s,taken,context.temp_allocator)
        testing.expectf(t,len(got.attachments)==int(c.want>0) && commit_code(&got)==codes[c.want],"%s: %v",c.name,got.attachments)
        empty,ee:=commit_empty(r,&got)
        testing.expectf(t,ee==.None && empty==(c.want==0 || c.want==c.base),"%s: empty is %v",c.name,empty)
        if taken!=ours {testing.expectf(t,slice.contains(got.coauthors,other.key),"%s: who made it is named",c.name)}
        again,ae:=commit_take(r,taken,theirs,"again")
        testing.expectf(t,ae==.None && again==taken,"%s: it holds it already: %v",c.name,ae)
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
    base_commit:=repo_working(&w.repo)

    left,e:=workspace_new(&w,{base_commit},"left")
    testing.expect_value(t,e,Error.None)
    write(t,root,"f.txt","one\n2\n3\n4\n5\n",50*time.Minute)
    write(t,root,"g.txt","A\nb\nc\nd\ne\n",50*time.Minute)
    report,_:=workspace_snapshot(&w)
    left=report.revision
    right,_:=workspace_new(&w,{base_commit},"right")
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

// A text conflict stays one while a marker line the checkout wrote is in the
// file: what was edited around it is recorded in its sides, so it survives a
// switch away and back, and taking the last marker out resolves it.
@(test)
a_conflict_stays_while_its_markers_are_in_the_file :: proc(t:^testing.T) {
    // edited: the file as saved over the one written; stays: still a conflict;
    // again: what a switch away and back writes, "" as edited.
    Case :: struct {name,edited:string,stays:bool,again:string}
    BOTH :: "<<<<<<< ours\none\n||||||| base\n1\n=======\nuno\n>>>>>>> theirs\n2\n3\n<<<<<<< ours\nfour\n||||||| base\n4\n=======\ncuatro\n>>>>>>> theirs\n"
    cases:=[?]Case{
        {"an edit elsewhere","<<<<<<< ours\none\n||||||| base\n1\n=======\nuno\n>>>>>>> theirs\n2\nthree\n<<<<<<< ours\nfour\n||||||| base\n4\n=======\ncuatro\n>>>>>>> theirs\n",true,""},
        {"one of two resolved","settled\n2\n3\n<<<<<<< ours\nfour\n||||||| base\n4\n=======\ncuatro\n>>>>>>> theirs\n",true,""},
        {"a line left behind","settled\n2\n3\nfour\n>>>>>>> theirs\n",true,"settled\n"},
        {"other line ends","settled\r\n2\r\n3\r\n<<<<<<< ours\r\nfour\r\n||||||| base\r\n4\r\n=======\r\ncuatro\r\n>>>>>>> theirs\r\n",true,"settled\r\n"},
        {"resolved","settled\n2\n3\nfour\n",false,""},
        {"resolved, with a line of its own that looks like one","settled\n=======\n2\n3\nfour\n",false,""},
    }
    for c,k in cases {
        f,ok:=fixture(t,fmt.tprintf("kai-markers-%d",k));if !ok {return}
        defer store.close(&f.s)
        root:=folder_of(&f,"work")
        write(t,root,"f.txt","1\n2\n3\n4\n")
        w:Workspace
        if !testing.expect_value(t,workspace_create(&w,root,&f.s,identity_make()),Error.None) {return}
        defer workspace_close(&w)
        origin:=repo_working(&w.repo)
        sides:[2]Revision
        for text,i in ([2]string{"one\n2\n3\nfour\n","uno\n2\n3\ncuatro\n"}) {
            workspace_new(&w,{origin})
            write(t,root,"f.txt",text)
            workspace_snapshot(&w)
            sides[i]=repo_working(&w.repo)
        }
        workspace_new(&w,sides[:])
        testing.expect_value(t,read(root,"f.txt"),BOTH)
        write(t,root,"f.txt",c.edited)
        status,e:=workspace_status(&w,context.temp_allocator)
        testing.expectf(t,e==.None && status.conflicts==u32(c.stays) && read(root,"f.txt")==c.edited,"%s: %v, %d in conflict: %s",c.name,e,status.conflicts,read(root,"f.txt"))
        again,_:=workspace_status(&w,context.temp_allocator)
        testing.expectf(t,again.revision==status.revision,"%s: recorded once",c.name)

        workspace_new(&w,{origin})
        testing.expect_value(t,read(root,"f.txt"),"1\n2\n3\n4\n")
        workspace_new(&w,{status.revision})
        back,_:=workspace_status(&w,context.temp_allocator)
        testing.expectf(t,back.conflicts==u32(c.stays) && (c.again=="" ? read(root,"f.txt")==c.edited : strings.contains(read(root,"f.txt"),c.again)),"%s: away and back: %s",c.name,read(root,"f.txt"))
        write(t,root,"f.txt","settled\n2\n3\nfour\n",30*time.Minute)
        back,_=workspace_status(&w,context.temp_allocator)
        testing.expectf(t,back.conflicts==0,"%s: no marker left, resolved",c.name)
    }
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

    Step :: enum {Snapshot,Split,New,Describe,Restore,Branch,Switch,Remove_Branch,Rebase,Merge,Workspace,Abandon,Move_Branch}
    for step in Step {
        before:=r.view_address
        e:Error
        switch step {
        case .Snapshot: _,e=commit_snapshot(&r,tree)
        case .Split: _,_,e=commit_split(&r,repo_working(&r),{"hello.txt"})
        case .New: other,e=commit_new(&r,{repo_working(&r)},"second")
        case .Describe: _,e=commit_describe(&r,repo_working(&r),"described")
        case .Restore:
            c,_:=commit_get(&f.s,repo_working(&r),context.temp_allocator)
            _,e=commit_restore(&r,repo_working(&r),c.parents[0])
        case .Branch: e=branch_new(&r,"side")
        case .Switch: _,e=commit_new(&r,{r.view.heads[0]},onto="far")
        case .Remove_Branch: e=branch_remove(&r,"side")
        case .Rebase:
            side,_:=commit_new(&r,{r.view.heads[0]},"side")
            before=r.view_address
            other,e=commit_rebase(&r,side,{first})
        case .Merge:
            x,_:=commit_new(&r,{first},"x")
            before=r.view_address
            _,e=commit_new(&r,{x,other},"merge")
        case .Workspace: _,e=workspace_add_to_view(&r,random_id(Workspace_Id),r.view.heads[0])
        case .Abandon: e=commit_abandon(&r,repo_working(&r))
        case .Move_Branch: e=branch_put(&r,"main",other)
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
    testing.expect_value(t,branch_put(&second,"theirs",first),Error.None)
    testing.expect_value(t,branch_put(&r,"ours",first),Error.None)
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
    testing.expect(t,view_branch(&r.view,"ours")==nil && view_branch(&r.view,"theirs")!=nil,"what the other workspace did stays")

    // A restore of paths refuses one that is no path of a project or that names no file of either
    // commit, says which, and runs no operation.
    Refused :: struct {path,says:string}
    op:=r.op
    for x in ([]Refused{{"../hello.txt","not a path"},{"hello.txt/","not a path"},{"nope.txt","neither commit holds"}}) {
        why:string
        _,e:=commit_restore(&r,repo_working(&r),first,{x.path},&why)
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
        _,e:=commit_describe(&r,repo_working(&r),fmt.tprintf("step %d",k))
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
    testing.expect_value(t,branch_put(&r,"kept",repo_working(&r)),Error.None)
    testing.expect_value(t,step(&r,true),Error.Missing)
    testing.expect_value(t,step(&r,false),Error.None)
    testing.expect(t,r.view_address==views[STEPS-2] && view_branch(&r.view,"kept")==nil,"the undo takes back the new work")
    testing.expect_value(t,step(&r,false),Error.None)
    testing.expect(t,r.view_address==views[STEPS-3],"then goes on back from where the undos had left it")
    for _ in 0..<STEPS-3 {testing.expect_value(t,step(&r,false),Error.None)}
    testing.expect(t,r.view_address==views[0],"down to the view the repository began with")
    testing.expect_value(t,step(&r,false),Error.Invalid_Argument)
}

// A working commit a new one leaves behind goes from the view when it holds
// nothing: no file of its own, no description, no branch, and the new commit
// is not on it. Anything else stays visible.
@(test)
a_working_commit_left_empty_goes_from_the_view :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-left-empty");if !ok {return}
    defer store.close(&f.s)
    file,_:=store.put(&f.s,transmute([]u8)string("hello\n"))
    tree,_:=tree_build(&f.s,{File{path="hello.txt",kind=.File,address=file,size=6}})
    Left :: enum {Empty,Described,With_A_File,Branched,Under_The_New_One}
    stays:=[Left]bool{.Empty=false,.Described=true,.With_A_File=true,.Branched=true,.Under_The_New_One=true}
    for left in Left {
        r:Repo
        testing.expect_value(t,repo_create(&r,&f.s,identity_make(),random_id(Workspace_Id)),Error.None)
        defer repo_close(&r)
        root:=repo_working(&r)
        _,se:=commit_snapshot(&r,tree)
        testing.expect_value(t,se,Error.None)
        base:=repo_working(&r)
        testing.expect(t,base!=root)
        working,ne:=commit_new(&r,{base})
        testing.expect_value(t,ne,Error.None)
        on:=base
        switch left {
        case .Empty:
        case .Described: working,_=commit_describe(&r,working,"kept")
        case .With_A_File:
            empty,_:=tree_empty(&f.s)
            working,_=commit_snapshot(&r,empty)
        case .Branched: testing.expect_value(t,branch_put(&r,"here",working),Error.None)
        case .Under_The_New_One: on=working
        }
        next,e:=commit_new(&r,{on})
        testing.expectf(t,e==.None,"%v: %v",left,e)
        // Main, which was on it with the branch, stands on top of it.
        testing.expectf(t,slice.contains(r.view.heads[:],working)==(stays[left] && left!=.Under_The_New_One && left!=.Branched),"%v: whether the commit left is a head",left)
        testing.expectf(t,len(r.view.heads)==(stays[left] && left!=.Under_The_New_One?2:1) && slice.contains(r.view.heads[:],next),"%v: the heads are %d",left,len(r.view.heads))
        if !stays[left] {
            testing.expectf(t,op_undo(&r,r.op)==.None && slice.contains(r.view.heads[:],working),"%v: an undo brings the commit back",left)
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
    first,_:=commit_snapshot(&r,tree(&f.s,"first\n"))
    kept,_:=commit_snapshot(&r,tree(&f.s,"kept\n"))
    testing.expect_value(t,branch_put(&r,"main",kept),Error.None)
    // What a commit attaches is kept as its tree is, and so is what a kept view's commit attaches.
    attached,ae:=store.put(&f.s,transmute([]u8)string("an agent's turn"))
    testing.expect_value(t,ae,store.Error.None)
    attached_kept,ake:=store.put(&f.s,transmute([]u8)string("a turn of the working copy"))
    testing.expect_value(t,ake,store.Error.None)
    working:=commit_get(&f.s,repo_working(&r),context.temp_allocator) or_else Commit{}
    working.attachments={{1,attached_kept}}
    repo_enter(&r)
    rewrite_tx,_:=tx_begin(&r)
    testing.expect_value(t,commit_sign_as(&working,&r.identity),Error.None)
    working_revision,we:=commit_put(&f.s,&working,&r.identity)
    testing.expect_value(t,we,Error.None)
    testing.expect_value(t,tx_rewrite(&rewrite_tx,repo_working(&r),working_revision),Error.None)
    testing.expect_value(t,tx_commit(&rewrite_tx,.Snapshot,"attach"),Error.None)
    repo_leave(&r)
    kept=working_revision
    published_commit:=Commit{id=random_id(Commit_Id),tree=tree(&f.s,"published\n"),author=identity.key,created=1,written=1,attachments={{1,attached}},description="only the shared branches name it"}
    published,_:=commit_put(&f.s,&published_commit,&identity)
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
    testing.expect(t,object_present(&f.s,attached) && object_present(&f.s,attached_kept),"what a kept commit attaches survives the sweep")
    for revision in ([]Revision{kept,published,repo_working(&r)}) {
        files:=make([dynamic]File,context.temp_allocator)
        c,ce:=commit_get(&f.s,revision,context.temp_allocator)
        testing.expect(t,ce==.None && tree_files(&f.s,c.tree,&files,context.temp_allocator)==.None,"what a view or the shared branches reach stays whole")
    }

    // After the prune every operation undoes; the prune and what came before it do not,
    // one at a time or down to an operation.
    testing.expect_value(t,op_undo(&r,r.op),Error.Pruned)
    testing.expect_value(t,op_undo(&r,before),Error.Pruned)
    _,walked:=op_undo_target(&r)
    testing.expect_value(t,walked,Error.Pruned)
    view:=r.view_address
    _,e:=commit_describe(&r,repo_working(&r),"after the prune")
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
    testing.expect_value(t,branch_put(&a.repo,"from-a",repo_working(&a.repo)),Error.None)
    testing.expect_value(t,branch_put(&b.repo,"from-b",repo_working(&b.repo)),Error.None)
    refs,_:=store.ref_list(&f.s,a.repo.namespace,context.temp_allocator)
    ops:=0
    for ref in refs {if strings.has_prefix(ref.name,"ws-") {ops+=1}}
    testing.expect_value(t,ops,2)

    testing.expect_value(t,repo_refresh(&a.repo),Error.None)
    merged,_:=op_get(&f.s,a.repo.op,context.temp_allocator)
    testing.expect_value(t,merged.kind,Op_Kind.Merge)
    testing.expect_value(t,len(merged.parents),2)
    testing.expect(t,view_branch(&a.repo.view,"from-a")!=nil && view_branch(&a.repo.view,"from-b")!=nil,"the merged view keeps both")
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
    testing.expect(t,undone.workspace==b.repo.workspace && undone.kind==.Branch,"b's own branch")
    testing.expect_value(t,op_undo(&b.repo,target),Error.None)
    testing.expect(t,view_branch(&b.repo.view,"from-b")==nil && view_branch(&b.repo.view,"from-a")!=nil,"only b's operation is taken back")
    testing.expect_value(t,len(b.repo.view.workspaces),2)

    // a writes another operation apart and b reads both: under that merge b's redo still
    // takes its own undo back and keeps what a did, and the undo after it is b's branch again.
    testing.expect_value(t,branch_put(&a.repo,"later-a",repo_working(&a.repo)),Error.None)
    testing.expect_value(t,repo_refresh(&b.repo),Error.None)
    merged,_=op_get(&f.s,b.repo.op,context.temp_allocator)
    testing.expect_value(t,merged.kind,Op_Kind.Merge)
    redo,re:=op_redo_target(&b.repo)
    redone,_:=op_get(&f.s,redo,context.temp_allocator)
    testing.expect(t,re==.None && redone.kind==.Undo && redone.workspace==b.repo.workspace,"b's undo, under the merge")
    testing.expect_value(t,op_undo(&b.repo,redo),Error.None)
    testing.expect(t,view_branch(&b.repo.view,"from-b")!=nil && view_branch(&b.repo.view,"from-a")!=nil && view_branch(&b.repo.view,"later-a")!=nil,"the redo brings b's branch and keeps a's")
    _,re=op_redo_target(&b.repo)
    testing.expect_value(t,re,Error.Missing)
    target,te=op_undo_target(&b.repo)
    undone,_=op_get(&f.s,target,context.temp_allocator)
    testing.expect(t,te==.None && undone.workspace==b.repo.workspace && undone.kind==.Branch,"b's own branch again, past its undo, its redo and both merges")
    // a, which undid nothing, has nothing to redo under what it read of b.
    testing.expect_value(t,repo_refresh(&a.repo),Error.None)
    _,re=op_redo_target(&a.repo)
    testing.expect_value(t,re,Error.Missing)
    target,te=op_undo_target(&a.repo)
    undone,_=op_get(&f.s,target,context.temp_allocator)
    testing.expect(t,te==.None && undone.workspace==a.repo.workspace && undone.description!="" && undone.kind==.Branch,"a's own newest branch")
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
    testing.expect(t,status.revision==one,"the working copy is the commit switched to")
    testing.expect_value(t,read(root,"a.txt"),"a1")
    testing.expect_value(t,read(root,"b.txt"),"b1")
    testing.expect_value(t,read(root,"c/d.txt"),"d1")
    testing.expect_value(t,read(root,"e.txt"),"<missing>")
    testing.expect(t,w.state.target=={},"no switch is left under way")
    _=two

    // What a list of projects shows of the workspace, read without opening it: its working
    // commit, and a branch on it once one points there.
    commit,branch,on:=workspace_working_of(&f.s,root)
    one_commit,_:=commit_get(&f.s,one,context.temp_allocator)
    testing.expect(t,on && commit==one_commit.id && branch=="","the working commit, read without opening the workspace")
    testing.expect_value(t,branch_put(&w.repo,"main",one),Error.None)
    _,branch,on=workspace_working_of(&f.s,root)
    testing.expect_value(t,branch,"main")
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
    testing.expect_value(t,workspace_add(&v,sibling_root,w.repo.s,root,identity),Error.None)
    testing.expect_value(t,workspace_switch(&v,one),Error.None)
    // Where the file system clones, the sibling's file is taken by its row with no read of its
    // bytes; where it does not, the store writes it.
    probe:=strings.concatenate({sibling_root,"/probe"},context.temp_allocator)
    cloned:=base.file_clone(a_path,probe,file_permissions(false))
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

// A commit splits by paths in one operation: the first half keeps its id,
// parents and description with the files picked over its parents and a
// conflict it inherits; the second, on it, keeps the whole tree, and what
// pointed at the commit follows it. What is not a file the commit touched is
// refused with why. One undo gives the view before; an edit on disk after the
// last snapshot reaches the next one.
@(test)
a_commit_splits_by_paths_and_undoes_in_one_operation :: proc(t:^testing.T) {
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
    before_split,_:=commit_get(&f.s,split,context.temp_allocator)
    totals,_:=tree_totals(&f.s,before_split.tree)
    testing.expect_value(t,totals.conflicts,1)

    // A branch and a child on it, and another workspace, of another key, on it too.
    testing.expect_value(t,branch_put(&w.repo,"wip",split),Error.None)
    child,_:=commit_new(&w.repo,{split},"child")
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
        _,_,re:=commit_split(&b.repo,split,refusal.paths,nil,&why)
        testing.expectf(t,re==.Invalid_Argument && strings.contains(why,refusal.says),"%v: %v %q",refusal.paths,re,why)
    }

    // An edit on disk after the last snapshot.
    write(t,root,"edit.txt","v3, on disk",30*time.Minute)
    before:=b.repo.view_address
    why:string
    // A split cut after its objects and before its commit moved nothing.
    b.repo.cut_commit=true
    cut_first,_,ce:=commit_split(&b.repo,split,{"new.txt","gone.txt","art","d","d/x.txt"},nil,&why)
    testing.expect_value(t,ce,Error.Io)
    testing.expect(t,b.repo.view_address==before && cut_first!={},"the view is the one before the cut split")
    first,second,se:=commit_split(&b.repo,split,{"new.txt","gone.txt","art","d","d/x.txt"},nil,&why)
    if !testing.expectf(t,se==.None,"%v %s",se,why) {return}
    after:=b.repo.view_address
    op,_:=op_get(&f.s,b.repo.op,context.temp_allocator)
    testing.expect(t,op.kind==.Rewrite && len(op.parents)==1,"one operation")
    a,_:=commit_get(&f.s,first,context.temp_allocator)
    z,_:=commit_get(&f.s,second,context.temp_allocator)
    testing.expect(t,a.id==before_split.id && a.created==before_split.created && a.description=="work" && slice.equal(a.parents,before_split.parents),"the first keeps the commit's id, parents and text")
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
    value,_:=branch_stands(&b.repo,view_branch(&b.repo.view,"wip"))
    testing.expect(t,value==second || commit_parent(t,&f.s,value)==second,"the branch follows the second")
    testing.expect(t,!slice.contains(b.repo.view.heads[:],split) && !slice.contains(b.repo.view.heads[:],first))
    moved:Revision
    for h in b.repo.view.heads {
        if c,_:=commit_get(&f.s,h,context.temp_allocator);c.description=="child" {moved=h}
    }
    moved_commit,_:=commit_get(&f.s,moved,context.temp_allocator)
    testing.expect(t,moved!=child && len(moved_commit.parents)==1 && moved_commit.parents[0]==second && moved_commit.tree==tree_of(t,&f.s,child),"the child moves onto the second as it was")

    testing.expect_value(t,op_undo(&b.repo,b.repo.op),Error.None)
    testing.expect(t,b.repo.view_address==before,"one undo gives the view before the split")
    testing.expect_value(t,op_undo(&b.repo,b.repo.op),Error.None)
    testing.expect(t,b.repo.view_address==after,"undoing the undo splits again")

    // The working copy kept its files, and the edit on disk reaches the second.
    testing.expect_value(t,read(root,"edit.txt"),"v3, on disk")
    report,e=workspace_snapshot(&w)
    testing.expect_value(t,e,Error.None)
    now,_:=commit_get(&f.s,report.revision,context.temp_allocator)
    testing.expect(t,now.id==z.id && now.parents[0]==first,"the working copy is the second")
    testing.expect_value(t,paths_of(&f.s,z.tree,now.tree),"edit.txt")
}

// The packages of Kai build from a repository of their own: what they import is
// theirs, or one of the few packages under them that go there too; of their
// tests also.
@(test)
kai_imports_stay_engine_agnostic :: proc(t:^testing.T) {
    here,_:=os.split_path(#file)
    engine:=strings.concatenate({here,"/.."},context.temp_allocator)
    own:=[]string{"store","std/diff","transport","kai","kai/authority","kai/remote","kai/cache","kai/hub","kai/client","kai/cli","tools/kai"}
    under:=[]string{"std/base","std/blake3","std/jobs","std/compressor/data","std/subprocess","third_party/sqlite"}
    for folder in own {
        listed,e:=os.read_all_directory_by_path(path_join(engine,folder),context.temp_allocator)
        testing.expectf(t,e==nil,"%s is a package of Kai",folder)
        sources:=0
        for info in listed {
            if !strings.has_suffix(info.name,".odin") {continue}
            sources+=1
            bytes,re:=os.read_entire_file(info.fullpath,context.temp_allocator)
            testing.expect(t,re==nil,info.fullpath)
            text:=string(bytes)
            for line in strings.split_lines_iterator(&text) {
                trimmed:=strings.trim_space(line)
                if !strings.has_prefix(trimmed,"import ") && !strings.has_prefix(trimmed,"foreign import ") {continue}
                first,last:=strings.index_byte(trimmed,'"'),strings.last_index_byte(trimmed,'"')
                if first<0 || last<=first {continue}
                path:=trimmed[first+1:last]
                name:=strings.trim_prefix(path,"mirai:")
                // A library of the system, or one beside the package, belongs to no other package.
                ok:=strings.has_prefix(path,"base:") || strings.has_prefix(path,"core:") || strings.has_prefix(path,"system:")
                ok||=len(name)<len(path) && (slice.contains(own,name) || slice.contains(under,name))
                testing.expectf(t,ok,"%s/%s imports %s, which is no package of Kai or under it",folder,info.name,path)
            }
        }
        testing.expectf(t,sources>0,"%s has sources",folder)
    }
}

// Moves revision onto other parents.
commit_rebase :: proc(r:^Repo,revision:Revision,onto:[]Revision) -> (rewritten:Revision,error:Error) {
    if len(onto)==0 || len(onto)>PARENTS_MAX {return {},.Invalid_Argument}
    c:=commit_get(r.s,revision,context.temp_allocator) or_return
    from_tree:=parents_tree(r,c.parents) or_return
    onto_tree:=parents_tree(r,onto) or_return
    tree:=tree_rebase(&r.merger,c.tree,from_tree,onto_tree) or_return
    repo_enter(r) or_return
    defer repo_leave(r)
    tx:=tx_begin(r) or_return
    c.parents=onto
    c.tree=tree
    c.written=time.now()._nsec
    commit_sign_as(&c,&r.identity) or_return
    rewritten=commit_put(r.s,&c,&r.identity) or_return
    tx_rewrite(&tx,revision,rewritten) or_return
    if _,e:=append(&tx.view.heads,rewritten);e!=nil {return {},.Out_Of_Memory}
    tx_commit(&tx,.Rewrite,"rebase commit") or_return
    return
}

// Points the branch name at revision, as a program that takes no turn and
// reads nothing newer would.
@(private="file")
branch_put :: proc(r:^Repo,name:string,revision:Revision) -> Error {
    r.turns+=1
    defer r.turns-=1
    tx:=tx_begin(r) or_return
    view_branch_put(&tx.view,name,revision) or_return
    if revision==repo_working(r) {tx.on=name}
    return tx_commit(&tx,.Branch,"set branch")
}

// Abandons revision: its children move onto its parents, a branch on it
// moves to its first parent, and a workspace on it gets a new empty commit on
// its parents.
commit_abandon :: proc(r:^Repo,revision:Revision) -> Error {
    c:=commit_get(r.s,revision,context.temp_allocator) or_return
    repo_enter(r) or_return
    defer repo_leave(r)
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
    for &b in tx.view.branches {
        parent:=len(c.parents)>0 ? c.parents[0] : Revision{}
        for &a in b.terms.adds {if a==revision {a=parent}}
        for &x in b.terms.removes {if x==revision {x=parent}}
        terms_simplify(&b.terms)
    }
    branches_prune(&tx.view)
    for &w in tx.view.workspaces {
        if w.revision!=revision {continue}
        tree:=parents_tree(r,c.parents) or_return
        w.revision=commit_create(&tx,c.parents,tree,"") or_return
    }
    return tx_commit(&tx,.Rewrite,"abandon commit")
}

// Makes revision this workspace's working copy and writes its files, after a
// snapshot keeps what was on disk.
workspace_switch :: proc(w:^Workspace,revision:Revision) -> Error {
    workspace_snapshot(w) or_return
    c:=commit_get(w.repo.s,revision,context.temp_allocator) or_return
    repo_enter(&w.repo) or_return
    defer repo_leave(&w.repo)
    tx:=tx_begin(&w.repo) or_return
    workspace_point(&tx,w.repo.workspace,revision) or_return
    tx_commit(&tx,.Workspace,"switch workspace") or_return
    return checkout(w,c.tree)
}

// A workspace added beside another, which an editor may hold, clones its
// files and starts on the parent of its working copy; once forgotten its
// edits stay a visible commit (none when it had none), the view no longer
// lists it, its state leaves the folder while its files stay, and the next
// prune drops its ref.
// Where the branches of r stand, by name, with the one its workspace is on marked.
@(private="file")
branches_text :: proc(r:^Repo,names:map[Revision]string) -> string {
    out:=make([dynamic]string,context.temp_allocator)
    for &b in r.view.branches {
        at,_:=branch_stands(r,&b)
        on:=view_branch_of(&r.view,r.workspace)==b.name
        append(&out,strings.concatenate({on?"*":"",b.name,"=",names[at] or_else "?"},context.temp_allocator))
    }
    return strings.join(out[:]," ",context.temp_allocator)
}

// The branch a workspace is on follows its commits, stays with what the
// workspace left there, and goes back and forth with undo and redo, one
// operation each; on no branch a commit is made all the same.
@(test)
a_branch_follows_the_workspace_that_is_on_it :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-branch");if !ok {return}
    defer store.close(&f.s)
    root:=folder_of(&f,"game")
    w:Workspace
    write(t,root,"a.txt","0\n")
    testing.expect_value(t,workspace_create(&w,root,&f.s,identity_make()),Error.None)
    defer workspace_close(&w)
    r:=&w.repo
    names:=make(map[Revision]string,context.temp_allocator)
    names[{}]="nothing"
    testing.expect_value(t,branches_text(r,names),"*main=nothing")
    testing.expect_value(t,branch_new(r,"early"),Error.Invalid_Argument)

    // does: commit <name>, new <branch>, onto <branch>, at <commit>, remove <branch>. After it the branches are says.
    Step :: struct {does,name,says:string,error:Error}
    steps:=[]Step{
        {"commit","one","*main=one",.None},
        {"commit","two","*main=two",.None},
        {"new","hero","*hero=two main=two",.None},
        {"new","hero","*hero=two main=two",.Invalid_Argument},
        {"new","a b","*hero=two main=two",.Invalid_Argument},
        {"commit","three","*hero=three main=two",.None},
        {"remove","hero","*hero=three main=two",.Invalid_Argument},
        {"remove","main","*hero=three main=two",.Invalid_Argument},
        {"onto","main","hero=three *main=two",.None},
        {"commit","four","hero=three *main=four",.None},
        {"at","one","hero=three main=four",.None},
        {"commit","five","hero=three main=four",.None},
        {"new","fix","*fix=five hero=three main=four",.None},
        {"onto","main","fix=five hero=three *main=four",.None},
        {"remove","fix","hero=three *main=four",.None},
        {"remove","fix","hero=three *main=four",.Invalid_Argument},
        // An edit nobody committed stays with the branch.
        {"edit","six","hero=three *main=four",.None},
        {"onto","hero","*hero=three main=six",.None},
        {"onto","main","hero=three *main=six",.None},
    }
    said:=make([dynamic]string,context.temp_allocator)
    ops:=make([dynamic]store.Hash,context.temp_allocator)
    append(&said,branches_text(r,names))
    append(&ops,r.op)
    for step,i in steps {
        e:Error
        at:Revision
        for revision,name in names {if name==step.name {at=revision}}
        if b:=view_branch(&r.view,step.name);b!=nil {at,_=branch_stands(r,b)}
        switch step.does {
        case "commit","edit":
            write(t,root,"a.txt",strings.concatenate({step.name,"\n"},context.temp_allocator),0)
            _,e=workspace_snapshot(&w)
            if step.does=="edit" {
                names[repo_working(r)]=step.name
                break
            }
            _,e=workspace_new(&w,{repo_working(r)},closing=step.name)
            names[commit_parent(t,&f.s,repo_working(r))]=step.name
        case "new": e=branch_new(r,step.name)
        case "remove": e=branch_remove(r,step.name)
        case "onto": _,e=workspace_new(&w,{at},onto=step.name)
        case "at": _,e=workspace_new(&w,{at},onto="")
        }
        testing.expectf(t,e==step.error,"%d %s %s: %v",i,step.does,step.name,e)
        testing.expectf(t,branches_text(r,names)==step.says,"%d %s %s: %s",i,step.does,step.name,branches_text(r,names))
        if r.op!=ops[len(ops)-1] {
            append(&ops,r.op)
            append(&said,branches_text(r,names))
        }
    }
    testing.expect_value(t,read(root,"a.txt"),"six\n")
    // Every commit made is still there, whatever branch it lost.
    for revision,name in names {
        if revision=={} {continue}
        graph_extend(&r.graph,&f.s,r.view.heads[:])
        testing.expectf(t,graph_reaches(&r.graph,r.view.heads[:],revision),"%s is visible",name)
    }

    // Undo walks back over the operations and redo forward, the branches with them.
    walk:=0
    last:=branches_text(r,names)
    for {
        op,e:=op_undo_target(r)
        if e!=.None {break}
        testing.expect_value(t,op_undo(r,op),Error.None)
        walk+=1
        now:=branches_text(r,names)
        found:=false
        for text in said {found||=text==now}
        testing.expectf(t,found || strings.contains(now,"?"),"undo %d gives branches the repository had: %s",walk,now)
    }
    testing.expect_value(t,branches_text(r,names),"*main=nothing")
    for _ in 0..<walk {
        op,e:=op_redo_target(r)
        testing.expect_value(t,e,Error.None)
        testing.expect_value(t,op_undo(r,op),Error.None)
    }
    testing.expect_value(t,branches_text(r,names),last)
}

// A branch may be left on a commit another workspace still works on, by its id
// or as an undo brings that one back there: neither workspace is on it then,
// the other stays on its own, and it holds what it held.
@(test)
a_branch_left_on_a_commit_another_works_on_is_nobodys :: proc(t:^testing.T) {
    for on in ([2]string{"main",""}) {
        f,ok:=fixture(t,on==""?"kai-branch-none":"kai-branch-shared");if !ok {return}
        defer store.close(&f.s)
        root_a,root_b:=folder_of(&f,"a"),strings.concatenate({f.folder,"/b"},context.temp_allocator)
        write(t,root_a,"a.txt","0\n")
        a,b:Workspace
        testing.expect_value(t,workspace_create(&a,root_a,&f.s,identity_make()),Error.None)
        defer workspace_close(&a)
        workspace_snapshot(&a)
        workspace_new(&a,{repo_working(&a.repo)},closing="one")
        one:=commit_parent(t,&f.s,repo_working(&a.repo))
        testing.expect_value(t,workspace_add(&b,root_b,&f.s,root_a,identity_make()),Error.None)
        defer workspace_close(&b)
        if on=="" {workspace_new(&a,{one},onto="")}
        write(t,root_a,"a.txt","1\n",1)
        workspace_snapshot(&a)
        // b makes fix where a works, or a leaves first and comes back.
        fix :: proc(t:^testing.T,b:^Workspace,name:string,at,then:Revision) {
            _,e:=workspace_new(b,{at},onto="")
            testing.expect_value(t,e,Error.None)
            testing.expect_value(t,branch_new(&b.repo,name),Error.None)
            _,e=workspace_new(b,{then},onto="")
            testing.expect_value(t,e,Error.None)
        }
        apart :: proc(t:^testing.T,a,b:^Workspace,on,name:string,loc:=#caller_location) {
            workspace_snapshot(a)
            r:=&a.repo
            stands,_:=branch_stands(r,view_branch(&r.view,name))
            graph_extend(&r.graph,r.s,r.view.heads[:])
            testing.expectf(t,view_branch_of(&r.view,r.workspace)==on,"a is on %q",view_branch_of(&r.view,r.workspace),loc=loc)
            testing.expect(t,view_branch_workspace(&r.view,name)=={},"nobody is on it",loc=loc)
            testing.expect(t,graph_reaches(&r.graph,{stands},repo_working(r)),"it holds what a works on",loc=loc)
        }
        fix(t,&b,"fix",repo_working(&a.repo),one)
        apart(t,&a,&b,on,"fix")
        write(t,root_a,"a.txt","2\n",2)
        apart(t,&a,&b,on,"fix")

        working:=repo_working(&a.repo)
        workspace_new(&a,{one},onto="")
        fix(t,&b,"late",working,one)
        target,_:=op_undo_target(&a.repo)
        testing.expect_value(t,op_undo(&a.repo,target),Error.None)
        apart(t,&a,&b,on,"late")
        apart(t,&a,&b,on,"fix")
    }
}

// A workspace leaves main, another commits there and leaves it too: neither
// an undo nor a redo of the first takes that commit off main, and one that
// would is on none after it.
@(test)
an_undo_takes_no_commit_of_another_off_a_branch :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-undo-moved");if !ok {return}
    defer store.close(&f.s)
    root_a,root_b:=folder_of(&f,"a"),strings.concatenate({f.folder,"/b"},context.temp_allocator)
    write(t,root_a,"a.txt","0\n")
    a,b:Workspace
    testing.expect_value(t,workspace_create(&a,root_a,&f.s,identity_make()),Error.None)
    defer workspace_close(&a)
    workspace_snapshot(&a)
    _,e:=workspace_new(&a,{repo_working(&a.repo)},closing="one")
    one:=commit_parent(t,&f.s,repo_working(&a.repo))
    testing.expect_value(t,branch_new(&a.repo,"side"),Error.None)
    testing.expect_value(t,workspace_add(&b,root_b,&f.s,root_a,identity_make()),Error.None)
    defer workspace_close(&b)
    main_holds :: proc(t:^testing.T,r:^Repo,on:string,revision:Revision,when_:string,loc:=#caller_location) {
        at,_:=branch_stands(r,view_branch(&r.view,"main"))
        testing.expectf(t,at==revision && view_branch_of(&r.view,r.workspace)==on,"%s: main moved %v, a is on %q",when_,at!=revision,view_branch_of(&r.view,r.workspace),loc=loc)
    }
    // b on main: a commit there, then off it again.
    visit :: proc(t:^testing.T,b:^Workspace,text:string) -> Revision {
        workspace_snapshot(b)
        stands,_:=branch_stands(&b.repo,view_branch(&b.repo.view,"main"))
        workspace_new(b,{stands},onto="main")
        write(t,b.root,text,text)
        workspace_snapshot(b)
        workspace_new(b,{repo_working(&b.repo)},closing=text)
        made:=commit_parent(t,b.repo.s,repo_working(&b.repo))
        workspace_new(b,{made},onto="")
        return made
    }
    two:=visit(t,&b,"two")
    target,te:=op_undo_target(&a.repo)
    testing.expect_value(t,te,Error.None)
    testing.expect_value(t,op_undo(&a.repo,target),Error.None)
    main_holds(t,&a.repo,"",two,"undo")

    // The same of a redo: a leaves main, takes it back, b moves it, and a does the leaving and the coming again.
    _,e=workspace_new(&a,{two},onto="main")
    testing.expect_value(t,e,Error.None)
    _,e=workspace_new(&a,{one},onto="")
    testing.expect_value(t,e,Error.None)
    target,_=op_undo_target(&a.repo)
    testing.expect_value(t,op_undo(&a.repo,target),Error.None)
    main_holds(t,&a.repo,"main",two,"nobody moved it")
    target,_=op_undo_target(&a.repo)
    testing.expect_value(t,op_undo(&a.repo,target),Error.None)
    main_holds(t,&a.repo,"",two,"before it came")
    three:=visit(t,&b,"three")
    target,te=op_redo_target(&a.repo)
    testing.expect_value(t,te,Error.None)
    testing.expect_value(t,op_undo(&a.repo,target),Error.None)
    main_holds(t,&a.repo,"",three,"redo")

    // One b removed since stays removed.
    testing.expect_value(t,branch_new(&a.repo,"side"),Error.None)
    _,e=workspace_new(&a,{one},onto="")
    testing.expect_value(t,e,Error.None)
    testing.expect_value(t,branch_remove(&b.repo,"side"),Error.None)
    testing.expect_value(t,repo_refresh(&a.repo),Error.None)
    target,_=op_undo_target(&a.repo)
    testing.expect_value(t,op_undo(&a.repo,target),Error.None)
    main_holds(t,&a.repo,"",three,"a branch removed")
    testing.expect(t,view_branch(&a.repo.view,"side")==nil,"side stays removed")

    // b describes the commit under a's newest again, so a stands on another than its operation left: its undo would change nothing, and says so until b's is undone.
    for on in ([2]string{"over",""}) {
        testing.expect_value(t,branch_new(&a.repo,"over"),Error.None)
        if on!="" {
            _,e=workspace_new(&a,{one},onto="")
            testing.expect_value(t,e,Error.None)
        }
        _,e=commit_describe(&b.repo,one,"one, said better")
        testing.expect_value(t,e,Error.None)
        testing.expect_value(t,repo_refresh(&a.repo),Error.None)
        target,_=op_undo_target(&a.repo)
        testing.expect_value(t,op_undo(&a.repo,target),Error.Depended)
        of_b,_:=op_undo_target(&b.repo)
        testing.expect_value(t,op_undo(&b.repo,of_b),Error.None)
        testing.expect_value(t,op_undo(&a.repo,target),Error.None)
        testing.expect_value(t,view_branch_of(&a.repo.view,a.repo.workspace),on)
        if on!="" {
            target,_=op_undo_target(&a.repo)
            testing.expect_value(t,op_undo(&a.repo,target),Error.None)
        }
    }
}

// Two workspaces of a repository, each on a branch of its own: neither an
// undo, a redo, a reset nor operations written apart ever move the branch the
// other is on, and what a store of before branches holds reads as main.
@(test)
a_branch_stays_with_its_workspace_whatever_another_does :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-branch-apart");if !ok {return}
    defer store.close(&f.s)
    root_a,root_b:=folder_of(&f,"a"),strings.concatenate({f.folder,"/b"},context.temp_allocator)
    write(t,root_a,"a.txt","0\n")
    a,b:Workspace
    testing.expect_value(t,workspace_create(&a,root_a,&f.s,identity_make()),Error.None)
    defer workspace_close(&a)
    commit_in :: proc(t:^testing.T,w:^Workspace,text:string,loc:=#caller_location) -> Revision {
        write(t,w.root,text,text,0,loc)
        workspace_snapshot(w)
        _,e:=workspace_new(w,{repo_working(&w.repo)},closing=text)
        testing.expect_value(t,e,Error.None,loc=loc)
        return commit_parent(t,w.repo.s,repo_working(&w.repo))
    }
    stands :: proc(r:^Repo,name:string) -> Revision {
        b:=view_branch(&r.view,name)
        if b==nil {return {}}
        at,_:=branch_stands(r,b)
        return at
    }
    one:=commit_in(t,&a,"one")
    begin:=a.repo.op
    testing.expect_value(t,workspace_add(&b,root_b,&f.s,root_a,identity_make()),Error.None)
    defer workspace_close(&b)
    testing.expect_value(t,view_branch_of(&b.repo.view,b.repo.workspace),"")
    testing.expect_value(t,branch_new(&b.repo,"b"),Error.None)
    _,taken:=commit_new(&b.repo,{one},onto="main")
    testing.expect_value(t,taken,Error.Invalid_Argument)

    // a makes hero and leaves it; b goes onto it and commits. a's undo takes a back, never hero from b.
    testing.expect_value(t,repo_refresh(&a.repo),Error.None)
    testing.expect_value(t,branch_new(&a.repo,"hero"),Error.None)
    _,e:=workspace_new(&a,{one},onto="main")
    testing.expect_value(t,e,Error.None)
    workspace_snapshot(&b)
    _,e=workspace_new(&b,{one},onto="hero")
    testing.expect_value(t,e,Error.None)
    two:=commit_in(t,&b,"two")
    workspace_snapshot(&a)
    for step in 0..<4 {
        target,te:=op_undo_target(&a.repo)
        if step>=2 {target,te=op_redo_target(&a.repo)}
        testing.expect_value(t,te,Error.None)
        testing.expect_value(t,op_undo(&a.repo,target),Error.None)
        testing.expectf(t,view_branch_of(&a.repo.view,b.repo.workspace)=="hero" && stands(&a.repo,"hero")==two,"step %d leaves hero with b",step)
    }
    testing.expect_value(t,view_branch_of(&a.repo.view,a.repo.workspace),"main")

    // A reset of a to before hero takes back a's side alone.
    three:=commit_in(t,&a,"three")
    testing.expect_value(t,stands(&a.repo,"main"),three)
    testing.expect_value(t,workspace_reset(&a,begin),Error.None)
    testing.expect(t,stands(&a.repo,"main")==one && stands(&a.repo,"hero")==two && view_branch(&a.repo.view,"b")!=nil,"main went back, hero and b did not")

    // Both commit without seeing the other's: the merge keeps each branch with its workspace.
    workspace_snapshot(&b)
    at_a,ae:=commit_new(&a.repo,{repo_working(&a.repo)},closing="apart in a")
    at_b,be:=commit_new(&b.repo,{repo_working(&b.repo)},closing="apart in b")
    testing.expect(t,ae==.None && be==.None)
    testing.expect_value(t,repo_refresh(&a.repo),Error.None)
    for x in ([]struct {name:string,id:Workspace_Id,working:Revision}{{"main",a.repo.workspace,at_a},{"hero",b.repo.workspace,at_b}}) {
        testing.expect_value(t,view_branch_of(&a.repo.view,x.id),x.name)
        testing.expect_value(t,view_workspace(&a.repo.view,x.id),x.working)
    }
    // b looked before a went onto the branch: it is refused, and neither moves.
    testing.expect_value(t,repo_refresh(&b.repo),Error.None)
    _,ae=commit_new(&a.repo,{one},onto="b")
    testing.expect_value(t,ae,Error.None)
    b_working:=repo_working(&b.repo)
    _,be=commit_new(&b.repo,{one},onto="b")
    testing.expect_value(t,be,Error.Invalid_Argument)
    testing.expect_value(t,branch_new(&b.repo,"b"),Error.Invalid_Argument)
    testing.expect_value(t,branch_remove(&b.repo,"b"),Error.Invalid_Argument)
    testing.expect(t,repo_working(&b.repo)==b_working && view_branch_of(&b.repo.view,b.repo.workspace)=="hero" && view_branch_of(&b.repo.view,a.repo.workspace)=="b")
    // a commits there and leaves it: b, which goes where the branch no longer is, looks again.
    four:=commit_in(t,&a,"four")
    main:=stands(&a.repo,"main")
    _,ae=commit_new(&a.repo,{main},onto="main")
    testing.expect_value(t,ae,Error.None)
    _,be=commit_new(&b.repo,{one},onto="b")
    testing.expect_value(t,be,Error.Busy)
    testing.expect_value(t,stands(&b.repo,"b"),four)

    // An older program takes no turn: the merge gives the branch to one, and the other hears which it lost.
    b.repo.turns+=1
    _,ae=commit_new(&a.repo,{four},onto="b")
    _,be=commit_new(&b.repo,{four},onto="b")
    b.repo.turns-=1
    testing.expect(t,ae==.None && be==.None)
    for r in ([]^Repo{&a.repo,&b.repo}) {
        testing.expect_value(t,repo_refresh(r),Error.None)
        testing.expect_value(t,r.lost,view_branch_of(&r.view,r.workspace)==""?"b":"")
    }
    testing.expect(t,(a.repo.lost=="")!=(b.repo.lost==""),"one has it, one lost it")
    // Its commits are where they were, and it makes a branch of them.
    loser:=a.repo.lost!=""?&a.repo:&b.repo
    testing.expect_value(t,branch_new(loser,"again"),Error.None)
    testing.expect_value(t,stands(loser,"again"),four)
    testing.expect_value(t,repo_refresh(&b.repo),Error.None)

    // A folder that is gone holds no branch; one that moved is found where it is opened.
    folder,found:=workspace_folder(&f.s,b.repo.id,b.repo.workspace)
    testing.expect(t,found && folder==root_b)
    id,repo:=b.repo.workspace,b.repo.id
    workspace_close(&b)
    moved:=strings.concatenate({f.folder,"/",strings.repeat("long-",40,context.temp_allocator)},context.temp_allocator)
    testing.expect(t,os.rename(root_b,moved)==nil)
    _,found=workspace_folder(&f.s,repo,id)
    testing.expect(t,!found)
    testing.expect_value(t,workspace_open(&b,moved,&f.s,identity_make()),Error.None)
    folder,found=workspace_folder(&f.s,repo,id)
    testing.expect(t,found && folder==moved)

    // A view reads as it was written: a workspace on no branch is on none.
    written,read_back:View
    view_init(&written,context.temp_allocator)
    view_init(&read_back,context.temp_allocator)
    append(&written.heads,two)
    append(&written.workspaces,View_Workspace{id,two})
    address,pe:=view_put(&f.s,&written)
    testing.expect_value(t,pe,Error.None)
    testing.expect_value(t,view_get(&f.s,address,&read_back),Error.None)
    testing.expect_value(t,view_branch_of(&read_back,id),"")
    testing.expect_value(t,len(read_back.branches),0)
}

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
        kept,_,fe:=workspace_forget(&b)
        testing.expect_value(t,fe,Error.None)
        testing.expect(t,(kept!={})==c.edit,"an edited workspace leaves its commit, an untouched one none")
        testing.expect(t,read(root_b,"readme.txt")=="<missing>" && read(root_b,"b.txt")=="<missing>","what a commit holds leaves the folder")
        _,still:=workspace_repo_of(root_b)
        testing.expect(t,!still,"the folder is no workspace any more")
        testing.expect_value(t,repo_refresh(&a.repo),Error.None)
        testing.expect(t,view_workspace(&a.repo.view,id)=={},"the view no longer lists it")
        if c.edit {testing.expect(t,slice.contains(a.repo.view.heads[:],kept),"its edits stay a visible commit")}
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

// A commit is reached from tips when it is one of them or an ancestor of
// one, in one walk whatever the tips; a tip or a commit the index does not
// hold reaches and is reached by nothing.
@(test)
a_graph_reaches_a_commit_from_any_of_its_tips :: proc(t:^testing.T) {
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
        append(&g.commit_id,Commit_Id{})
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
        if out!=nil || input.has_base || input.theirs!=nil {return .Unsupported}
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

@(test)
default_server_falls_back_to_official_and_honors_override :: proc(t:^testing.T) {
    addr,key,ok:=server_parse(OFFICIAL_SERVER)
    testing.expect(t,ok && addr=="kai.mirai.net.ar:7350" && key!={},"official server parses")
    saved,had:=os.lookup_env(SERVER_ENV,context.temp_allocator)
    defer if had {_=os.set_env(SERVER_ENV,saved)} else {_=os.unset_env(SERVER_ENV)}

    _=os.unset_env(SERVER_ENV)
    testing.expect_value(t,default_server(context.temp_allocator),OFFICIAL_SERVER)

    _=os.set_env(SERVER_ENV,"   ")
    testing.expect_value(t,default_server(context.temp_allocator),OFFICIAL_SERVER)

    custom:=server_text("127.0.0.1:7350",{0=1})
    _=os.set_env(SERVER_ENV,fmt.tprintf("  %s  ",custom))
    testing.expect_value(t,default_server(context.temp_allocator),custom)
}

@(test)
pending_checks_disk_against_the_commit_without_mutating_the_workspace :: proc(t:^testing.T) {
    f,ok:=fixture(t,"pending")
    if !ok {return}
    defer store.close(&f.s)
    root:=folder_of(&f,"project")
    write(t,root,"game/a","first")
    write(t,root,IGNORE_FILE,"ignored.txt")
    w:Workspace
    if !testing.expect_value(t,workspace_create(&w,root,&f.s,identity_make()),Error.None) {return}
    defer workspace_close(&w)
    check:=proc(t:^testing.T,w:^Workspace,want:string,strict:=false) {
        op:=w.repo.op
        verified:Stat_Index
        path,e:=workspace_pending(w.repo.s,w.root,{"plugins/external"},strict ? &verified : nil)
        testing.expect_value(t,e,Error.None)
        testing.expect_value(t,path,want)
        testing.expect_value(t,w.repo.op,op)
    }
    check(t,&w,"@")
    _,e:=workspace_new(&w,{repo_working(&w.repo)})
    if !testing.expect_value(t,e,Error.None) {return}
    write(t,root,"ignored.txt","ignored")
    write(t,root,"plugins/external/x","external")
    check(t,&w,"")
    check(t,&w,"",true)
    write(t,root,"note.txt","new")
    check(t,&w,"note.txt")
    testing.expect(t,os.remove(path_join(root,"note.txt"))==nil)
    path:=path_join(root,"game/a")
    info,stat_error:=os.stat(path,context.temp_allocator)
    if !testing.expect(t,stat_error==nil) {return}
    write(t,root,"game/a","other")
    check(t,&w,"game/a")
    testing.expect(t,os.change_times(path,info.modification_time,info.modification_time)==nil)
    check(t,&w,"game/a",true)
    write(t,root,"game/a","edit")
    _,e=workspace_snapshot(&w)
    testing.expect_value(t,e,Error.None)
    check(t,&w,"game/a",true)
    testing.expect(t,os.remove(path_join(root,"game/a"))==nil)
    check(t,&w,"game/a")

    // What the one that holds the lock took away for a moment stays its own: only it gives it back.
    away:=path_join(root,"game/a.0123456789abcdef"+OLD_SUFFIX)
    testing.expect(t,os.write_entire_file(away,transmute([]u8)string("edit"))==nil)
    check(t,&w,"game/a")
    check(t,&w,"game/a",true)
    testing.expect(t,os.exists(away) && !os.exists(path),"a reader without the lock renames nothing")
    _,e=workspace_snapshot(&w)
    testing.expect_value(t,e,Error.None)
    testing.expect(t,!os.exists(away) && read(root,"game/a")=="edit","the one with it does")
}

// Work recorded after the clock was ahead for one operation, and is right
// again, is in the log of whoever opens the workspace next.
@(test)
work_after_the_clock_was_ahead_is_in_the_log :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-clock");if !ok {return}
    defer store.close(&f.s)
    root:=folder_of(&f,"work")
    write(t,root,"a.txt","one")
    identity:=identity_make()
    w:Workspace
    if !testing.expect_value(t,workspace_create(&w,root,&f.s,identity),Error.None) {return}
    first:=repo_working(&w.repo)
    testing.expect_value(t,store.ref_set(&f.s,w.repo.namespace,w.repo.ref,w.repo.op,time.time_add(time.now(),24*time.Hour)),store.Error.None)
    write(t,root,"a.txt","two",30*time.Minute)
    made,e:=workspace_new(&w,{first},"next")
    testing.expect_value(t,e,Error.None)
    op:=w.repo.op
    workspace_close(&w)
    if !testing.expect_value(t,workspace_open(&w,root,&f.s,identity),Error.None) {return}
    defer workspace_close(&w)
    testing.expect(t,w.repo.op==op && repo_working(&w.repo)==made,"the operation written last is the one the workspace stands on")
}

// A conflict goes where a folder stood: the files the commit on disk versions
// there go and the conflict is written, and a folder that holds what no commit
// does is refused like that of any file. A switch cut once the conflict is
// written keeps it a conflict.
@(test)
a_conflict_is_written_where_a_folder_stood :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-conflict-folder");if !ok {return}
    defer store.close(&f.s)
    root:=folder_of(&f,"work")
    write(t,root,"a","one\n")
    write(t,root,"c","written after the conflict")
    identity:=identity_make()
    w:Workspace
    if !testing.expect_value(t,workspace_create(&w,root,&f.s,identity),Error.None) {return}
    defer workspace_close(&w)
    from:=repo_working(&w.repo)
    sides:[2]Revision
    for &side,k in sides {
        _,e:=workspace_new(&w,{from},"side")
        testing.expect_value(t,e,Error.None)
        write(t,root,"a",k==0?"left\n":"right\n",time.Duration(50-k)*time.Minute)
        report,_:=workspace_snapshot(&w)
        side=report.revision
    }
    _,e:=workspace_new(&w,{from})
    testing.expect_value(t,e,Error.None)
    os.remove(path_join(root,"a"))
    os.remove(path_join(root,"c"))
    write(t,root,"a/x","versioned")
    write(t,root,"a/.git/HEAD","not versioned")
    report,_:=workspace_snapshot(&w)
    folder:=report.revision
    _,e=workspace_new(&w,sides[:])
    testing.expectf(t,e==.Blocked && strings.contains(workspace_why(&w,e),"a/.git") && read(root,"a/x")=="versioned","refused with nothing removed: %v %s",e,workspace_why(&w,e))

    os.remove_all(path_join(root,"a/.git"))
    _,e=workspace_new(&w,sides[:])
    testing.expect_value(t,e,Error.None)
    text:=read(root,"a")
    testing.expect(t,strings.contains(text,"<<<<<<< ours\nleft\n") && strings.contains(text,"right\n>>>>>>> theirs\n") && len(w.state.conflicts)==1,text)
    merged:=repo_working(&w.repo)

    // The two files this commit alone has go first, then the conflict is written: cut there, before c.
    testing.expect_value(t,workspace_switch(&w,folder),Error.None)
    testing.expect_value(t,read(root,"a/x"),"versioned")
    write(t,root,"b","another file")
    report,_=workspace_snapshot(&w)
    w.cut_after=3
    testing.expect_value(t,workspace_switch(&w,merged),Error.Io)
    workspace_close(&w)
    testing.expect(t,strings.contains(read(root,"a"),"<<<<<<< ours"),"the cut left the conflict written")
    if !testing.expect_value(t,workspace_open(&w,root,&f.s,identity),Error.None) {return}
    status,se:=workspace_status(&w,context.temp_allocator)
    testing.expectf(t,se==.None && status.conflicts==1 && len(w.state.conflicts)==1 && read(root,"a")==text,"the conflict is one still: %v %d %q",se,status.conflicts,read(root,"a"))
    testing.expect_value(t,tree_of(t,&f.s,status.revision),tree_of(t,&f.s,merged))
}

// An undo in a workspace takes back what that workspace did, past what the
// others did since: nothing when it did nothing but begin, and it is refused
// when another one stands on what it would take away. A workspace whose
// working copy another one rewrote merges that with its files instead of
// recording them over it, and one that ended between the operation of a
// snapshot and its state takes its files for that snapshot's.
@(test)
a_workspace_undoes_its_own_and_takes_in_what_others_rewrote :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-undo-own");if !ok {return}
    defer store.close(&f.s)
    root_a,root_b:=folder_of(&f,"a"),folder_of(&f,"b")
    write(t,root_a,"a.txt","1\n2\n3\n4\n5\n")
    identity:=identity_make()
    a,b:Workspace
    if !testing.expect_value(t,workspace_create(&a,root_a,&f.s,identity),Error.None) {return}
    defer workspace_close(&a)
    first,e:=workspace_new(&a,{repo_working(&a.repo)},closing="first")
    testing.expect_value(t,e,Error.None)
    if !testing.expect_value(t,workspace_add(&b,root_b,&f.s,root_a,identity),Error.None) {return}

    // a commits after b began: that is not b's to take back, and b began with nothing under it.
    write(t,root_a,"a.txt","one\n2\n3\n4\n5\n",50*time.Minute)
    second:Revision
    second,e=workspace_new(&a,{repo_working(&a.repo)},closing="second")
    testing.expect_value(t,e,Error.None)
    _,e=workspace_snapshot(&b)
    testing.expect_value(t,e,Error.None)
    target,te:=op_undo_target(&b.repo)
    testing.expectf(t,te==.Invalid_Argument && target=={},"b did nothing to undo: %v",te)
    testing.expect_value(t,branch_put(&b.repo,"b",first),Error.None)
    mine:=b.repo.op
    _,e=workspace_snapshot(&a)
    testing.expect_value(t,branch_put(&a.repo,"a",first),Error.None)
    testing.expect_value(t,repo_refresh(&b.repo),Error.None)
    target,te=op_undo_target(&b.repo)
    testing.expect(t,te==.None && target==mine,"b's own operation, under a's later one")
    steps,ue:=op_undo_to(&b.repo,b.repo.op)
    testing.expect(t,ue==.Invalid_Argument && steps==0,"standing on it, nothing is since")

    // b stands on what a's newest commit made, so a's undo of it is refused, naming the way out.
    testing.expect_value(t,op_undo(&b.repo,mine),Error.None)
    _,e=workspace_new(&b,{commit_parent(t,&f.s,second)})
    testing.expect_value(t,e,Error.None)
    testing.expect_value(t,repo_refresh(&a.repo),Error.None)
    for {
        target,te=op_undo_target(&a.repo)
        if !testing.expect_value(t,te,Error.None) {return}
        o,_:=op_get(&f.s,target,context.temp_allocator)
        if o.kind==.New {break}
        testing.expect_value(t,op_undo(&a.repo,target),Error.None)
    }
    op:=a.repo.op
    testing.expect_value(t,op_undo(&a.repo,target),Error.Depended)
    testing.expect(t,a.repo.op==op && strings.contains(error_text(.Depended),PROGRAM+" undo"),"refused with nothing written")

    // a rewrites the commit b is on while b edits another line: b's snapshot holds both.
    write(t,root_b,"a.txt","one\n2\n3\n4\nfive\n",40*time.Minute)
    tree_a,_:=tree_build(&f.s,{file_entry(t,&f.s,"a.txt","one\n2\n3\n4\n5\n"),file_entry(t,&f.s,"b.txt","from a\n")})
    repo_enter(&a.repo)
    tx,_:=tx_begin(&a.repo)
    _,re:=commit_rewrite(&tx,view_workspace(&a.repo.view,b.repo.workspace),nil,tree_a)
    testing.expect_value(t,re,Error.None)
    testing.expect_value(t,tx_commit(&tx,.Rewrite,"rewrite b's commit"),Error.None)
    repo_leave(&a.repo)
    _,e=workspace_snapshot(&b)
    testing.expect_value(t,e,Error.None)
    testing.expect_value(t,read(root_b,"a.txt"),"one\n2\n3\n4\nfive\n")
    testing.expect_value(t,read(root_b,"b.txt"),"from a\n")
    testing.expect_value(t,tree_paths(t,&b),"a.txt b.txt")

    // Ended after the snapshot's operation and before its state: the next edit is one on top of it.
    state_path:=path_join(root_b,STATE_FOLDER+"/workspace")
    state,_:=os.read_entire_file(state_path,context.temp_allocator)
    write(t,root_b,"a.txt","one\n2\n3\nfour\nfive\n",30*time.Minute)
    _,e=workspace_snapshot(&b)
    testing.expect_value(t,e,Error.None)
    workspace_close(&b)
    testing.expect(t,os.write_entire_file(state_path,state)==nil)
    write(t,root_b,"a.txt","one\n2\n3\nvier\nfive\n",20*time.Minute)
    if !testing.expect_value(t,workspace_open(&b,root_b,&f.s,identity),Error.None) {return}
    defer workspace_close(&b)
    status,se:=workspace_status(&b,context.temp_allocator)
    testing.expect(t,se==.None && status.conflicts==0,"an edit over the snapshot, not beside it")
    testing.expect_value(t,read(root_b,"a.txt"),"one\n2\n3\nvier\nfive\n")
}

@(private="file")
commit_parent :: proc(t:^testing.T,s:^store.Store,revision:Revision) -> Revision {
    c,e:=commit_get(s,revision,context.temp_allocator)
    testing.expect_value(t,e,Error.None)
    return c.parents[0]
}

@(private="file")
file_entry :: proc(t:^testing.T,s:^store.Store,path,text:string) -> File {
    address,e:=store.put(s,transmute([]u8)text)
    testing.expect_value(t,e,store.Error.None)
    return {path=path,kind=.File,address=address,size=u64(len(text))}
}

// A file saved after the snapshot of a switch and before the switch reaches it
// is merged into the commit switched to, or conflicts with it: never written
// over nor removed. The switch still goes through.
@(test)
a_file_saved_while_a_switch_writes_is_kept :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-saved-meanwhile");if !ok {return}
    defer store.close(&f.s)
    // path: "a.txt" the switch replaces, "gone.txt" it removes, "new.txt" it writes, "same.txt"
    // it does not touch, "part/x.txt" it replaces by a file at part.
    Case :: struct {path,saved,after:string,conflicts:int}
    cases:=[?]Case{
        {"a.txt","ONE\n2\n3\n","ONE\n2\nthree\n",0},
        {"gone.txt","saved meanwhile\n","saved meanwhile\n",1},
        {"new.txt","saved meanwhile\n","saved meanwhile\n",1},
        {"same.txt","saved meanwhile\n","saved meanwhile\n",0},
        {"part/x.txt","saved meanwhile\n","saved meanwhile\n",1},
    }
    for c,k in cases {
        root:=folder_of(&f,fmt.tprintf("work%d",k))
        write(t,root,"a.txt","1\n2\nthree\n")
        write(t,root,"new.txt","of the commit\n")
        write(t,root,"same.txt","same\n")
        write(t,root,"part","a file\n")
        w:Workspace
        if !testing.expect_value(t,workspace_create(&w,root,&f.s,identity_make()),Error.None) {return}
        defer workspace_close(&w)
        target:=repo_working(&w.repo)
        _,e:=workspace_new(&w,{target})
        testing.expect_value(t,e,Error.None)
        write(t,root,"a.txt","1\n2\n3\n",50*time.Minute)
        write(t,root,"gone.txt","of this commit\n",50*time.Minute)
        for path in ([]string{"new.txt","part"}) {os.remove(path_join(root,path))}
        write(t,root,"part/x.txt","in a folder\n",50*time.Minute)
        _,e=workspace_snapshot(&w)
        testing.expect_value(t,e,Error.None)

        // What workspace_new does, with a save between its snapshot and its files.
        write(t,root,c.path,c.saved,0)
        revision,ne:=commit_new(&w.repo,{target})
        testing.expect_value(t,ne,Error.None)
        testing.expectf(t,workspace_write(&w,tree_of(t,&f.s,revision))==.None && w.waiting=="","%s: the switch goes through: %s",c.path,w.waiting)
        kept:=false
        for path in ([]string{c.path,"part"}) {kept||=strings.contains(read(root,path),strings.trim_right(c.after,"\n"))}
        files:=make([dynamic]File,context.temp_allocator)
        report,_:=workspace_snapshot(&w)
        tree_files(&f.s,tree_of(t,&f.s,report.revision),&files,context.temp_allocator)
        for file in files {
            if file.kind!=.Conflict {continue}
            terms:=terms_make(Term,context.temp_allocator)
            testing.expect_value(t,conflict_get(&f.s,file.address,&terms),Error.None)
            for side in terms.adds {
                under:=make([dynamic]File,context.temp_allocator)
                if side.kind==.Folder {tree_files(&f.s,side.address,&under,context.temp_allocator)}
                for x in under {
                    bytes,_:=file_bytes(&f.s,x.address,context.temp_allocator)
                    kept||=string(bytes)==c.saved
                }
                if side.kind!=.File || side.address=={} {continue}
                bytes,_:=file_bytes(&f.s,side.address,context.temp_allocator)
                kept||=string(bytes)==c.saved
            }
        }
        testing.expectf(t,kept,"%s: what was saved is on disk or a side of its conflict",c.path)
        testing.expectf(t,len(w.state.conflicts)==c.conflicts,"%s: %d conflicts",c.path,len(w.state.conflicts))
    }
}

// A file of a tree as a test says it: of the id {0=id}.
@(private="file")
Said_File :: struct {
    path,text:string,
    id:u8,
}

@(private="file")
said_tree :: proc(t:^testing.T,s:^store.Store,said:[]Said_File) -> store.Hash {
    files:=make([]File,len(said),context.temp_allocator)
    for f,k in said {
        address,e:=store.put(s,transmute([]u8)f.text)
        testing.expect_value(t,e,store.Error.None)
        files[k]={path=f.path,kind=.File,address=address,size=u64(len(f.text)),id={0=f.id}}
    }
    root,e:=tree_build(s,sorted_files(files))
    testing.expect_value(t,e,Error.None)
    return root
}

// The files of a tree, each path#id=text, the id "?" when no test gave it. A
// conflict is path#id!ours|base|theirs, each path:text with no path where the
// conflict is, or - for none.
@(private="file")
tree_said :: proc(t:^testing.T,s:^store.Store,root:store.Hash) -> string {
    out:=strings.builder_make(context.temp_allocator)
    text_of :: proc(s:^store.Store,address:store.Hash) -> string {
        bytes,_:=file_bytes(s,address,context.temp_allocator)
        text,_:=strings.replace_all(string(bytes),"\n","",context.temp_allocator)
        return text
    }
    files:=make([dynamic]File,context.temp_allocator)
    testing.expect_value(t,tree_files(s,root,&files,context.temp_allocator),Error.None)
    ids:=make(map[File_Id]struct{},context.temp_allocator)
    for f in sorted_files(files[:]) {
        testing.expectf(t,f.id!={} && f.id not_in ids,"%s has an id of its own",f.path)
        ids[f.id]={}
        id:="?"
        if f.id==(File_Id{0=f.id[0]}) {id=fmt.tprint(f.id[0])}
        if strings.builder_len(out)>0 {strings.write_byte(&out,' ')}
        fmt.sbprintf(&out,"%s#%s",f.path,id)
        if f.kind!=.Conflict {
            fmt.sbprintf(&out,"=%s",text_of(s,f.address))
            continue
        }
        terms:=terms_make(Term,context.temp_allocator)
        testing.expect_value(t,conflict_get(s,f.address,&terms),Error.None)
        for k in 0..<len(terms.adds)+len(terms.removes) {
            term:=k%2==0?terms.adds[k/2]:terms.removes[k/2]
            strings.write_byte(&out,k==0?'!':'|')
            if term.address=={} {
                strings.write_byte(&out,'-')
            } else {
                fmt.sbprintf(&out,"%s:%s",term.path,text_of(s,term.address))
            }
        }
    }
    return strings.to_string(out)
}

// A merge follows a file by its id: what one side did to it goes where the
// other renamed it. Two that renamed it apart, or one that renamed it and one
// that deleted it, conflict at one path, with every version and where it was;
// nothing is there twice and no edit is lost.
@(test)
a_merge_follows_a_renamed_file :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-renames");if !ok {return}
    defer store.close(&f.s)
    B,FIRST,LAST,BOTH :: "1\n2\n3\n4\n5\n","one\n2\n3\n4\n5\n","1\n2\n3\n4\nfive\n","one\n2\n3\n4\nfive\n"
    OTHER :: "uno\n2\n3\n4\n5\n"
    BIN,BIN_X,BIN_Y :: "\x00b","\x00x","\x00y"
    Case :: struct {name:string,base,ours,theirs:[]Said_File,says:string}
    cases:=[?]Case{
        {"renamed, edited",{{"a",B,1}},{{"b",B,1}},{{"a",LAST,1}},"b#1=1234five"},
        {"renamed and edited, edited",{{"a",B,1}},{{"b",FIRST,1}},{{"a",LAST,1}},"b#1=one234five"},
        {"renamed and edited, edited there too",{{"a",B,1}},{{"b",FIRST,1}},{{"a",OTHER,1}},"b#1!:one2345|:12345|:uno2345"},
        {"renamed alike, both edited",{{"a",B,1}},{{"b",FIRST,1}},{{"b",LAST,1}},"b#1=one234five"},
        {"renamed alone",{{"a",B,1},{"z",B,2}},{{"b",B,1},{"z",B,2}},{{"a",B,1},{"z",LAST,2}},"b#1=12345 z#2=1234five"},
        {"moved into a folder, edited",{{"a",B,1}},{{"new/sub/a",B,1}},{{"a",LAST,1}},"new/sub/a#1=1234five"},
        {"under a folder of its name, edited",{{"a",B,1}},{{"a/x",B,1}},{{"a",LAST,1}},"a/x#1=1234five"},
        {"renamed in case alone, edited",{{"a",B,1}},{{"A",B,1}},{{"a",LAST,1}},"A#1=1234five"},
        {"two renamed crosswise, both edited",{{"a",B,1},{"b",BIN,2}},{{"a",BIN,2},{"b",B,1}},{{"a",LAST,1},{"b",BIN_X,2}},"a#2=\x00x b#1=1234five"},
        {"a binary renamed, edited",{{"a",BIN,1}},{{"b",BIN,1}},{{"a",BIN_X,1}},"b#1=\x00x"},
        {"a binary renamed and edited, edited",{{"a",BIN,1}},{{"b",BIN_X,1}},{{"a",BIN_Y,1}},"b#1!:\x00x|:\x00b|:\x00y"},
        {"renamed apart",{{"a",B,1}},{{"b",B,1}},{{"c",B,1}},"b#1!:12345|a:12345|c:12345"},
        {"renamed apart, both edited",{{"a",B,1}},{{"b",FIRST,1}},{{"c",LAST,1}},"b#1!:one2345|a:12345|c:1234five"},
        {"renamed, deleted",{{"a",B,1}},{{"b",FIRST,1}},{{"z",B,2}},"b#1!:one2345|a:12345|- z#2=12345"},
        {"deleted, renamed",{{"a",B,1}},{},{{"b",B,1}},"b#1!-|a:12345|:12345"},
        {"edited, deleted",{{"a",B,1},{"z",B,2}},{{"a",FIRST,1},{"z",B,2}},{{"z",B,2}},"a#1!:one2345|:12345|- z#2=12345"},
        {"renamed onto a path the other took",{{"a",B,1}},{{"b",FIRST,1}},{{"a",LAST,1},{"b",BIN,2}},"a#1!-|:12345|:1234five b#?!:one2345|-|:\x00b"},
        {"renamed onto a folder the other made",{{"a",B,1}},{{"b",FIRST,1}},{{"a",LAST,1},{"b/x",BIN,2}},""},
        {"one new file at two paths",{{"z",B,2}},{{"n",B,3},{"z",B,2}},{{"m",B,3},{"z",B,2}},"m#3=12345 n#?=12345 z#2=12345"},
    }
    for c in cases {
        m:=Merger{s=&f.s}
        base_tree,ours,theirs:=said_tree(t,&f.s,c.base),said_tree(t,&f.s,c.ours),said_tree(t,&f.s,c.theirs)
        merged,e:=tree_merge3(&m,base_tree,ours,theirs)
        if !testing.expectf(t,e==.None,"%s: %v",c.name,e) {continue}
        says:=tree_said(t,&f.s,merged)
        again,_:=tree_merge3(&m,base_tree,ours,theirs)
        testing.expectf(t,again==merged,"%s: the same merge gives the same tree",c.name)
        if c.says=="" {
            // Whatever paths it takes, no version of a side goes.
            testing.expectf(t,strings.contains(says,"one2345") && strings.contains(says,"1234five"),"%s: an edit is lost: %q",c.name,says)
            continue
        }
        testing.expectf(t,says==c.says,"%s: %q, not %q",c.name,says,c.says)
        if !strings.contains(c.says,"!") {
            swapped,_:=tree_merge3(&m,base_tree,theirs,ours)
            testing.expectf(t,tree_said(t,&f.s,swapped)==c.says,"%s, the other way: %q",c.name,tree_said(t,&f.s,swapped))
            continue
        }
        // What one side did, taken out of the conflict again, leaves the other.
        back,be:=tree_rebase(&m,merged,theirs,base_tree)
        testing.expect_value(t,be,Error.None)
        if strings.contains(c.name,"apart") {
            testing.expectf(t,back==ours,"%s, one side taken out: %q",c.name,tree_said(t,&f.s,back))
        }
    }

    // Two files of one id, which no Kai writes: both stay.
    twice,te:=folder_put(&f.s,{
        {name="a",kind=.File,address=store.address_of_bytes(transmute([]u8)string("a")),size=1,files=1,id={0=1}},
        {name="b",kind=.File,address=store.address_of_bytes(transmute([]u8)string("b")),size=1,files=1,id={0=1}},
    })
    testing.expect_value(t,te,Error.None)
    store.put(&f.s,transmute([]u8)string("a"))
    store.put(&f.s,transmute([]u8)string("b"))
    m:=Merger{s=&f.s}
    merged,me:=tree_merge3(&m,twice.address,said_tree(t,&f.s,{{"b","b",2},{"c","a",1}}),said_tree(t,&f.s,{{"a","A",1},{"b","b",2}}))
    testing.expect_value(t,me,Error.None)
    says:=tree_said(t,&f.s,merged)
    testing.expectf(t,strings.contains(says,"b#") && strings.contains(says,"c#") && strings.contains(says,"A"),"a tree with an id twice: %q",says)
}

// A snapshot gives a file an id of its own the first time and keeps it as the
// file is edited, and as it is renamed when it still holds half of what it
// held; one that holds something else is another file, and one put back where
// its commit began is the one it was.
@(test)
a_snapshot_follows_a_renamed_file :: proc(t:^testing.T) {
    lines :: proc(first,last:int,word:="line") -> string {
        b:=strings.builder_make(context.temp_allocator)
        for i in first..<last {fmt.sbprintf(&b,"%s %d of a file\n",word,i)}
        return strings.to_string(b)
    }
    noise :: proc(seed:u64,size:int) -> string {
        bytes:=make([]u8,size,context.temp_allocator)
        r:=rand.create(seed)
        for &b in bytes {b=u8(rand.uint32(rand.default_random_generator(&r)))}
        bytes[0]=0
        return string(bytes)
    }
    joined :: proc(parts:..string) -> string {return strings.concatenate(parts,context.temp_allocator)}
    TEXT:=lines(0,100)
    // One of eight chunks and more: an edit in the middle leaves the rest.
    LARGE:=noise(1,2<<20)
    edited:=joined(LARGE[:1<<20],"edited here",LARGE[1<<20:])
    Case :: struct {name:string,before,after:[]Said_File} // id: which file it is, by the ids of before; 9: another one
    cases:=[?]Case{
        {"edited",{{"a.txt",TEXT,1}},{{"a.txt","something else",1}}},
        {"renamed",{{"a.txt",TEXT,1},{"b.txt","b",2}},{{"b.txt","b",2},{"sub/c.txt",TEXT,1}}},
        {"renamed with an edit",{{"a.txt",TEXT,1}},{{"c.txt",joined(lines(0,70),lines(70,100,"other")),1}}},
        {"half of it and less",{{"a.txt",TEXT,1}},{{"c.txt",joined(lines(0,30),lines(30,100,"other")),9}}},
        {"a short text of another",{{"a.txt","alpha",1}},{{"c.txt","omega",9}}},
        {"a large binary with an edit",{{"a.bin",LARGE,1}},{{"c.bin",edited,1}}},
        {"a large binary of another",{{"a.bin",LARGE,1}},{{"c.bin",noise(2,2<<20),9}}},
        {"two of the same bytes keep their names",{{"x/a.txt",TEXT,1},{"x/b.txt",TEXT,2}},{{"y/a.txt",TEXT,1},{"y/b.txt",TEXT,2}}},
        {"the nearest of two",{{"a.txt",joined(lines(0,60),lines(0,40,"far")),1},{"b.txt",TEXT,2}},{{"c.txt",joined(lines(0,90),lines(0,10,"near")),2}}},
        {"empty files say nothing",{{"a.txt","",1}},{{"c.txt","",9}}},
        {"another at the path it left",{{"a.txt",TEXT,1}},{{"a.txt","alpha",1},{"c.txt",TEXT,9}}},
        {"one more",{{"a.txt",TEXT,1}},{{"a.txt",TEXT,1},{"c.txt",TEXT,9}}},
    }
    ids_of :: proc(t:^testing.T,w:^Workspace) -> map[string]File_Id {
        report,e:=workspace_snapshot(w)
        testing.expect_value(t,e,Error.None)
        files:=make([dynamic]File,context.temp_allocator)
        testing.expect_value(t,tree_files(w.repo.s,tree_of(t,w.repo.s,report.revision),&files,context.temp_allocator),Error.None)
        ids:=make(map[string]File_Id,context.temp_allocator)
        for f in files {ids[f.path]=f.id}
        return ids
    }
    put :: proc(t:^testing.T,root:string,from,to:[]Said_File,age:time.Duration) {
        for f in from {os.remove(path_join(root,f.path))}
        for f in to {write(t,root,f.path,f.text,age)}
    }
    for c,k in cases {
        f,ok:=fixture(t,fmt.tprintf("kai-identify-%d",k));if !ok {return}
        defer store.close(&f.s)
        root:=folder_of(&f,"work")
        put(t,root,nil,c.before,time.Hour)
        w:Workspace
        if !testing.expect_value(t,workspace_create(&w,root,&f.s,identity_make()),Error.None) {return}
        defer workspace_close(&w)
        before:=ids_of(t,&w)
        working,_:=workspace_new(&w,{repo_working(&w.repo)})
        start:=tree_of(t,&f.s,working)
        put(t,root,c.before,c.after,50*time.Minute)
        after:=ids_of(t,&w)
        testing.expect_value(t,len(after),len(c.after))
        for x in c.after {
            known:=false
            for y in c.before {
                testing.expectf(t,before[y.path]!={},"%s: %s has an id",c.name,y.path)
                if before[y.path]!=after[x.path] {continue}
                known=true
                testing.expectf(t,x.id==y.id,"%s: %s is taken for %s",c.name,x.path,y.path)
            }
            testing.expectf(t,after[x.path]!={} && known==(x.id!=9),"%s: %s is known: %v",c.name,x.path,known)
        }
        put(t,root,c.after,c.before,40*time.Minute)
        ids_of(t,&w)
        testing.expectf(t,tree_of(t,&f.s,repo_working(&w.repo))==start,"%s: taken back, the commit holds nothing",c.name)
    }
}

// The same through the folder: a merge of two commits writes the edit of one
// at the path the other gave the file, and a file renamed apart is on disk
// once, in conflict until it is saved.
@(test)
a_rename_and_an_edit_meet_in_the_folder :: proc(t:^testing.T) {
    TEXT :: "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\n"
    EDIT :: "one\ntwo\nthree\nfour\nfive\nsix\nseven\nEIGHT\n"
    for apart in ([2]bool{false,true}) {
        f,ok:=fixture(t,fmt.tprintf("kai-rename-folder-%v",apart));if !ok {return}
        defer store.close(&f.s)
        root:=folder_of(&f,"work")
        write(t,root,"a.txt",TEXT)
        w:Workspace
        if !testing.expect_value(t,workspace_create(&w,root,&f.s,identity_make()),Error.None) {return}
        defer workspace_close(&w)
        origin:=repo_working(&w.repo)
        sides:[2]Revision
        for path,k in ([2]string{"b.txt",apart?"c.txt":"a.txt"}) {
            workspace_new(&w,{origin})
            os.remove(path_join(root,"a.txt"))
            write(t,root,path,k==0?TEXT:EDIT,50*time.Minute)
            _,e:=workspace_snapshot(&w)
            testing.expect_value(t,e,Error.None)
            sides[k]=repo_working(&w.repo)
        }
        _,e:=workspace_new(&w,sides[:])
        testing.expect_value(t,e,Error.None)
        testing.expect_value(t,read(root,"b.txt"),EDIT)
        testing.expect(t,!os.exists(path_join(root,"a.txt")) && !os.exists(path_join(root,"c.txt")),"the file is there once")
        status,se:=workspace_status(&w,context.temp_allocator)
        testing.expect_value(t,se,Error.None)
        testing.expect_value(t,status.conflicts,u32(apart))
        write(t,root,"b.txt",TEXT,40*time.Minute)
        status,_=workspace_status(&w,context.temp_allocator)
        testing.expect_value(t,status.conflicts,0)
        testing.expect_value(t,tree_paths(t,&w),"b.txt")
    }
}

// A conflict saved with its markers stays one whatever its size, and each line
// of it stays on the side it was in, also one that looks like the separator.
@(test)
what_a_marked_file_says_of_each_side :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-marks");if !ok {return}
    defer store.close(&f.s)
    TITLE_A,TITLE_B,TITLE_C :: "Title\n=======\nx\n","Titre\n=======\nx\n","Titulo\n========\nx\n"
    // edited: the saved file, from what a checkout writes with the text find replaced; limit: Merger.bytes_max;
    // ours, theirs: what the conflict left holds, "" twice: none is left, and * for ours: the saved file.
    Case :: struct {name,base,ours,theirs,find,replace:string,limit:int,left_ours,left_theirs:string}
    cases:=[?]Case{
        {"as written","1\n","one\n","uno\n","","",0,"one\n","uno\n"},
        {"resolved","1\n","one\n","uno\n","*","both\n",0,"",""},
        {"past the limit, marked","1\n","one\n","uno\n",">>>>>>> theirs\n",">>>>>>> theirs\nand a line more than the limit takes\n",64,"*","uno\n"},
        {"past the limit, resolved","1\n","one\n","uno\n","*","both, in a text longer than the limit takes for it, by some bytes\n",64,"",""},
        {"underlined in ours","1\n","one\n","uno\n","one\n","One\n=======\nmore\n",0,"One\n=======\nmore\n","uno\n"},
        {"underlined in theirs","1\n","one\n","uno\n","uno\n","Uno\n=======\nmas\n",0,"one\n","Uno\n=======\nmas\n"},
        {"titles underlined on every side","1\n",TITLE_B,TITLE_C,"Titulo","Titulo nuevo",0,TITLE_B,"Titulo nuevo\n========\nx\n"},
        {"titles over a base with one",TITLE_A,TITLE_B,"Titulo\n=======\ny\n","Titre\n","Titre neuf\n",0,"Titre neuf\n=======\ny\n","Titulo\n=======\ny\n"},
        {"no base marker, underlined in theirs","1\n","one\n","uno\n","||||||| base\n1\n=======\nuno\n","=======\nUno\n=======\n",0,"one\n","Uno\n=======\n"},
        {"the separator gone","1\n","one\n","uno\n","=======\n","",0,"*","uno\n"},
        {"the end gone","1\n","one\n","uno\n",">>>>>>> theirs\n","",0,"*","uno\n"},
    }
    for c in cases {
        m:=Merger{s=&f.s,bytes_max=c.limit}
        terms:=terms_make(Term,context.temp_allocator)
        put :: proc(s:^store.Store,text:string) -> Term {
            address,_:=store.put(s,transmute([]u8)text)
            return {address=address,size=u64(len(text)),kind=.File}
        }
        append(&terms.adds,put(&f.s,c.ours),put(&f.s,c.theirs))
        append(&terms.removes,put(&f.s,c.base))
        entry,_:=conflict_put(&f.s,&terms)
        out:=make([dynamic]u8,context.temp_allocator)
        _,_,e:=conflict_materialize(&m,entry.address,"f.txt",&out)
        testing.expect_value(t,e,Error.None)
        edited:=c.replace
        if c.find!="*" {
            testing.expectf(t,c.find=="" || strings.contains(string(out[:]),c.find),"%s: %s",c.name,string(out[:]))
            edited,_=strings.replace(string(out[:]),c.find,c.replace,c.find==""?0:1,context.temp_allocator)
        }
        saved:=put(&f.s,edited)
        left,le:=conflict_edited(&m,entry.address,saved.address,saved.size)
        testing.expect_value(t,le,Error.None)
        if c.left_theirs=="" {
            testing.expectf(t,left=={},"%s: a conflict is left",c.name)
            continue
        }
        if !testing.expectf(t,left!={},"%s: taken for resolved",c.name) {continue}
        testing.expect_value(t,conflict_get(&f.s,left,&terms),Error.None)
        ours,_:=file_bytes(&f.s,terms.adds[0].address,context.temp_allocator)
        theirs,_:=file_bytes(&f.s,terms.adds[1].address,context.temp_allocator)
        testing.expectf(t,string(ours)==(c.left_ours=="*"?edited:c.left_ours),"%s: ours is %q",c.name,string(ours))
        testing.expectf(t,string(theirs)==c.left_theirs,"%s: theirs is %q",c.name,string(theirs))
    }

    // Markers are told wherever the runs a large file is read in cut them.
    for cut in 0..<len(MARK_THEIRS)+3 {
        text:=strings.concatenate({strings.repeat("x",READ_BYTES-1-cut,context.temp_allocator),"\n",MARK_THEIRS,"\r\n",MARK_THEIRS,"x\n",MARK_OURS},context.temp_allocator)
        address,_:=store.put(&f.s,transmute([]u8)text)
        count,e:=file_marks(&f.s,address)
        testing.expectf(t,e==.None && count==2,"cut %d bytes into a marker: %d (%v)",cut,count,e)
    }
}

// A checkout on a volume with no rename to a free name (exFAT) writes every
// file all the same, and one whose renames fail leaves each file it took
// under some name, never recorded as removed, for the next snapshot to give back.
@(test)
a_volume_without_exclusive_renames_loses_no_file :: proc(t:^testing.T) {
    for fault in ([]Rename_Result{.Unsupported,.Taken,.Failed}) {
        f,ok:=fixture(t,fmt.tprintf("kai-rename-%v",fault));if !ok {return}
        defer store.close(&f.s)
        root:=folder_of(&f,"work")
        write(t,root,"a.txt","a1")
        write(t,root,"sub/b.txt","b1")
        w:Workspace
        if !testing.expect_value(t,workspace_create(&w,root,&f.s,identity_make()),Error.None) {return}
        defer workspace_close(&w)
        one:=repo_working(&w.repo)
        workspace_new(&w,{one})
        write(t,root,"a.txt","a2",50*time.Minute)
        write(t,root,"sub/b.txt","b2",50*time.Minute)
        write(t,root,"new/c.txt","c2",50*time.Minute)
        report,_:=workspace_snapshot(&w)
        two:=report.revision

        w.rename_fault=fault
        e:=workspace_switch(&w,one)
        testing.expectf(t,(e==.None)==(fault==.Unsupported),"%v: %v",fault,e)
        if fault!=.Unsupported {
            // What a.txt held is still in the folder, and no snapshot takes it for removed.
            holds:=read(root,"a.txt")=="a2"
            listed,_:=base.folder_list(root,context.temp_allocator)
            for entry in listed {holds||=strings.has_prefix(entry.name,"a.txt.") && read(root,entry.name)=="a2"}
            testing.expectf(t,holds,"%v: what a.txt held is gone",fault)
            _,se:=workspace_snapshot(&w)
            testing.expectf(t,se!=.None,"%v: a folder that lacks a file is recorded",fault)
            w.rename_fault={}
            _,se=workspace_snapshot(&w)
            testing.expect_value(t,se,Error.None)
        }
        testing.expectf(t,read(root,"a.txt")=="a1" && read(root,"sub/b.txt")=="b1" && !os.exists(path_join(root,"new/c.txt")),"%v: the files are the commit's: %s %s",fault,read(root,"a.txt"),read(root,"sub/b.txt"))
        w.rename_fault=fault==.Unsupported?fault:{}
        testing.expect_value(t,workspace_switch(&w,two),Error.None)
        testing.expect_value(t,read(root,"new/c.txt"),"c2")

        // Saved as the switch takes it: it stays.
        w.meanwhile=proc(w:^Workspace,path:string,taken:bool) {
            if !taken && strings.has_suffix(path,"/a.txt") {
                _=os.write_entire_file(path,transmute([]u8)string("mine"))
                w.meanwhile={}
            }
        }
        w.repo.fits=nil
        _=checkout(&w,tree_of(t,&f.s,one))
        testing.expectf(t,read(root,"a.txt")=="mine","%v: a file saved meanwhile is %s",fault,read(root,"a.txt"))
    }
}

// What a cut switch left is told from what a person put: a file at a path the
// folder leaves absent is theirs, whatever it holds. One cut while it
// was coming to disk leaves nothing at its path, and no litter once it is tried again.
@(test)
a_file_put_at_an_absent_path_stays :: proc(t:^testing.T) {
    for text in ([]string{"","large","larger than it was"}) {
        f,ok:=fixture(t,fmt.tprintf("kai-absent-%d",len(text)));if !ok {return}
        defer store.close(&f.s)
        root:=folder_of(&f,"work")
        write(t,root,"a.txt","a1")
        write(t,root,"art/large.bin","large bytes")
        w:Workspace
        if !testing.expect_value(t,workspace_create(&w,root,&f.s,identity_make()),Error.None) {return}
        defer workspace_close(&w)
        one:=repo_working(&w.repo)
        workspace_new(&w,{one})
        write(t,root,"a.txt","a2",50*time.Minute)
        write(t,root,"b.txt","b2",50*time.Minute)
        workspace_snapshot(&w)
        testing.expect_value(t,workspace_only(&w,{"a.txt","b.txt"}),Error.None)
        dropped,de:=workspace_drop_unused(&w)
        testing.expect(t,de==.None && dropped==1 && !os.exists(path_join(root,"art/large.bin")),"the large file is absent")

        testing.expect_value(t,workspace_only(&w,nil),Error.None)
        w.rename_fault=.Failed
        _,he:=workspace_hydrate(&w,nil)
        w.rename_fault={}
        testing.expect_value(t,he,Error.Io)
        testing.expect(t,!os.exists(path_join(root,"art/large.bin")),"one that did not come whole is not there")
        write(t,root,"art/large.bin.0123456789abcdef"+TEMP_SUFFIX,"lar")

        write(t,root,"art/large.bin",text,30*time.Minute)
        report,e:=workspace_snapshot(&w)
        testing.expect_value(t,e,Error.None)
        testing.expectf(t,read(root,"art/large.bin")==text,"%q put there is %q",text,read(root,"art/large.bin"))
        testing.expect(t,!os.exists(path_join(root,"art/large.bin.0123456789abcdef"+TEMP_SUFFIX)),"what was half written goes")
        entry,_:=tree_entry(&f.s,tree_of(t,&f.s,report.revision),"art/large.bin")
        testing.expect(t,entry.address!={} && entry.size==u64(len(text)),"and is recorded as an edit")
    }
}

// The folders a checkout flushes are those whose names it changed and the ones
// they are in, each once.
@(test)
a_checkout_flushes_the_folders_it_changed :: proc(t:^testing.T) {
    folders,e:=folders_changed({{path="a.txt"},{path="x/y/b.txt"},{path="x/y/c.txt"},{path="x/d.txt"},{path="gone/e.txt"}})
    testing.expect_value(t,e,Error.None)
    testing.expect_value(t,strings.join(folders,",",context.temp_allocator),",gone,x,x/y")
    root:=base.test_folder(t,"kai-flush")
    if root=="" {return}
    testing.expect(t,os.make_directory_all(path_join(root,"x/y"))==nil)
    testing.expect(t,files_sync(root,folders),"a folder removed since is no failure")
    testing.expect(t,!files_sync(path_join(root,"none"),nil) || ODIN_OS==.Windows,"a root that is not there is")
}

// Main taking in the commits of a branch removes it unless it is protected,
// which a merge of views, an undo and the store keep.
@(test)
a_protected_branch_outlives_what_main_takes_in :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-protected");if !ok {return}
    defer store.close(&f.s)
    root:=folder_of(&f,"game")
    write(t,root,"a.txt","0\n")
    identity:=identity_make()
    w:Workspace
    if !testing.expect_value(t,workspace_create(&w,root,&f.s,identity),Error.None) {return}
    defer workspace_close(&w)
    r:=&w.repo
    work :: proc(t:^testing.T,w:^Workspace,name:string) -> Revision {
        write(t,w.root,strings.concatenate({name,".txt"},context.temp_allocator),name,0)
        _,e:=workspace_snapshot(w)
        testing.expect_value(t,e,Error.None)
        _,e=workspace_new(w,{repo_working(&w.repo)},closing=name)
        testing.expect_value(t,e,Error.None)
        return commit_parent(t,w.repo.s,repo_working(&w.repo))
    }
    one:=work(t,&w,"one")
    testing.expect_value(t,branch_new(r,"feature"),Error.None)
    work(t,&w,"two")
    testing.expect_value(t,branch_new(r,"stable"),Error.None)
    three:=work(t,&w,"three")
    testing.expect_value(t,branch_protect(r,"none",true),Error.Invalid_Argument)
    testing.expect(t,!view_branch_protected(&r.view,"stable") && !view_branch_protected(&r.view,"none"))
    testing.expect_value(t,branch_protect(r,"stable",true),Error.None)
    op:=r.op
    testing.expect(t,branch_protect(r,"stable",true)==.None && r.op==op,"what it is already writes no operation")
    testing.expect_value(t,op_undo(r,op),Error.None)
    testing.expect(t,!view_branch_protected(&r.view,"stable"),"undone")
    testing.expect_value(t,op_undo(r,r.op),Error.None)
    testing.expect(t,view_branch_protected(&r.view,"stable"),"and again")

    _,e:=workspace_new(&w,{one},onto=BRANCH_DEFAULT)
    testing.expect_value(t,e,Error.None)
    _,e=workspace_new(&w,{three},onto=BRANCH_DEFAULT)
    testing.expect_value(t,e,Error.None)
    work(t,&w,"four")
    testing.expect(t,view_branch(&r.view,"feature")==nil,"main took feature in")
    testing.expect(t,view_branch_protected(&r.view,"stable"),"stable stays")
    for x in r.taken {testing.expect(t,x.name!="stable","and is not said to have gone")}
    workspace_close(&w)
    testing.expect_value(t,workspace_open(&w,root,&f.s,identity),Error.None)
    testing.expect(t,view_branch_protected(&r.view,"stable"),"read again")
    testing.expect_value(t,branch_protect(r,"stable",false),Error.None)
    testing.expect(t,!view_branch_protected(&r.view,"stable") && branch_remove(r,"stable")==.None)

    // base, ours, theirs: 0 the branch is not there, 1 it is, 2 it is protected; merged: the same.
    for c in ([][4]int{{1,2,1,2},{1,1,2,2},{2,1,2,1},{2,2,1,1},{0,2,0,2},{0,0,2,2},{2,2,2,2},{0,1,2,2}}) {
        views:[4]View
        for &v,k in views {
            view_init(&v,context.temp_allocator)
            if k<3 && c[k]>0 {branch_add(&v,"x",{one},nil,c[k]==2)}
        }
        testing.expect_value(t,view_merge(&views[0],&views[1],&views[2],&views[3]),Error.None)
        got:=view_branch(&views[3],"x")==nil?0:view_branch_protected(&views[3],"x")?2:1
        testing.expectf(t,got==c[3],"%v merges to %d",c,got)
    }
}

// A commit made on no branch is a line of its own once the workspace goes
// elsewhere, so what backs lines up takes it.
@(test)
a_commit_on_no_branch_is_a_line :: proc(t:^testing.T) {
    f,ok:=fixture(t,"kai-lines");if !ok {return}
    defer store.close(&f.s)
    root:=folder_of(&f,"game")
    write(t,root,"a.txt","0\n")
    w:Workspace
    if !testing.expect_value(t,workspace_create(&w,root,&f.s,identity_make()),Error.None) {return}
    defer workspace_close(&w)
    _,e:=workspace_new(&w,{repo_working(&w.repo)},closing="one")
    testing.expect_value(t,e,Error.None)
    one:=commit_parent(t,&f.s,repo_working(&w.repo))
    _,e=workspace_new(&w,{one},onto="")
    testing.expect_value(t,e,Error.None)
    write(t,root,"a.txt","loose\n",0)
    _,e=workspace_snapshot(&w)
    testing.expect_value(t,e,Error.None)
    _,e=workspace_new(&w,{repo_working(&w.repo)},closing="loose")
    testing.expect_value(t,e,Error.None)
    loose:=commit_parent(t,&f.s,repo_working(&w.repo))
    _,e=workspace_new(&w,{one},onto=BRANCH_DEFAULT)
    testing.expect_value(t,e,Error.None)
    _,lines,on:=workspace_lines(&f.s,root)
    testing.expectf(t,on && len(lines)==2 && lines[0]==one && lines[1]==loose,"%d lines, the one stood on first",len(lines))
    testing.expect_value(t,branch_put(&w.repo,"named",loose),Error.None)
    _,lines,_=workspace_lines(&f.s,root)
    testing.expectf(t,len(lines)==2 && lines[1]==loose,"once, on a branch: %d",len(lines))
    // Of a branch removed on purpose nothing waits, whatever is done after, until it is back.
    testing.expect_value(t,branch_remove(&w.repo,"named"),Error.None)
    removed:=w.repo.op
    for _ in 0..<2 {
        _,lines,_=workspace_lines(&f.s,root)
        testing.expectf(t,len(lines)==1,"removed: %d",len(lines))
        testing.expect_value(t,branch_put(&w.repo,"other",one),Error.None)
        if op,ue:=op_undo_target(&w.repo);ue==.None {testing.expect_value(t,op_undo(&w.repo,op),Error.None)}
    }
    testing.expect_value(t,op_undo(&w.repo,removed),Error.None)
    _,lines,_=workspace_lines(&f.s,root)
    testing.expectf(t,len(lines)==2 && lines[1]==loose,"back: %d",len(lines))
}

// A record another version of Kai wrote is here and does not read: what it
// names is not known, so nothing says what a sweep may take.
@(test)
a_record_of_a_later_version_stops_the_sweep :: proc(t:^testing.T) {
    f,opened:=fixture(t,"kai-later-record")
    if !opened {return}
    defer store.close(&f.s)
    later :: proc(t:^testing.T,s:^store.Store,kind:Object_Kind,names:store.Hash) -> store.Hash {
        p,_:=store.put_begin(s)
        bytes:=names
        testing.expect_value(t,store.put_write(&p,bytes[:]),store.Error.None)
        head:=transmute(Meta)object_meta(kind)
        head.version+=1
        meta:=transmute([size_of(Meta)]u8)head
        address,_,e:=store.put_finish(&p,meta[:])
        testing.expect_value(t,e,store.Error.None)
        return address
    }
    identity:=identity_make()
    root,_:=tree_empty(&f.s)
    commit :: proc(t:^testing.T,s:^store.Store,by:^Identity,tree:store.Hash,parents:[]Revision={},attachments:[]Attachment={}) -> Revision {
        c:=Commit{id=random_id(Commit_Id),tree=tree,author=by.key,created=1,written=1,parents=parents,attachments=attachments}
        revision,e:=commit_put(s,&c,by)
        testing.expect_value(t,e,Error.None)
        return revision
    }
    treasure,_:=store.put(&f.s,transmute([]u8)string("only a later record names it"))
    record_of:=[Object_Kind]store.Hash{}
    for kind in Object_Kind {if kind!=.None {record_of[kind]=later(t,&f.s,kind,treasure)}}
    unknown:=later(t,&f.s,max(Object_Kind),treasure)
    testing.expect_value(t,store.commit(&f.s),store.Error.None)
    for c in ([]struct {name,namespace:string,target:store.Hash}{
        {"a commit","kai-test",record_of[.Commit]},
        {"what a server said",SERVER_NAMESPACE,record_of[.Told]},
        {"a note",MACHINE_NAMESPACE,record_of[.Note]},
        {"a kind under a cache",store.CACHE_PREFIX+"test",unknown},
        {"the parent of a commit","kai-test",commit(t,&f.s,&identity,root,parents={record_of[.Commit]})},
        {"the tree of a commit","kai-test",commit(t,&f.s,&identity,record_of[.Folder])},
        {"what a commit attaches","kai-test",commit(t,&f.s,&identity,root,attachments={{7,record_of[.Folder]}})},
        {"the code of a commit","kai-test",commit(t,&f.s,&identity,root,attachments={{ATTACHED_NEXUS_CODE,record_of[.Folder]}})},
    }) {
        testing.expect_value(t,store.ref_set(&f.s,c.namespace,"it",c.target),store.Error.None)
        live:=make([dynamic]store.Hash,context.temp_allocator)
        e:=store_live(&f.s,&live)
        testing.expectf(t,e==.Corrupt,"%s: %v",c.name,e)
        testing.expect_value(t,store.ref_remove(&f.s,c.namespace,"it"),store.Error.None)
    }
    // The log of a repository: the operation a workspace stands on.
    local:=LOCAL_PREFIX+"0102030405060708090a0b0c0d0e0f10"
    testing.expect_value(t,store.ref_set(&f.s,local,"ws-0102",record_of[.Operation]),store.Error.None)
    live:=make([dynamic]store.Hash,context.temp_allocator)
    testing.expect_value(t,store_live(&f.s,&live),Error.Corrupt)
    testing.expect_value(t,store.ref_remove(&f.s,local,"ws-0102"),store.Error.None)
    // With none of them it goes on, and an object that never came stops nothing.
    testing.expect_value(t,store.ref_set(&f.s,"kai-test","it",commit(t,&f.s,&identity,store.Hash{0=9})),store.Error.None)
    testing.expect_value(t,store_live(&f.s,&live),Error.None)
}
