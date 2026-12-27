package client

import "core:fmt"
import vcs "mirai:kai"
import "mirai:kai/remote"

// A partial workspace writes only the files of the paths of its list
// (Workspace_State.only, kai.only_holds): the others stay absent, entries as
// they are, through every snapshot, commit and push, and only the files of
// its paths come from the server. The host's manifest and .kaiignore are
// always written.

// Makes paths the workspace's list, which takes the manifest in: what they
// take in comes from the server and is written; what they leave out
// stays on disk until only_drop. None: every file.
only_set :: proc(p:^Project,t:^remote.Machine,paths:[]string,progress:^remote.Progress=nil,cancel:^bool=nil) -> (written:int,error:vcs.Error) {
    w:=&p.workspace
    vcs.workspace_snapshot(w) or_return
    only_list(p,t,paths) or_return
    if _,linked:=remote.machine_link_of(t,w.repo.id);linked {files_ensure(p,t,vcs.repo_working(&w.repo),progress,cancel) or_return}
    written,error=vcs.workspace_hydrate(w,nil)
    if error!=.None {t.why=vcs.workspace_why(w,error)}
    return
}

// Takes off the disk what the workspace's list leaves out and nobody
// changed: its entries stay, absent.
only_drop :: proc(p:^Project,t:^remote.Machine) -> (dropped:int,error:vcs.Error) {
    w:=&p.workspace
    if len(w.state.only)==0 {
        t.why="the workspace holds every file: "+vcs.PROGRAM+" only <paths> chooses which first"
        return 0,.Invalid_Argument
    }
    dropped,error=vcs.workspace_drop_unused(w)
    if error!=.None {t.why=vcs.workspace_why(w,error)}
    return
}

// Records paths as the workspace's list, with the manifest.
@(private)
only_list :: proc(p:^Project,t:^remote.Machine,paths:[]string) -> vcs.Error {
    list:=make([dynamic]string,0,len(paths)+1,context.temp_allocator)
    for path in paths {
        if !vcs.path_valid(path) {
            t.why=fmt.tprintf("%q is no path of the project: relative, with forward slashes",path)
            return .Invalid_Argument
        }
        append(&list,path)
    }
    if len(list)>0 && p.host.manifest!="" {append(&list,p.host.manifest)}
    if e:=vcs.workspace_only(&p.workspace,list[:]);e!=.None {
        t.why=vcs.workspace_why(&p.workspace,e)
        return e
    }
    return .None
}
