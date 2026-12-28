package client

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "kai:std/base"
import "kai:store"
import vcs "kai:kai"
import "kai:kai/remote"

// A sandbox: a project's working copy an agent may change at will, which then
// goes back to what it was, in place: no copy of the project and no folder to
// delete. Entering snapshots the workspace and records the operation it stands
// on in SANDBOX_FILE; leaving gives the workspace that operation's view and
// writes its files (vcs.workspace_reset), so the edits, commits and branches
// of the sandbox are taken back in one operation that an undo brings back.
// Other workspaces of the repository keep their working copies. A commit the
// sandbox shared with the team stays shared: it is this machine's record.
//
// A sibling workspace is another folder of the same repository whose files are
// cloned from the project's where the file system clones (APFS, Btrfs, ReFS):
// a second agent works there apart, and the two meet through commits.

@(private="file") OTHERS_UNREAD :: "a folder in it could not be read, and it may hold another workspace: give this user access to it"
SANDBOX_FILE :: vcs.STATE_FOLDER+"/sandbox" // the hex of the operation the sandbox goes back to

// Whether the workspace at root is in a sandbox.
sandbox_active :: proc(root:string) -> bool {
    _,ok:=sandbox_read(root)
    return ok
}

// What ends a sandbox, as a message says it.
@(private="file")
sandbox_end :: proc(host:Host) -> string {return host.hints.sandbox_end!=""?host.hints.sandbox_end:"the program that made it"}

// Snapshots the workspace at root and records the operation it stands on: a
// sandbox until sandbox_leave. Refused, with why, in a sandbox already and
// while another process (an editor) holds the workspace.
sandbox_enter :: proc(root:string,s:^store.Store,why:^string=nil,host:=Host{}) -> vcs.Error {
    if sandbox_active(root) {return refuse(why,.Invalid_Argument,strings.concatenate({"the project is in a sandbox already: ",sandbox_end(host)," takes it back to where it began"},context.temp_allocator))}
    p:=new(Project,context.temp_allocator)
    if p==nil {return .Out_Of_Memory}
    if e:=workspace_take(p,root,s,why,host);e!=.None {return e}
    defer project_close(p)
    if _,e:=snapshot(&p.workspace);e!=.None {return refuse(why,e,vcs.workspace_why(&p.workspace,e))}
    others:=make([dynamic]string,context.temp_allocator)
    if e:=vcs.others_within(&p.workspace,&others);e!=.None {return refuse(why,e,OTHERS_UNREAD)}
    for path in others {
        held,_:=vcs.tree_entry(s,p.workspace.state.tree,path)
        if held!={} && project_exists(path_join(root,path)) {
            return refuse(why,.Invalid_Argument,fmt.tprintf("the project holds another workspace at %s, whose files a sandbox would take back too: move it out first",path))
        }
    }
    op:=p.workspace.repo.op
    digits:[64]u8
    text:=strings.concatenate({store.hex(op,&digits),"\n"},context.temp_allocator)
    if os.write_entire_file(path_join(root,SANDBOX_FILE),transmute([]u8)text)!=nil {
        return refuse(why,.Io,"the sandbox's file could not be written: give this user access to the "+vcs.STATE_FOLDER+" folder of the project")
    }
    return .None
}

// Takes the workspace at root back to where its sandbox began: every file as
// it was then, with nothing copied. changed: the files it wrote, in the temp
// allocator. Refused, with why, outside a sandbox and while another process
// holds the workspace.
sandbox_leave :: proc(root:string,s:^store.Store,why:^string=nil,host:=Host{}) -> (changed:[]string,error:vcs.Error) {
    op,ok:=sandbox_read(root)
    if !ok {return nil,refuse(why,.Missing,strings.concatenate({"the project is in no sandbox: ",host.hints.sandbox_begin!=""?host.hints.sandbox_begin:"a program that makes them"," begins one"},context.temp_allocator))}
    p:=new(Project,context.temp_allocator)
    if p==nil {return nil,.Out_Of_Memory}
    workspace_take(p,root,s,why,host) or_return
    defer project_close(p)
    w:=&p.workspace
    if _,e:=snapshot(w);e!=.None {return nil,refuse(why,e,vcs.workspace_why(w,e))}
    before:=w.state.tree
    if e:=vcs.workspace_reset(w,op);e!=.None {
        if e==.Missing {return nil,refuse(why,e,fmt.tprintf("the operation the sandbox began at is gone from the store (a prune reclaimed it): delete %s to end the sandbox, and kai undo walks back by hand",path_join(root,SANDBOX_FILE)))}
        return nil,refuse(why,e,vcs.workspace_why(w,e))
    }
    host_refresh(p)
    list:=make([dynamic]string,context.temp_allocator)
    files_changed(w,before,&list,context.temp_allocator) or_return
    if e:=os.remove(path_join(root,SANDBOX_FILE));e!=nil && e!=.Not_Exist {
        return list[:],refuse(why,.Io,"the sandbox's file could not be removed: give this user access to the "+vcs.STATE_FOLDER+" folder of the project")
    }
    return list[:],.None
}

@(private="file")
sandbox_read :: proc(root:string) -> (op:store.Hash,ok:bool) {
    bytes,e:=os.read_entire_file(path_join(root,SANDBOX_FILE),context.temp_allocator)
    if e!=nil {return}
    return store.parse_hex(strings.trim_space(string(bytes)))
}

