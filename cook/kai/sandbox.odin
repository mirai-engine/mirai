package kai_assets

import "core:fmt"
import "core:os"
import "core:strings"
import "mirai:asset"
import "mirai:project"
import "mirai:store"
import vcs "mirai:kai"

// A sandbox: a project's working copy an agent may change at will, which then
// goes back to what it was, in place: no copy of the project and no folder to
// delete. Entering snapshots the workspace and records the operation it stands
// on in SANDBOX_FILE; a reset gives the workspace that operation's view and
// writes its files (vcs.workspace_reset), so the edits, commits and bookmarks
// of the sandbox are taken back in one operation that an undo brings back.
// Other workspaces of the repository keep their working copies. A commit the
// sandbox shared with the org stays shared: it is this machine's record.
//
// A sibling workspace is another folder of the same repository whose files are
// cloned from the project's where the file system clones (APFS, Btrfs, ReFS):
// a second agent works there apart, and the two meet through changes.

SANDBOX_FILE :: vcs.STATE_FOLDER+"/sandbox" // the hex of the operation the sandbox goes back to

// Whether the workspace at root is in a sandbox.
sandbox_active :: proc(root:string) -> bool {
    _,ok:=sandbox_read(root)
    return ok
}

// Snapshots the workspace at root and records the operation it stands on: a
// sandbox until sandbox_leave. Refused, with why, in a sandbox already and
// while another process (an editor) holds the workspace.
sandbox_enter :: proc(root:string,s:^store.Store,why:^string=nil,types:^asset.Types=nil) -> vcs.Error {
    if sandbox_active(root) {return refuse(why,.Invalid_Argument,"the project is in a sandbox already: mirai kai sandbox reset takes it back to where it began, stop ends it")}
    p:=new(Project,context.temp_allocator)
    if p==nil {return .Out_Of_Memory}
    if e:=workspace_take(p,root,s,why,types);e!=.None {return e}
    defer project_close(p)
    if _,e:=snapshot(&p.workspace);e!=.None {return refuse(why,e,vcs.workspace_why(&p.workspace,e))}
    op:=p.workspace.repo.op
    digits:[64]u8
    text:=strings.concatenate({store.hex(op,&digits),"\n"},context.temp_allocator)
    if os.write_entire_file(project.path(root,SANDBOX_FILE,allocator=context.temp_allocator),transmute([]u8)text)!=nil {
        return refuse(why,.Io,"the sandbox's file could not be written: give this user access to the project's .mirai folder")
    }
    return .None
}

// Takes the workspace at root back to where its sandbox began: every file as
// it was then, with nothing copied. stay keeps the sandbox (a reset), else it
// ends (a stop). changed: the files it wrote, in the temp allocator. Refused,
// with why, outside a sandbox and while another process holds the workspace.
sandbox_leave :: proc(root:string,s:^store.Store,stay:bool,why:^string=nil,types:^asset.Types=nil) -> (changed:[]string,error:vcs.Error) {
    op,ok:=sandbox_read(root)
    if !ok {return nil,refuse(why,.Missing,"the project is in no sandbox: mirai kai sandbox start begins one")}
    p:=new(Project,context.temp_allocator)
    if p==nil {return nil,.Out_Of_Memory}
    workspace_take(p,root,s,why,types) or_return
    defer project_close(p)
    w:=&p.workspace
    if _,e:=snapshot(w);e!=.None {return nil,refuse(why,e,vcs.workspace_why(w,e))}
    before:=w.state.tree
    if e:=vcs.workspace_reset(w,op);e!=.None {
        if e==.Missing {return nil,refuse(why,e,fmt.tprintf("the operation the sandbox began at is gone from the store (a prune reclaimed it): delete %s to end the sandbox, and mirai kai undo walks back by hand",project.path(root,SANDBOX_FILE,allocator=context.temp_allocator)))}
        return nil,refuse(why,e,vcs.workspace_why(w,e))
    }
    checkouts_read(&p.checkouts,root)
    list:=make([dynamic]string,context.temp_allocator)
    files_changed(w,before,&list,context.temp_allocator) or_return
    if !stay {
        if e:=os.remove(project.path(root,SANDBOX_FILE,allocator=context.temp_allocator));e!=nil && e!=.Not_Exist {
            return list[:],refuse(why,.Io,"the sandbox's file could not be removed: give this user access to the project's .mirai folder")
        }
    }
    return list[:],.None
}

@(private="file")
sandbox_read :: proc(root:string) -> (op:store.Hash,ok:bool) {
    bytes,e:=os.read_entire_file(project.path(root,SANDBOX_FILE,allocator=context.temp_allocator),context.temp_allocator)
    if e!=nil {return}
    return store.parse_hex(strings.trim_space(string(bytes)))
}

// Makes root, a folder that is not there or is empty, another workspace of the
// repository of the project at from (vcs.workspace_add), open in p, its files
// cloned from from's where the file system clones. from may be open in an
// editor. The checkouts of the plugins from git are not made there: cook/install
// makes them when the project opens. Refused with why.
project_workspace_add :: proc(p:^Project,root:string,s:^store.Store,from:string,why:^string=nil,types:^asset.Types=nil,allocator:=context.allocator) -> vcs.Error {
    identity:=identity_load(s) or_return
    options:=project_prepare(p,root,types)
    options.sibling=from
    if e:=vcs.workspace_add(&p.workspace,root,s,from,identity,options,allocator);e!=.None {
        project_close(p)
        #partial switch e {
        case .Missing: return refuse(why,e,"that project is no Kai workspace: mirai kai init makes it one")
        case .Other_Store: return refuse(why,e,"that project's repository is in another store: give it with --store")
        case .Invalid_Argument: return refuse(why,e,"that folder is not empty: choose another location, or an empty folder")
        }
        return e
    }
    checkouts_read(&p.checkouts,root)
    return .None
}

// Takes the workspace at root out of its repository (vcs.workspace_forget):
// its edits stay a change of the repository and its files stay in the folder.
// The last workspace of a repository is refused, as is a workspace in a
// sandbox or that another process holds. kept: the change its edits stay in,
// zero when it had none.
project_workspace_remove :: proc(root:string,s:^store.Store,why:^string=nil,types:^asset.Types=nil) -> (kept:vcs.Revision,error:vcs.Error) {
    if sandbox_active(root) {return {},refuse(why,.Invalid_Argument,"the project is in a sandbox: mirai kai sandbox stop ends it first")}
    p:=new(Project,context.temp_allocator)
    if p==nil {return {},.Out_Of_Memory}
    workspace_take(p,root,s,why,types) or_return
    if len(p.workspace.repo.view.workspaces)<2 {
        project_close(p)
        return {},refuse(why,.Invalid_Argument,"it is the only workspace of its repository: there is nothing to remove it from")
    }
    kept,error=vcs.workspace_forget(&p.workspace)
    project_close(p)
    return
}

// Opens the workspace at root, saying why it does not.
@(private="file")
workspace_take :: proc(p:^Project,root:string,s:^store.Store,why:^string,types:^asset.Types) -> vcs.Error {
    e:=project_open(p,root,s,types)
    #partial switch e {
    case .None: return .None
    case .Missing: return refuse(why,e,"that folder is no Kai workspace: mirai kai init makes it one")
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