// Makes root, a folder that is not there or is empty and is in no workspace,
// another workspace of the repository of the project at from
// (vcs.workspace_add), open in p, its files
// cloned from from's where the file system clones. from may be open in an
// editor. The checkouts of the plugins from git are not made there: cook/install
// makes them when the project opens. It is on branch, one of this machine or
// of the team or a new one where the project stands (branch_open; it takes t);
// "" for none. Refused with why; p is open only without an error.
project_workspace_add :: proc(p:^Project,root:string,s:^store.Store,from:string,why:^string=nil,host:=Host{},allocator:=context.allocator,branch:="",t:^remote.Machine=nil) -> vcs.Error {
    if branch!="" {
        if e:=branch_openable(s,from,branch,t);e!=.None {return refuse(why,e,t.why)}
    }
    root:=folder_real(root)
    if above:=workspace_over(root);above!="" {
        return refuse(why,.Invalid_Argument,fmt.tprintf("%s is inside the workspace at %s: choose a folder outside it",root,above))
    }
    identity:=identity_load(s) or_return
    options:=host_open(p,root,host,allocator) or_return
    if e:=vcs.workspace_add(&p.workspace,root,s,from,identity,options,allocator);e!=.None {
        project_close(p)
        #partial switch e {
        case .Missing: return refuse(why,e,"that project is no Kai workspace: kai init makes it one")
        case .Other_Store: return refuse(why,e,"that project's repository is in another store: give it with --store")
        case .Invalid_Argument: return refuse(why,e,"that folder is not empty: choose another location, or an empty folder")
        }
        return e
    }
    host_refresh(p)
    if branch!="" {
        if e:=branch_open(p,t,branch);e!=.None {
            project_close(p)
            return refuse(why,e,fmt.tprintf("%s is a workspace now, on no branch: %s",root,t.why))
        }
    }
    return .None
}

// Takes the workspace at root out of its repository (vcs.workspace_forget):
// its edits stay a commit of the repository, on its branch, and the files a
// commit holds leave the folder, which goes when nothing is left in it. The
// last workspace of a repository is refused, as is a workspace in a sandbox,
// one that another process holds and a folder that holds another workspace or
// checkout. kept: the commit its edits stay in, zero when it had none; left:
// what stays in the folder (folder_left). What the server keeps of it
// stays there.
project_workspace_remove :: proc(root:string,s:^store.Store,why:^string=nil,host:=Host{}) -> (kept:vcs.Revision,left:[]string,error:vcs.Error) {
    if sandbox_active(root) {return {},nil,refuse(why,.Invalid_Argument,strings.concatenate({"the project is in a sandbox: ",sandbox_end(host)," ends it first"},context.temp_allocator))}
    p:=new(Project,context.temp_allocator)
    if p==nil {return {},nil,.Out_Of_Memory}
    workspace_take(p,root,s,why,host) or_return
    others:=make([dynamic]string,context.temp_allocator)
    if error=vcs.others_within(&p.workspace,&others);error!=.None {
        refuse(why,error,OTHERS_UNREAD)
    } else {
        switch {
        case len(p.workspace.repo.view.workspaces)<2: error=refuse(why,.Invalid_Argument,"it is the only workspace of its repository: there is nothing to remove it from")
        case len(others)>0: error=refuse(why,.Invalid_Argument,fmt.tprintf("%s holds another workspace or checkout at %s: move it out first",root,path_join(root,others[0])))
        }
    }
    if error!=.None {
        project_close(p)
        return
    }
    kept,left,error=vcs.workspace_forget(&p.workspace)
    project_close(p)
    if error!=.None {return {},nil,refuse(why,error,fmt.tprintf("closing %s stopped (%s): run it again to end it",root,vcs.error_text(error)))}
    return kept,folder_left(root,left),.None
}

// What a closed workspace left in its folder, which no commit holds: the
// entries of the folder, a folder with a slash, and the paths saved in it
// while it closed, in the temp allocator.
@(private)
folder_left :: proc(root:string,saved:[]string=nil) -> []string {
    listed,_:=base.folder_list(root,context.temp_allocator)
    list:=slice.clone_to_dynamic(saved,context.temp_allocator)
    for entry in listed {
        name:=entry.kind==.Folder?strings.concatenate({entry.name,"/"},context.temp_allocator):entry.name
        if !slice.contains(saved,name) {append(&list,name)}
    }
    slice.sort(list[:])
    return list[:]
}

// Opens the workspace at root, saying why it does not.
@(private="file")
workspace_take :: proc(p:^Project,root:string,s:^store.Store,why:^string,host:Host) -> vcs.Error {
    e:=project_open(p,root,s,host)
    #partial switch e {
    case .None: return .None
    case .Missing: return refuse(why,e,"that folder is no Kai workspace: kai init makes it one")
    case .Locked: return refuse(why,e,"another process (an editor) holds this project: close it first, or act from that editor's session")
    case .Other_Store: return refuse(why,e,"the project's repository is in another store: give it with --store")
    }
    return e
}

@(private="file")
refuse :: proc(why:^string,e:vcs.Error,text:string) -> vcs.Error {
    if why!=nil {why^=fmt.tprint(text)}
    return e
}

cow_workspace_path :: proc(s:^store.Store,root:string,repo:vcs.Repo_Id,branch:string,host:=Host{}) -> string {
    slug :: proc(text:string) -> string {
        b:=strings.builder_make(context.temp_allocator)
        for c in text {
            switch c {
            case 'a'..='z','A'..='Z','0'..='9','-','_': strings.write_rune(&b,c)
            case: strings.write_byte(&b,'-')
            }
        }
        name:=strings.trim(strings.to_string(b),"-")
        return name==""?"workspace":name
    }
    id:=repo
    folder:=fmt.tprintf("workspaces/%s-%s/%s",slug(project_title(root,host)),hex(id[:4]),slug(branch))
    return path_join(os.dir(s.root),folder)
}
