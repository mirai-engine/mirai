package kai

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import "kai:std/base"
import "kai:std/jobs"
import "kai:store"

// A workspace: a folder whose files are the working copy of one commit of a
// repository. What it keeps lives in <root>/.kai: its state (the
// repository, its id, the tree on disk, a switch under way and the conflicts
// it wrote) and a lock one process holds while it works there. The stat index
// says the address of each file by its size, time and inode, so a snapshot
// hashes only files that changed; a file modified within SETTLED_NANOSECONDS
// of being read is marked racy and hashed again, since a change within the
// same tick of its time would not show. A switch writes the files that differ
// through a temporary file and a rename, and its target is recorded first.
//
// The view says what the files are to hold and the state what they came from,
// so a snapshot merges the two with what is on disk: a switch cut midway, or
// one that something on disk stopped, goes on from there and keeps the edits
// made since. What would put a file where a folder holds what no commit does
// is refused before its operation is recorded.

SETTLED_NANOSECONDS :: 2_000_000_000
STATE_FOLDER :: ".kai"
// What Kai keeps in STATE_FOLDER, CLOSING last: it goes once nothing else is left.
STATE_FILES :: [?]string{"workspace","sandbox","lock",CLOSING}
CLOSING :: "closing" // the repository, the workspace and its branch, while workspace_forget works
STATE_VERSION :: 2 // of the state file of a workspace, which is no object of the store

Stat_Row :: struct #packed {
    size:u64,
    mtime_ns:i64,
    inode:u64,
    address:store.Hash,
    path_at:u32,
    path_len:u16,
    flags:u16, // STAT_EXECUTABLE, STAT_RACY, STAT_ABSENT
}

STAT_EXECUTABLE :: u16(1)
STAT_RACY :: u16(2)
// The entry is not on disk: a snapshot keeps it as the row says and a
// checkout writes nothing there (a file a partial workspace leaves out).
STAT_ABSENT :: u16(4)
@(private) STAT_FLAGS :: STAT_EXECUTABLE|STAT_RACY|STAT_ABSENT

Stat_Head :: struct #packed {
    magic:u32,
    reserved:u16,
    rows:u32,
    pool:u32,
} // + [rows]Stat_Row sorted by path, pool

// The index in memory: rows sorted by path, their paths in pool.
Stat_Index :: struct {
    rows:[dynamic]Stat_Row,
    pool:[dynamic]u8,
}

stat_path :: proc(index:^Stat_Index,row:Stat_Row) -> string {
    return string(index.pool[row.path_at:][:row.path_len])
}

// Append a valid path in ascending order to a temporary index.
stat_append :: proc(index:^Stat_Index,path:string,entry:Stat_Row) -> bool {
    if !path_valid(path) || u64(len(index.pool))+u64(len(path))>u64(max(u32)) {return false}
    row:=entry
    row.path_at,row.path_len=u32(len(index.pool)),u16(len(path))
    if _,e:=append(&index.pool,path);e!=nil {return false}
    _,e:=append(&index.rows,row)
    return e==nil
}

stat_encode :: proc(index:^Stat_Index,allocator:=context.allocator) -> (bytes:[]u8,error:Error) {
    if len(index.rows)>FILES_MAX {return nil,.Too_Large}
    w:=writer_make(allocator)
    write_value(&w,Stat_Head{magic=KAI_MAGIC,rows=u32(len(index.rows)),pool=u32(len(index.pool))})
    for row in index.rows {write_value(&w,row)}
    write_bytes(&w,index.pool[:])
    if w.failed {return nil,.Out_Of_Memory}
    return w.data[:],.None
}

// The index of bytes into index, checked: paths valid, sorted, inside the pool.
stat_decode :: proc(bytes:[]u8,index:^Stat_Index) -> Error {
    clear(&index.rows)
    clear(&index.pool)
    r:=Reader{data=bytes}
    head:=read_value(&r,Stat_Head)
    if r.short || head.magic!=KAI_MAGIC || head.reserved!=0 || head.rows>FILES_MAX {return .Corrupt}
    if u64(len(bytes))!=u64(size_of(Stat_Head))+u64(head.rows)*size_of(Stat_Row)+u64(head.pool) {return .Corrupt}
    pool:=bytes[len(bytes)-int(head.pool):]
    if _,e:=append(&index.pool,..pool);e!=nil {return .Out_Of_Memory}
    if reserve(&index.rows,int(head.rows))!=nil {return .Out_Of_Memory}
    empty:=empty_address()
    previous:string
    for k in 0..<int(head.rows) {
        row:=read_value(&r,Stat_Row)
        if row.flags&~STAT_FLAGS!=0 || u64(row.path_at)+u64(row.path_len)>u64(len(pool)) || row.size>u64(max(i64)) {return .Corrupt}
        if row.address=={} || (row.size==0 && row.address!=empty) {return .Corrupt}
        path:=string(pool[row.path_at:][:row.path_len])
        if !path_valid(path) || (k>0 && path<=previous) {return .Corrupt}
        previous=path
        if _,e:=append(&index.rows,row);e!=nil {return .Out_Of_Memory}
    }
    return .None
}

@(private)
stat_find :: proc(index:^Stat_Index,path:string,at:^int=nil) -> (row:^Stat_Row,found:bool) {
    lo,hi:=0,len(index.rows)
    for lo<hi {
        mid:=(lo+hi)/2
        p:=stat_path(index,index.rows[mid])
        switch {
        case p<path: lo=mid+1
        case p>path: hi=mid
        case:
            if at!=nil {at^=mid}
            return &index.rows[mid],true
        }
    }
    return nil,false
}

// A file modified within the timestamp resolution window must be read again.
stat_cached :: proc(index:^Stat_Index,path:string,size:u64,mtime_ns:i64,inode:u64,
                    executable:bool,at:^int=nil) -> (address:store.Hash,ok:bool) {
    row,known:=stat_find(index,path,at)
    if !known || row.flags&(STAT_RACY|STAT_ABSENT)!=0 || row.size!=size || row.mtime_ns!=mtime_ns ||
       row.inode!=inode || (row.flags&STAT_EXECUTABLE!=0)!=executable {return}
    return row.address,true
}

// A conflict a checkout wrote at path: while the file there still has the
// address written (zero: nothing was written and the path is still empty),
// a snapshot keeps the conflict; an edit that leaves none of its markers
// resolves it.
Materialized :: struct {
    path:string,
    conflict:store.Hash,
    written:store.Hash,
}

State_Head :: struct #packed {
    magic:u32,
    version:u16,
    reserved:u16,
    repo:Repo_Id,
    id:Workspace_Id,
    op:store.Hash,     // the last operation when the state was saved
    tree:store.Hash,   // the tree the files on disk came from
    target:store.Hash, // the tree a switch under way writes; zero for none
    conflicts:u32,
    only:u32,
    pool:u32,
} // + [conflicts]Conflict_Record sorted by path, [only]Path_Record sorted by path, pool

Path_Record :: struct #packed {
    path_at:u32,
    path_len:u16,
    reserved:u16,
}

Conflict_Record :: struct #packed {
    path_at:u32,
    path_len:u16,
    reserved:u16,
    conflict:store.Hash,
    written:store.Hash,
}

Workspace_State :: struct {
    repo:Repo_Id,
    id:Workspace_Id,
    op:store.Hash,
    tree:store.Hash,
    target:store.Hash,
    conflicts:[dynamic]Materialized, // paths in the workspace's allocator
    // The paths whose files this workspace writes, each a file or a folder,
    // sorted: none, every file. The others stay absent (STAT_ABSENT) and
    // their entries as they are; .kaiignore is always written. Paths in the
    // workspace's allocator.
    only:[dynamic]string,
}

state_encode :: proc(st:^Workspace_State,allocator:=context.allocator) -> (bytes:[]u8,error:Error) {
    slice.sort_by(st.conflicts[:],proc(a,b:Materialized) -> bool {return a.path<b.path})
    pool:=0
    for m in st.conflicts {pool+=len(m.path)}
    for p in st.only {pool+=len(p)}
    w:=writer_make(allocator)
    write_value(&w,State_Head{magic=KAI_MAGIC,version=STATE_VERSION,repo=st.repo,id=st.id,op=st.op,tree=st.tree,target=st.target,
        conflicts=u32(len(st.conflicts)),only=u32(len(st.only)),pool=u32(pool)})
    at:=0
    for m in st.conflicts {
        write_value(&w,Conflict_Record{path_at=u32(at),path_len=u16(len(m.path)),conflict=m.conflict,written=m.written})
        at+=len(m.path)
    }
    for p in st.only {
        write_value(&w,Path_Record{path_at=u32(at),path_len=u16(len(p))})
        at+=len(p)
    }
    for m in st.conflicts {write_string(&w,m.path)}
    for p in st.only {write_string(&w,p)}
    if w.failed {return nil,.Out_Of_Memory}
    return w.data[:],.None
}

// The state of bytes into st; paths in allocator.
state_decode :: proc(bytes:[]u8,st:^Workspace_State,allocator:=context.allocator) -> Error {
    r:=Reader{data=bytes}
    head:=read_value(&r,State_Head)
    if r.short || head.magic!=KAI_MAGIC || head.version!=STATE_VERSION || head.reserved!=0 || head.tree=={} || head.op=={} || head.conflicts>FILES_MAX || head.only>FILES_MAX {return .Corrupt}
    if u64(len(bytes))!=u64(size_of(State_Head))+u64(head.conflicts)*size_of(Conflict_Record)+u64(head.only)*size_of(Path_Record)+u64(head.pool) {return .Corrupt}
    st.repo,st.id,st.op,st.tree,st.target=head.repo,head.id,head.op,head.tree,head.target
    pool:=bytes[len(bytes)-int(head.pool):]
    previous:string
    for k in 0..<int(head.conflicts) {
        rec:=read_value(&r,Conflict_Record)
        if rec.reserved!=0 || rec.conflict=={} || u64(rec.path_at)+u64(rec.path_len)>u64(len(pool)) {return .Corrupt}
        path:=string(pool[rec.path_at:][:rec.path_len])
        if !path_valid(path) || (k>0 && path<=previous) {return .Corrupt}
        previous=path
        cloned,e:=strings.clone(path,allocator)
        if e!=nil {return .Out_Of_Memory}
        if _,f:=append(&st.conflicts,Materialized{cloned,rec.conflict,rec.written});f!=nil {
            delete(cloned,allocator)
            return .Out_Of_Memory
        }
    }
    for k in 0..<int(head.only) {
        rec:=read_value(&r,Path_Record)
        if rec.reserved!=0 || u64(rec.path_at)+u64(rec.path_len)>u64(len(pool)) {return .Corrupt}
        path:=string(pool[rec.path_at:][:rec.path_len])
        if !path_valid(path) || (k>0 && path<=previous) {return .Corrupt}
        previous=path
        cloned,e:=strings.clone(path,allocator)
        if e!=nil {return .Out_Of_Memory}
        if _,f:=append(&st.only,cloned);f!=nil {
            delete(cloned,allocator)
            return .Out_Of_Memory
        }
    }
    return .None
}

// Whether a workspace whose list is only writes the file at path.
only_holds :: proc(only:[]string,path:string,exclude:[]string=nil,folder:=false) -> bool {
    for p in exclude {
        if path_under(path,p) {return false}
    }
    if len(only)==0 || path==IGNORE_FILE || path==PRIVATE_FILE {return true}
    for p in only {
        if path_under(path,p) || folder && path_under(p,path) {return true}
    }
    return false
}

Workspace_Options :: struct {
    checkouts:[]string,     // folders from the root that something else makes on each machine (Ignore.checkouts); read at each walk
    drivers:[]Driver,
    worker:jobs.Worker_Ref, // runs the files of a snapshot or a checkout when given (files_parallel)
    sibling:string,         // a workspace of the same repository whose clean files a switch clones
}

// What the next snapshot knows of the changes since the last one
// (workspace_touched); a snapshot goes back to Clean.
Touch_Mode :: enum u8 {
    Clean,     // nothing reported: the snapshot scans the folder, as it knows of no change
    Paths,     // every change was reported, in touched: the snapshot stats only those
    Full_Scan, // a change went unreported: the snapshot scans the folder, whatever is reported after
}

Workspace :: struct {
    repo:Repo,
    root:string,
    lock:Lock,
    state:Workspace_State,
    index:Stat_Index,
    touched:[dynamic]string,  // paths reported changed since the last snapshot
    touch:Touch_Mode,
    obliterated:[]store.Hash, // sorted: files removed from its repository for good, which a checkout leaves off the disk (workspace_obliterated)
    left:[dynamic]string,     // the paths the last checkout left off the disk for that
    options:Workspace_Options,
    obstacle:string,          // what stopped the last checkout that was Blocked
    skipped:[dynamic]Ignored, // what the last snapshot could not version (skipped_add), by path
    closing:bool,             // a close began: only workspace_forget goes on with it
    bits_lost:bool,           // the volume keeps no executable bit (executable_lost)
    waiting:string,           // why the files of the working copy are not all written, with the way out; "": they are
    cut_after:[TEST_ONLY]int, // cuts a checkout after this many files; 0 never
    rename_fault:[TEST_ONLY]Rename_Result, // what file_rename_new answers in place of the system; Done: what the system does
    meanwhile:[TEST_ONLY]proc(w:^Workspace,path:string,taken:bool), // what a program does as file_swap takes the file at path away, before and after
    allocator:runtime.Allocator,
}

Snapshot_Report :: struct {
    files:int,
    hashed:int,  // files read and hashed: the others were current in the index
    revision:Revision,
}

@(private)
workspace_init :: proc(w:^Workspace,root:string,options:Workspace_Options,allocator:runtime.Allocator) -> Error {
    w^={options=options,allocator=allocator}
    w.options.sibling=""
    trimmed:=strings.trim_right(root,"/\\")
    cloned,e:=strings.clone(trimmed,allocator)
    if e!=nil {return .Out_Of_Memory}
    w.root=cloned
    if options.sibling!="" {
        sibling,copy_error:=strings.clone(options.sibling,allocator)
        if copy_error!=nil {delete(w.root,allocator);w.root="";return .Out_Of_Memory}
        w.options.sibling=sibling
    }
    w.state.conflicts=make([dynamic]Materialized,allocator)
    w.state.only=make([dynamic]string,allocator)
    w.index.rows=make([dynamic]Stat_Row,allocator)
    w.index.pool=make([dynamic]u8,allocator)
    w.touched=make([dynamic]string,allocator)
    w.left=make([dynamic]string,allocator)
    w.skipped=make([dynamic]Ignored,allocator)
    folder:=path_join(w.root,STATE_FOLDER)
    if os.make_directory_all(folder)!=nil {return .Io}
    w.lock=lock_take(path_join(w.root,STATE_FOLDER+"/lock")) or_return
    return .None
}

// A new repository whose first workspace is root, with its files as they are
// snapshot into its first commit.
workspace_create :: proc(w:^Workspace,root:string,s:^store.Store,identity:Identity,options:=Workspace_Options{},allocator:=context.allocator) -> (error:Error) {
    workspace_init(w,root,options,allocator) or_return
    defer if error!=.None {workspace_close(w)}
    if os.exists(path_join(w.root,STATE_FOLDER+"/workspace")) {return .Invalid_Argument}
    os.remove(path_join(w.root,STATE_FOLDER+"/"+CLOSING))
    repo_create(&w.repo,s,identity,random_id(Workspace_Id),options.drivers,allocator) or_return
    w.repo.fits=workspace_fits
    working:=commit_get(s,repo_working(&w.repo),context.temp_allocator) or_return
    w.state.repo,w.state.id,w.state.op,w.state.tree=w.repo.id,w.repo.workspace,w.repo.op,working.tree
    state_save(w,&w.state) or_return
    _=workspace_snapshot(w) or_return
    return folder_note(w)
}

// Opens the workspace at root, taking its lock: Locked while another process
// holds it.
workspace_open :: proc(w:^Workspace,root:string,s:^store.Store,identity:Identity,options:=Workspace_Options{},allocator:=context.allocator) -> (error:Error) {
    workspace_init(w,root,options,allocator) or_return
    defer if error!=.None {workspace_close(w)}
    bytes,read_error:=os.read_entire_file(path_join(w.root,STATE_FOLDER+"/workspace"),context.temp_allocator)
    if read_error!=nil {return .Missing}
    state_decode(bytes,&w.state,allocator) or_return
    if e:=repo_open(&w.repo,s,w.state.repo,w.state.id,identity,options.drivers,allocator);e!=.None {return e==.Missing?.Other_Store:e}
    w.repo.fits=workspace_fits
    w.closing=os.exists(path_join(w.root,STATE_FOLDER+"/"+CLOSING))
    index_load(w)
    w.bits_lost=executable_lost(w.root)
    return folder_note(w)
}

// The repository of the workspace at root, read without taking its lock: what
// another process asks of a workspace an editor holds. False when root holds none.
workspace_repo_of :: proc(root:string) -> (repo:Repo_Id,ok:bool) {
    head:=state_head_of(root) or_return
    return head.repo,true
}

// What the workspace at root is on, read without its lock, a snapshot or a
// hash: its repo, working revision, working commit id, and the branch it is
// on, "" when on none.
// False when root holds no workspace of a repository of s.
workspace_working_info :: proc(s:^store.Store,root:string) -> (repo:Repo_Id,working:Revision,commit:Commit_Id,branch:string,ok:bool) {
    head,v:=workspace_view_of(s,root) or_return
    working=view_workspace(&v,head.id)
    if working=={} {return}
    c,f:=commit_get(s,working,context.temp_allocator)
    if f!=.None {return}
    return head.repo,working,c.id,view_branch_of(&v,head.id),true
}

// The newest commit of each line of the repository of the workspace at root,
// as it is now, whatever workspace moved it last, read without a lock, in the
// temp allocator: the one the workspace stands on, then those of the branches
// no workspace is on, then the heads no branch and no workspace holds, but for
// those of a branch someone removed. False when the repository lists it no more.
workspace_lines :: proc(s:^store.Store,root:string) -> (repo:Repo_Id,lines:[]Revision,ok:bool) {
    head:=state_head_of(root) or_return
    ops,views,ne:=repo_newest(s,head.repo)
    if ne!=.None {return}
    out:=make([dynamic]Revision,context.temp_allocator)
    for &v in views {
        c,e:=commit_get(s,view_workspace(&v,head.id),context.temp_allocator)
        if e!=.None {continue}
        ok=true
        if len(c.parents)>0 && !contains(out[:],c.parents[0]) {append(&out,c.parents[0])}
    }
    for &v in views {
        for &b in v.branches {
            if view_branch_workspace(&v,b.name)!={} {continue}
            for a in b.terms.adds {
                if a!={} && !contains(out[:],a) {append(&out,a)}
            }
        }
    }
    for &v,i in views {
        for h in v.heads {
            if contains(out[:],h) {continue}
            named:=false
            for &other in views {
                for ws in other.workspaces {named||=ws.revision==h}
                for b in other.branches {named||=contains(b.terms.adds[:],h)}
            }
            if !named && !head_let_go(s,ops[i],h) {append(&out,h)}
        }
    }
    return head.repo,out[:],ok
}

// Whether the head h of the view of op, which no branch and no workspace there
// names, was the tip of a branch when that was removed: as the operations
// before op say, back to the one that left it so. False when they are gone.
@(private)
head_let_go :: proc(s:^store.Store,op:store.Hash,h:Revision) -> bool {
    read_view :: proc(s:^store.Store,o:^Operation) -> (v:View,ok:bool) {
        view_init(&v,context.temp_allocator)
        ok=view_get(s,o.view,&v)==.None
        return
    }
    o:=op_get_kept(s,op) or_return
    now:=read_view(s,&o) or_return
    back: for {
        for parent in o.parents {
            under:=op_get_kept(s,parent) or_continue
            was:=read_view(s,&under) or_continue
            if !contains(was.heads[:],h) {continue}
            named:=false
            for b in was.branches {
                if !contains(b.terms.adds[:],h) {continue}
                if view_branch(&now,b.name)==nil {return true}
                named=true
            }
            for ws in was.workspaces {named||=ws.revision==h}
            if named {return false}
            o,now=under,was
            continue back
        }
        return false
    }
}

// The state of the workspace at root and the view of the last operation it
// wrote, in the temp allocator, read without its lock.
@(private)
workspace_view_of :: proc(s:^store.Store,root:string) -> (head:State_Head,v:View,ok:bool) {
    head=state_head_of(root) or_return
    names:=Repo{id=head.repo,workspace=head.id}
    repo_names(&names)
    op,missing:=store.ref_get(s,names.namespace,names.ref)
    if missing!=.None {return}
    o,e:=op_get(s,op,context.temp_allocator)
    if e!=.None {return}
    view_init(&v,context.temp_allocator)
    ok=view_get(s,o.view,&v)==.None
    return
}

// What the workspace at root is on, read without its lock, a snapshot or a
// hash: the working commit of the last operation it wrote, and the branch it
// is on. False when root holds no workspace of a repository of s.
workspace_working_of :: proc(s:^store.Store,root:string) -> (commit:Commit_Id,branch:string,ok:bool) {
    _,_,commit,branch,ok=workspace_working_info(s,root)
    return
}

// The paths the workspace at root limits itself to (--only), read without
// taking its lock; nil when it holds every file or does not read.
workspace_only_of :: proc(root:string,allocator:=context.temp_allocator) -> []string {
    bytes,e:=os.read_entire_file(path_join(root,STATE_FOLDER+"/workspace"),context.temp_allocator)
    if e!=nil {return nil}
    st:=Workspace_State{
        conflicts=make([dynamic]Materialized,context.temp_allocator),
        only=make([dynamic]string,context.temp_allocator),
    }
    if state_decode(bytes,&st,context.temp_allocator)!=.None || len(st.only)==0 {return nil}
    out,ae:=make([]string,len(st.only),allocator)
    if ae!=nil {return nil}
    for path,i in st.only {
        cloned,ce:=strings.clone(path,allocator)
        if ce!=nil {return nil}
        out[i]=cloned
    }
    return out
}

// The head of the state of the workspace at root, read without its lock.
@(private)
state_head_of :: proc(root:string) -> (head:State_Head,ok:bool) {
    bytes,e:=os.read_entire_file(strings.concatenate({root,"/",STATE_FOLDER,"/workspace"},context.temp_allocator),context.temp_allocator)
    if e!=nil {return}
    r:=Reader{data=bytes}
    head=read_value(&r,State_Head)
    if r.short || head.magic!=KAI_MAGIC || head.version!=STATE_VERSION || head.repo=={} || head.id=={} {return {},false}
    return head,true
}

workspace_close :: proc(w:^Workspace) {
    if w.repo.s!=nil {repo_close(&w.repo)}
    for m in w.state.conflicts {delete(m.path,w.allocator)}
    delete(w.state.conflicts)
    for p in w.state.only {delete(p,w.allocator)}
    delete(w.state.only)
    delete(w.index.rows)
    delete(w.index.pool)
    for p in w.touched {delete(p,w.allocator)}
    delete(w.touched)
    for p in w.left {delete(p,w.allocator)}
    delete(w.left)
    for x in w.skipped {delete(x.path,w.allocator)}
    delete(w.skipped)
    delete(w.obliterated,w.allocator)
    lock_release(&w.lock)
    delete(w.options.sibling,w.allocator)
    delete(w.obstacle,w.allocator)
    delete(w.waiting,w.allocator)
    delete(w.root,w.allocator)
    w^={}
}

// Gives the workspace the files removed from its repository for good, as
// its server said last: a checkout that would write one leaves its path off
// the disk and names it in left, so the next snapshot takes it out of the
// working commit.
workspace_obliterated :: proc(w:^Workspace,objects:[]store.Hash) -> Error {
    kept,e:=slice.clone(objects,w.allocator)
    if e!=nil {return .Out_Of_Memory}
    delete(w.obliterated,w.allocator)
    w.obliterated=kept
    return .None
}

// Records paths an editor changed. complete: every change since the last
// snapshot is reported, so the next one stats only those (O(changed paths),
// no scan) until a call that is not complete makes it scan the folder.
workspace_touched :: proc(w:^Workspace,paths:[]string,complete:=true) -> Error {
    if !complete {w.touch=.Full_Scan}
    if w.touch==.Full_Scan {return .None} // the scan finds them
    for p in paths {
        cloned,e:=strings.clone(p,w.allocator)
        if e!=nil {
            w.touch=.Full_Scan
            return .Out_Of_Memory
        }
        if _,f:=append(&w.touched,cloned);f!=nil {
            delete(cloned,w.allocator)
            w.touch=.Full_Scan
            return .Out_Of_Memory
        }
    }
    w.touch=.Paths
    return .None
}

@(private)
state_save :: proc(w:^Workspace,st:^Workspace_State) -> Error {
    bytes:=state_encode(st,context.temp_allocator) or_return
    return file_replace(path_join(w.root,STATE_FOLDER+"/workspace"),bytes,false,durable=true)
}

// The ref of the stat index of the workspace id.
@(private)
index_ref :: proc(id:Workspace_Id,buffer:^[64]u8) -> string {
    copy(buffer[:],"index-")
    id:=id
    return string(buffer[:6+len(hex_text(id[:],buffer[6:]))])
}

// The note of the folder of the workspace id, for the other workspaces.
@(private)
folder_ref :: proc(id:Workspace_Id,buffer:^[64]u8) -> string {
    copy(buffer[:],"folder-")
    id:=id
    return string(buffer[:7+len(hex_text(id[:],buffer[7:]))])
}

// Notes where w is, when what the store knows of it is another folder.
@(private)
folder_note :: proc(w:^Workspace) -> Error {
    if folder,_:=workspace_folder(w.repo.s,w.repo.id,w.repo.workspace);folder==w.root {return .None}
    PART :: 255 // bytes of a text of a note
    parts:=make([dynamic]string,context.temp_allocator)
    for at:=0;at<len(w.root);at+=PART {append(&parts,w.root[at:min(at+PART,len(w.root))])}
    buffer:[64]u8
    return note_set(w.repo.s,folder_ref(w.repo.workspace,&buffer),parts[:])
}

// The folder of the workspace id of the repository repo, in the temp
// allocator: false when the folder it was last open in holds it no more.
workspace_folder :: proc(s:^store.Store,repo:Repo_Id,id:Workspace_Id) -> (folder:string,ok:bool) {
    buffer:[64]u8
    parts:=make([dynamic]string,context.temp_allocator)
    if note_get(s,folder_ref(id,&buffer),&parts)!=.None {return}
    folder=strings.concatenate(parts[:],context.temp_allocator)
    head:=state_head_of(folder) or_return
    return folder,head.repo==repo && head.id==id
}

// A read-only view for a process beside the editor. The tree and the index are
// saved separately. A derived cache must key on both and check the files on disk.
Snapshot_Index :: struct {
    tree,record:store.Hash,
    files:Stat_Index,
}

workspace_index_of :: proc(s:^store.Store,root:string) -> (snapshot:Snapshot_Index) {
    if s==nil || root=="" {return}
    head,ok:=state_head_of(root)
    if !ok || head.target!={} || head.tree=={} || head.conflicts!=0 {return}
    r:=Repo{id=head.repo,workspace=head.id}
    repo_names(&r)
    snapshot.files.rows=make([dynamic]Stat_Row,context.temp_allocator)
    snapshot.files.pool=make([dynamic]u8,context.temp_allocator)
    if !index_read(s,r.namespace,r.workspace,&snapshot.files,&snapshot.record) {return {}}
    snapshot.tree=head.tree
    return
}

// Walks into r the files a clean leaves the workspace id of repo: those of
// revision's tree that it writes. Of a partial one, those of its list, the
// .kaiignore of revision, which a partial checkout always writes, and those it
// has on disk past it (workspace_drop_unused), never what is absent.
// One whose folder or index does not read is taken for whole.
span_workspace :: proc(s:^store.Store,r:^Span,repo:Repo_Id,id:Workspace_Id,revision:Revision) -> Error {
    folder,open:=workspace_folder(s,repo,id)
    only:=open?workspace_only_of(folder):nil
    names:=Repo{id=repo,workspace=id}
    repo_names(&names)
    index:=Stat_Index{rows=make([dynamic]Stat_Row,context.temp_allocator),pool=make([dynamic]u8,context.temp_allocator)}
    if len(only)==0 || !index_read(s,names.namespace,id,&index) {return span_checkout(s,r,revision)}
    for row in index.rows {
        if row.flags&STAT_ABSENT==0 {span_item(s,r,{row.address,.File},true)}
    }
    return span_paths(s,r,revision,only)
}

// Match a directory listing against the snapshot using the host's file identity rules.
snapshot_file :: proc(snapshot:^Snapshot_Index,path:string,info:os.File_Info,at:^int) -> (store.Hash,bool) {
    if info.type!=.Regular {return {},false}
    f:=found_of(path,info)
    return stat_cached(&snapshot.files,path,f.size,f.mtime_ns,f.inode,f.executable,at)
}

// Stream a file through a reusable address writer without adding it to the store.
file_address :: proc(writer:^store.Object_Writer,buf:[]u8,path:string,size:u64) -> (store.Hash,bool) {
    file,e:=os.open(path)
    if e!=nil {return {},false}
    defer os.close(file)
    for {
        n,re:=os.read(file,buf[:])
        if n>0 && store.object_write(writer,buf[:n])!=.None {return {},false}
        if re==.EOF || n==0 && re==nil {break}
        if re!=nil {return {},false}
    }
    address,total,problem:=store.object_finish(writer)
    return address,problem==.None && total==size
}

// Compare disk with the parent of @ without taking the editor's lock or recording an operation.
// For a strict check only reuse addresses read during this verification, never the saved index.
workspace_pending :: proc(s:^store.Store,root:string,checkouts:[]string,verified:^Stat_Index=nil,
                           index_out:^Snapshot_Index=nil) -> (pending:string,error:Error) {
    a:=context.temp_allocator
    snapshot:=workspace_index_of(s,root)
    if index_out!=nil {index_out^=snapshot}
    if snapshot.tree=={} {return "",.Stale}
    _,working,_,_,ok:=workspace_working_info(s,root)
    if !ok {return "",.Other_Store}
    current:=commit_get(s,working,a) or_return
    if current.tree!=snapshot.tree {return "",.Stale}
    if len(current.parents)!=1 {return "@",.None}
    parent:=commit_get(s,current.parents[0],a) or_return
    files:=make([dynamic]File,a)
    tree_files(s,parent.tree,&files,a) or_return
    w:=Workspace{root=root,index=snapshot.files,options={checkouts=checkouts},bits_lost=executable_lost(root)}
    ig,_:=ignore_load(&w) or_return
    found:=make([dynamic]Found,a)
    skipped:=make([dynamic]Ignored,a)
    folder_scan(&w,&ig,"",0,&found,&skipped) or_return
    slice.sort_by(found[:],proc(x,y:Found) -> bool {return x.path<y.path})
    writer:store.Object_Writer
    buf:[65536]u8
    started:=false
    defer if started {store.object_writer_destroy(&writer)}
    index:=verified if verified!=nil else &w.index
    for file in files {
        at:=found_at(found[:],file.path)
        if at<0 {
            row,held:=stat_find(&w.index,file.path)
            if held && row.flags&STAT_ABSENT!=0 && row.address==file.address &&
               (row.flags&STAT_EXECUTABLE!=0)==(file.kind==.Executable) {continue}
            return file.path,.None
        }
        f:=&found[at]
        if file.kind==.Conflict || f.size!=file.size || f.executable!=(file.kind==.Executable) {
            return file.path,.None
        }
        // Verified content addresses are independent of the executable bit, checked above.
        address,known:=stat_cached(index,f.path,f.size,f.mtime_ns,f.inode,verified==nil && f.executable)
        if !known || address!=file.address {
            if !started {
                if e:=address_writer_init(&writer,a);e!=.None {return "",store_error(e)}
                started=true
            }
            address,known=file_address(&writer,buf[:],path_join(root,f.path),f.size)
            if !known {return "",.Io}
            if address!=file.address {return file.path,.None}
        }
        f.address=address
    }
    for f in found {if f.address=={} {return f.path,.None}}
    return
}

// The stat index this workspace last saved.
@(private)
index_load :: proc(w:^Workspace) {
    if index_read(w.repo.s,w.repo.namespace,w.repo.workspace,&w.index) {return}
    clear(&w.index.rows)
    clear(&w.index.pool)
}

@(private)
index_read :: proc(s:^store.Store,namespace:string,id:Workspace_Id,index:^Stat_Index,record:^store.Hash=nil) -> bool {
    buffer:[64]u8
    address,e:=store.ref_get(s,namespace,index_ref(id,&buffer))
    if e!=.None {return false}
    if record!=nil {record^=address}
    bytes,f:=object_get(s,address,.Stat_Index,context.temp_allocator)
    return f==.None && stat_decode(bytes,index)==.None
}

@(private)
index_save :: proc(w:^Workspace,index:^Stat_Index) -> Error {
    bytes:=stat_encode(index,context.temp_allocator) or_return
    address:=object_put(w.repo.s,.Stat_Index,bytes) or_return
    buffer:[64]u8
    return store_error(store.ref_set(w.repo.s,w.repo.namespace,index_ref(w.repo.workspace,&buffer),address))
}

// A file found on disk.
@(private)
Found :: struct {
    path:string,
    size:u64,
    mtime_ns:i64,
    inode:u64,
    executable:bool,
    address:store.Hash,
    hash:bool,  // to be read and hashed
    racy:bool,

    error:Error,
}

// Records what the files are now as this workspace's working copy: only the
// files that changed are read, hashed and put. What a row keeps absent stays
// as the row says. When the view gives the working copy another tree than the
// files came from (a switch cut midway, a rewrite by another workspace), what
// changed on disk is merged into it, a conflict where both did, and the files
// are written; what stops that is in w.waiting, and the next snapshot tries again.
// what: the command that wrote the files, when one did (commit_snapshot).
workspace_snapshot :: proc(w:^Workspace,what:="") -> (report:Snapshot_Report,error:Error) {
    if w.closing {
        text_set(w,&w.waiting,"closing this folder was cut short: kai branch <name> --close, from another folder of the project, ends it") or_return
        return report,.Blocked
    }
    w.bits_lost=executable_lost(w.root)
    recover(w) or_return
    repo_refresh(&w.repo) or_return
    working:=commit_get(w.repo.s,repo_working(&w.repo),context.temp_allocator) or_return
    ig,relisted:=ignore_load(w) or_return
    held:=held_rows(w) or_return
    found:=make([dynamic]Found,context.temp_allocator)
    skipped:=make([dynamic]Ignored,context.temp_allocator)
    now:=time.now()._nsec
    // A list that changed may take back in what no row knows: the folder is read whole.
    if w.touch==.Paths && len(w.index.rows)>0 && !relisted {
        touched_scan(w,&ig,&found,&skipped) or_return
    } else {
        folder_scan(w,&ig,"",0,&found,&skipped) or_return
    }
    skipped_set(w,skipped[:]) or_return
    for p in w.touched {delete(p,w.allocator)}
    clear(&w.touched)
    w.touch=.Clean
    slice.sort_by(found[:],proc(a,b:Found) -> bool {return a.path<b.path})
    // Reuse what the index knows; hash the rest, in parallel when a worker is given.
    changed:=make([dynamic]^Found,context.temp_allocator)
    for &f in found {
        if address,ok:=stat_cached(&w.index,f.path,f.size,f.mtime_ns,f.inode,f.executable);ok {
            f.address=address
            continue
        }
        f.hash=true
        if _,e:=append(&changed,&f);e!=nil {return report,.Out_Of_Memory}
    }
    hash_files(w,changed[:])
    for f in changed {
        if f.error!=.None {return report,f.error}
    }
    report.hashed=len(changed)
    report.files=len(found)
    // The new index, which replaces the one in memory only once the snapshot is saved; a file
    // modified too close to now is hashed again next time.
    rows:=make([dynamic]Index_Update,0,len(found)+len(held),context.temp_allocator)
    files:=make([dynamic]File,0,len(found)+len(held),context.temp_allocator)
    for h in held {
        // An absent file that is on disk again was put there since: it is found.
        if private_match(&ig.private_lists[0],h.path) || found_at(found[:],h.path)>=0 {continue}
        kind:Entry_Kind=h.row.flags&STAT_EXECUTABLE!=0?.Executable:.File
        if _,e:=append(&files,File{path=h.path,kind=kind,address=h.row.address,size=h.row.size});e!=nil {return report,.Out_Of_Memory}
        if _,e:=append(&rows,Index_Update{path=h.path,row=h.row});e!=nil {return report,.Out_Of_Memory}
    }
    for f in found {
        flags:=f.executable ? STAT_EXECUTABLE : 0
        if f.racy || now-f.mtime_ns<=SETTLED_NANOSECONDS {flags|=STAT_RACY}
        row:=Stat_Row{size=f.size,mtime_ns=f.mtime_ns,inode=f.inode,address=f.address,flags=flags}
        if _,e:=append(&rows,Index_Update{path=f.path,row=row});e!=nil {return report,.Out_Of_Memory}
        if _,e:=append(&files,File{path=f.path,kind=f.executable?.Executable:.File,address=f.address,size=f.size});e!=nil {return report,.Out_Of_Memory}
    }
    slice.sort_by(rows[:],proc(a,b:Index_Update) -> bool {return a.path<b.path})
    slice.sort_by(files[:],proc(a,b:File) -> bool {return a.path<b.path})
    next:Stat_Index
    next.rows=make([dynamic]Stat_Row,0,len(rows),context.temp_allocator)
    next.pool=make([dynamic]u8,context.temp_allocator)
    index_merge(&next,rows[:]) or_return
    st:=w.state
    st.conflicts=make([dynamic]Materialized,0,len(w.state.conflicts),context.temp_allocator)
    for m in w.state.conflicts {
        if !private_match(&ig.private_lists[0],m.path) {append(&st.conflicts,m)}
    }
    conflicts_apply(&w.repo.merger,&st,&files) or_return
    snapshot_identify(w,&working,files[:]) or_return
    root:=tree_build(w.repo.s,files[:]) or_return
    merged:store.Hash
    {
        // The working commit is read again: another workspace may have rewritten it since.
        repo_enter(&w.repo) or_return
        defer repo_leave(&w.repo)
        working=commit_get(w.repo.s,repo_working(&w.repo),context.temp_allocator) or_return
        merged=tree_merge3(&w.repo.merger,disk_tree(w,working.tree),working.tree,root) or_return
        report.revision=commit_snapshot(&w.repo,merged,merged!=root,what) or_return
    }
    index_save(w,&next) or_return
    st.op,st.tree=w.repo.op,root
    state_save(w,&st) or_return
    if reserve(&w.index.rows,len(next.rows))!=nil || reserve(&w.index.pool,len(next.pool))!=nil {
        index_load(w)
    } else {
        clear(&w.index.rows)
        clear(&w.index.pool)
        append(&w.index.rows,..next.rows[:])
        append(&w.index.pool,..next.pool[:])
    }
    state_commit(w,&st) or_return
    why:=""
    if merged!=root {
        if e:=checkout(w,merged);e!=.None {
            why=fmt.tprintf("%s; any command after that writes the files, or kai undo takes the commit back",e==.Blocked?w.obstacle:error_text(e))
        }
    }
    return report,text_set(w,&w.waiting,why)
}

// Gives the files of a snapshot, sorted by path, their ids: those of the tree
// the files on disk came from, by path, and when a path came or went, of the
// files renamed (files_identify).
@(private)
snapshot_identify :: proc(w:^Workspace,working:^Commit,files:[]File) -> Error {
    s:=w.repo.s
    gone:=make([dynamic]File,context.temp_allocator)
    missing:=make([dynamic]store.Hash,context.temp_allocator)
    tree_files(s,disk_tree(w,working.tree),&gone,context.temp_allocator,missing=&missing) or_return
    if !files_carry(files,sorted_files(gone[:])) {return .None}
    // A conflict that went elsewhere went as the file a checkout wrote for it.
    for &g in gone {
        if g.kind!=.Conflict {continue}
        for m in w.state.conflicts {
            if m.path!=g.path || m.written=={} {continue}
            o:=store.object_open(s,m.written) or_continue
            g.address,g.size=m.written,store.object_size(&o)
            store.object_close(&o)
        }
    }
    parent:=make([dynamic]File,context.temp_allocator)
    tree_files(s,parents_tree(&w.repo,working.parents) or_return,&parent,context.temp_allocator,missing=&missing) or_return
    sorted_files(parent[:])
    if _,e:=append(&gone,..parent[:]);e!=nil {return .Out_Of_Memory}
    return files_identify(s,files,gone[:],parent[:],w.bits_lost)
}

// Says the files on disk came from tree: what they hold beyond it is an edit,
// which the next snapshot records over the working copy as the view has it.
workspace_from :: proc(w:^Workspace,tree:store.Hash) -> Error {
    st:=w.state
    st.tree=tree
    state_save(w,&st) or_return
    w.state.tree=tree
    return .None
}

// The tree the files on disk came from: the state's, or that of the snapshot
// a process recorded and ended before it saved the state.
@(private)
disk_tree :: proc(w:^Workspace,working:store.Hash) -> store.Hash {
    if working==w.state.tree {return working}
    own,_:=op_own(&w.repo,w.repo.op)
    o,kept:=op_get_kept(w.repo.s,own)
    if !kept || own==w.state.op || o.kind!=.Snapshot {return w.state.tree}
    v:View
    view_init(&v,context.temp_allocator)
    if view_get(w.repo.s,o.view,&v)!=.None {return w.state.tree}
    c,e:=commit_get(w.repo.s,view_workspace(&v,w.repo.workspace),context.temp_allocator)
    return e==.None?c.tree:w.state.tree
}

// A row of the index that keeps an entry absent.
@(private)
Held :: struct {
    path:string,
    row:Stat_Row,
}

// The rows of the index that are absent, by path, in the temp allocator.
@(private)
held_rows :: proc(w:^Workspace) -> (held:[]Held,error:Error) {
    out:=make([dynamic]Held,context.temp_allocator)
    for row in w.index.rows {
        if row.flags&STAT_ABSENT==0 {continue}
        h:=Held{path=strings.clone(stat_path(&w.index,row),context.temp_allocator),row=row}
        if _,e:=append(&out,h);e!=nil {return nil,.Out_Of_Memory}
    }
    return out[:],.None
}

// The first of found, sorted by path, at or after path.
@(private)
found_lower :: proc(found:[]Found,path:string) -> int {
    at,_:=slice.binary_search_by(found,path,proc(f:Found,p:string) -> slice.Ordering {return slice.cmp(f.path,p)})
    return at
}

// The one of found at path; -1 when none is.
@(private)
found_at :: proc(found:[]Found,path:string) -> int {
    at:=found_lower(found,path)
    return at<len(found) && found[at].path==path?at:-1
}

// Makes st, saved, the workspace's state in memory. The conflicts it holds
// that are not the state's get their paths cloned, and the state's that it
// dropped are freed.
@(private)
state_commit :: proc(w:^Workspace,st:^Workspace_State) -> Error {
    held :: proc(list:[]Materialized,path:string) -> bool {
        for m in list {
            if raw_data(m.path)==raw_data(path) {return true}
        }
        return false
    }
    if reserve(&w.state.conflicts,len(st.conflicts))!=nil {return .Out_Of_Memory}
    for &m in st.conflicts {
        if held(w.state.conflicts[:],m.path) {continue}
        cloned,e:=strings.clone(m.path,w.allocator)
        if e!=nil {return .Out_Of_Memory}
        m.path=cloned
    }
    for m in w.state.conflicts {
        if !held(st.conflicts[:],m.path) {delete(m.path,w.allocator)}
    }
    next:=st^
    next.conflicts=w.state.conflicts
    clear(&next.conflicts)
    append(&next.conflicts,..st.conflicts[:])
    w.state=next
    return .None
}

// Keeps each conflict of st whose path still holds what the checkout wrote, or
// an edit of it that left markers (conflict_edited); drops the ones an edit
// resolved, without freeing their paths.
@(private)
conflicts_apply :: proc(merger:^Merger,st:^Workspace_State,files:^[dynamic]File) -> Error {
    for k:=0;k<len(st.conflicts); {
        m:=st.conflicts[k]
        at,found:=slice.binary_search_by(files[:],m.path,proc(f:File,path:string) -> slice.Ordering {return slice.cmp(f.path,path)})
        under:=false
        prefix:=strings.concatenate({m.path,"/"},context.temp_allocator)
        for i in at..<len(files) {
            if found && i==at {continue}
            if strings.has_prefix(files[i].path,prefix) {under=true}
            break
        }
        kept:=!under && (found ? files[at].address==m.written && m.written!={} : m.written=={})
        if !kept && found && !under && m.written!={} {
            left:=conflict_edited(merger,m.conflict,files[at].address,files[at].size) or_return
            if kept=left!={};kept {
                m.conflict,m.written=left,files[at].address
                st.conflicts[k]=m
            }
        }
        if !kept {
            ordered_remove(&st.conflicts,k)
            continue
        }
        entry:=File{path=m.path,kind=.Conflict,address=m.conflict}
        if found {
            files[at]=entry
        } else {
            if _,e:=inject_at(files,at,entry);e!=nil {return .Out_Of_Memory}
        }
        k+=1
    }
    return .None
}

// The rules of a walk of the workspace's folder: its list as it is on disk
// now, in the temp allocator, and the checkouts its owner names. Ignore when
// the list does not read, so nothing it meant to leave out goes in.
// relisted: the file is not the one the index holds a settled row of, so the
// list may differ from the one the rows were found under.
@(private)
ignore_load :: proc(w:^Workspace) -> (ig:Ignore,relisted:bool,error:Error) {
    ig={rules=make([dynamic]Ignore_Rule,context.temp_allocator),checkouts=w.options.checkouts}
    file,_,why:=ignore_read(&ig,w.root)
    if why!="" {return ig,true,.Ignore}
    rules,valid:=private_load(w.root)
    if !valid {return ig,true,rules.error}
    ig.private_lists=make([dynamic]Private_Rules,context.temp_allocator)
    if _,e:=append(&ig.private_lists,rules);e!=nil {return ig,true,.Out_Of_Memory}
    row,known:=stat_find(&w.index,IGNORE_FILE)
    _,had_private:=stat_find(&w.index,PRIVATE_FILE)
    relisted=had_private || rules.source!="" || known!=(file.name!="") || (known && (row.flags&STAT_RACY!=0 || row.size!=file.size || row.mtime_ns!=file.modified || row.inode!=file.inode))
    return
}

// The files under folder, each entry asked of ig once, here alone. skipped
// takes what cannot be versioned and ignored, when given, what ig leaves out;
// out may be nil.
@(private)
folder_scan :: proc(w:^Workspace,ig:^Ignore,folder:string,depth:int,out:^[dynamic]Found,skipped:^[dynamic]Ignored,ignored:^[dynamic]Ignored=nil) -> Error {
    if depth>DEPTH_MAX {return .Too_Large}
    listed,e:=base.folder_list(folder=="" ? w.root : path_join(w.root,folder),context.temp_allocator)
    if e!=nil {return .Io}
    // Only the one that holds the lock: under another, a checkout may be at it.
    if w.lock.file!=nil {
        back,stuck:=files_back(w,folder,listed)
        if stuck {return .Io}
        if back {
            listed,e=base.folder_list(folder==""?w.root:path_join(w.root,folder),context.temp_allocator)
            if e!=nil {return .Io}
        }
    }
    if len(listed)==0 && folder!="" {return skipped_add(w,skipped,folder,.Folder)}
    for entry in listed {
        relative:=folder=="" ? entry.name : strings.concatenate({folder,"/",entry.name},context.temp_allocator)
        if rule,line,hit:=ignore_entry(ig,relative,entry.kind==.Folder);hit {
            if ignored!=nil {
                path:=entry.kind==.Folder?strings.concatenate({relative,"/"},context.temp_allocator):relative
                if _,g:=append(ignored,Ignored{path,rule,line});g!=nil {return .Out_Of_Memory}
            }
            continue
        }
        if entry.kind==.Other || !path_valid(relative) {
            skipped_add(w,skipped,relative,entry.kind) or_return
            continue
        }
        #partial switch entry.kind {
        case .Folder:
            folder_scan(w,ig,relative,depth+1,out,skipped,ignored) or_return
        case .File:
            if out==nil {continue}
            f:=Found{path=relative,size=entry.size,mtime_ns=entry.modified,inode=entry.inode,executable=executable_of(w,relative,entry.executable)}
            if _,g:=append(out,f);g!=nil {return .Out_Of_Memory}
        }
    }
    return .None
}

// Lists the entry at path, of the temp allocator, as one no commit can hold, with why.
@(private)
skipped_add :: proc(w:^Workspace,skipped:^[dynamic]Ignored,path:string,kind:base.Folder_Entry_Kind) -> Error {
    if skipped==nil {return .None}
    x:=Ignored{path,"an empty folder",0}
    switch {
    case !path_valid(path): x.rule=NAME_REFUSED
    case kind==.Other:
        info,e:=os.lstat(path_join(w.root,path),context.temp_allocator)
        x.rule=e==nil && info.type==.Symlink?"a link":"a special file"
    }
    if kind==.Folder {x.path=strings.concatenate({path,"/"},context.temp_allocator)}
    _,e:=append(skipped,x)
    return e==nil?.None:.Out_Of_Memory
}

// Makes skipped, in any order and with one path perhaps twice, the workspace's.
@(private)
skipped_set :: proc(w:^Workspace,skipped:[]Ignored) -> Error {
    slice.sort_by(skipped,proc(a,b:Ignored) -> bool {return a.path<b.path})
    next,made:=make([dynamic]Ignored,0,len(skipped),w.allocator)
    if made!=nil {return .Out_Of_Memory}
    for x,k in skipped {
        if k>0 && x.path==skipped[k-1].path {continue}
        path,e:=strings.clone(x.path,w.allocator)
        if e!=nil {
            for held in next {delete(held.path,w.allocator)}
            delete(next)
            return .Out_Of_Memory
        }
        append(&next,Ignored{path,x.rule,x.line})
    }
    for held in w.skipped {delete(held.path,w.allocator)}
    delete(w.skipped)
    w.skipped=next
    return .None
}

// What the walk of the workspace's folder leaves out, with the rule or the
// reason that leaves each out, sorted by path, in the temp allocator. Nothing is snapshot.
workspace_ignored :: proc(w:^Workspace,out:^[dynamic]Ignored) -> Error {
    ig,_:=ignore_load(w) or_return
    folder_scan(w,&ig,"",0,nil,out,out) or_return
    slice.sort_by(out[:],proc(a,b:Ignored) -> bool {return a.path<b.path})
    return .None
}

// What a command says of error, which an operation of w returned: of a list
// that does not read, its line or what is wrong with the whole of it; of a
// folder a checkout does not remove, the folder and what it holds. Every
// surface says an error of a workspace through it; w nil: error_text.
workspace_why :: proc(w:^Workspace,error:Error) -> string {
    if w==nil {return error_text(error)}
    #partial switch error {
    case .Ignore:
        if why:=ignore_refusal(w.root);why!="" {return why}
    case .Blocked:
        if w.waiting!="" {return w.waiting}
        if w.obstacle!="" {return strings.concatenate({w.obstacle,", then run it again"},context.temp_allocator)}
    }
    return error_text(error)
}

@(private)
found_of :: proc(relative:string,info:os.File_Info) -> Found {
    return {path=relative,size=u64(max(info.size,0)),mtime_ns=time.to_unix_nanoseconds(info.modification_time),inode=file_inode(info),
        executable=info.mode&os.Permissions_Execute_All!={}}
}

// Whether the volume of the workspace at root keeps no executable bit: Windows,
// or one that gives it to every file (exFAT), as to the state, which Kai writes
// without it.
@(private)
executable_lost :: proc(root:string) -> bool {
    when ODIN_OS==.Windows {
        return true
    } else {
        info,e:=os.lstat(path_join(root,STATE_FOLDER+"/workspace"),context.temp_allocator)
        return e==nil && info.mode&os.Permissions_Execute_All!={}
    }
}

// Whether the file at path is executable, seen as such on disk or not: as the
// index has it where the volume says nothing of it.
@(private)
executable_of :: proc(w:^Workspace,path:string,seen:bool) -> bool {
    if !w.bits_lost {return seen}
    row,known:=stat_find(&w.index,path)
    return known && row.flags&STAT_EXECUTABLE!=0
}

// The files of the index with only the touched paths stated again. A row
// is asked of ig as a file found is, so the tree is the one a walk of the
// folder gives: its folder once for the rows that follow each other in it.
// A folder that a file removed left empty is skipped from the next whole scan on.
@(private)
touched_scan :: proc(w:^Workspace,ig:^Ignore,out:^[dynamic]Found,skipped:^[dynamic]Ignored) -> Error {
    folder,left:="",false
    for row in w.index.rows {
        if row.flags&STAT_ABSENT!=0 {continue}
        path:=stat_path(&w.index,row)
        if at:=strings.last_index_byte(path,'/');(at<0?"":path[:at])!=folder {
            folder=at<0?"":path[:at]
            _,_,left=ignore_path(ig,folder,true)
            left&&=folder!=""
        }
        if left {continue}
        if _,_,out_of_it:=ignore_entry(ig,path,false);out_of_it {continue}
        hit:=false
        for t in w.touched {
            if path==t || (strings.has_prefix(path,t) && len(path)>len(t) && path[len(t)]=='/') {hit=true;break}
        }
        if hit {continue}
        f:=Found{path=path,size=row.size,mtime_ns=row.mtime_ns,inode=row.inode,executable=row.flags&STAT_EXECUTABLE!=0}
        if _,e:=append(out,f);e!=nil {return .Out_Of_Memory}
    }
    carried: for x in w.skipped {
        path:=strings.trim_suffix(x.path,"/")
        for t in w.touched {
            if path_under(path,t) || path_under(t,path) {continue carried}
        }
        held:=Ignored{strings.clone(x.path,context.temp_allocator),x.rule,x.line}
        if _,e:=append(skipped,held);e!=nil {return .Out_Of_Memory}
    }
    for reported,k in w.touched {
        if slice.contains(w.touched[:k],reported) {continue}
        // Of a path not valid, its first part that is not.
        t:=reported
        for i in 0..<len(t) {
            if t[i]=='/' && i>0 && !path_valid(t[:i]) {t=t[:i];break}
        }
        info,e:=os.lstat(path_join(w.root,t),context.temp_allocator)
        if e!=nil {continue}
        if _,_,hit:=ignore_path(ig,t,info.type==.Directory);hit {continue}
        kind:base.Folder_Entry_Kind=.Other
        #partial switch info.type {
        case .Directory: kind=.Folder
        case .Regular: kind=.File
        }
        if kind==.Other || !path_valid(t) {
            skipped_add(w,skipped,strings.clone(t,context.temp_allocator),kind) or_return
            continue
        }
        #partial switch info.type {
        case .Directory:
            folder_scan(w,ig,t,strings.count(t,"/")+1,out,skipped) or_return
        case .Regular:
            path,made:=strings.clone(t,context.temp_allocator)
            if made!=nil {return .Out_Of_Memory}
            f:=found_of(path,info)
            f.executable=executable_of(w,path,f.executable)
            if _,g:=append(out,f);g!=nil {return .Out_Of_Memory}
        }
    }
    // A path touched inside a touched folder is listed twice.
    slice.sort_by(out[:],proc(a,b:Found) -> bool {return a.path<b.path})
    for k:=1;k<len(out); {
        if out[k].path==out[k-1].path {ordered_remove(out,k);continue}
        k+=1
    }
    return .None
}

@(private)
Hash_Job :: struct {
    w:^Workspace,
    files:[]^Found,
}

// Reads and puts each file, at once (files_parallel).
@(private)
hash_files :: proc(w:^Workspace,files:[]^Found) {
    job:=Hash_Job{w,files}
    run :: proc(job:^Hash_Job,first,last:int,worker:int) {
        buffer,made:=make([]u8,READ_BYTES,context.temp_allocator)
        for k in first..<last {
            f:=job.files[k]
            if made!=nil {f.error=.Out_Of_Memory;continue}
            path:=strings.concatenate({job.w.root,"/",f.path},context.temp_allocator)
            size:u64
            f.address,size,f.error=file_put_buffer(job.w.repo.s,path,buffer)
            if f.error!=.None {continue}
            // A file that changed while it was read is read again next time.
            if size!=f.size {f.racy=true}
            f.size=size
            if info,e:=os.lstat(path,context.temp_allocator);e!=nil || u64(info.size)!=size || time.to_unix_nanoseconds(info.modification_time)!=f.mtime_ns {f.racy=true}
        }
    }
    files_parallel(w,len(files),run,&job)
}

// Files below which a workspace with no worker runs them on the calling
// thread: starting the threads would cost more than they save.
@(private) PARALLEL_MIN :: 64

// Calls procedure over [0,count) one file at a time: on the jobs of the
// workspace's worker when it has one, else of a system of its own from
// PARALLEL_MIN files, else on the calling thread.
@(private)
files_parallel :: proc(
    w:^Workspace,count:int,procedure:proc(data:^$T,first,last:int,worker:int),data:^T,
    threads:=jobs.THREADS_AUTO,
) {
    if count<=0 {return}
    on:=w.options.worker
    own:jobs.Job_System
    if on.system==nil && count>=PARALLEL_MIN &&
       jobs.system_init(&own,{threads=threads,allocator=runtime.heap_allocator()}) {
        on={system=&own,worker=jobs.OWNER}
    }
    defer if on.system==&own {jobs.system_destroy(&own)}
    if on.system==nil {
        procedure(data,0,count,0)
        return
    }
    jobs.parallel_for(on.system,on.worker,count,1,procedure,data)
}

@(private) READ_BYTES :: 1<<20

// Puts the file at path as an object, read once: its address and the bytes put.
file_put :: proc(s:^store.Store,path:string) -> (address:store.Hash,size:u64,error:Error) {
    buffer,made:=make([]u8,READ_BYTES,context.temp_allocator)
    if made!=nil {return {},0,.Out_Of_Memory}
    return file_put_buffer(s,path,buffer)
}

@(private)
file_put_buffer :: proc(s:^store.Store,path:string,buffer:[]u8) -> (address:store.Hash,size:u64,error:Error) {
    file,open_error:=os.open(path)
    if open_error!=nil {return {},0,.Io}
    defer os.close(file)
    p,begin:=store.put_begin(s)
    if begin!=.None {return {},0,store_error(begin)}
    for {
        n,read_error:=os.read(file,buffer)
        if n>0 {
            if e:=store.put_write(&p,buffer[:n]);e!=.None {
                store.put_abandon(&p)
                return {},0,store_error(e)
            }
            size+=u64(n)
        }
        if read_error==.EOF || (n==0 && read_error==nil) {break}
        if read_error!=nil {
            store.put_abandon(&p)
            return {},0,.Io
        }
    }
    a,_,e:=store.put_finish(&p)
    return a,size,store_error(e)
}

@(private)
file_permissions :: proc(executable:bool) -> os.Permissions {
    perm:=os.Permissions_Read_All+{.Write_User}
    if executable {perm+=os.Permissions_Execute_All}
    return perm
}

// Writes bytes at path whole through a temporary file and a rename; durable,
// a power cut after it returns leaves them there, and one before leaves what
// path held.
@(private)
file_replace :: proc(path:string,bytes:[]u8,executable:bool,durable:=false) -> Error {
    temp:=temp_written(path,bytes,executable,durable) or_return
    if !file_rename(temp,path) {
        os.remove(temp)
        return .Io
    }
    if durable {base.folder_sync(path[:strings.last_index_byte(path,'/')])}
    return .None
}

// A temporary file beside path that holds bytes; durable, a power cut leaves them there.
@(private)
temp_written :: proc(path:string,bytes:[]u8,executable:bool,durable:=false) -> (temp:string,error:Error) {
    temp=temp_path(path)
    file,e:=os.open(temp,{.Write,.Create,.Excl},file_permissions(executable))
    if e!=nil {return "",.Io}
    written,we:=os.write(file,bytes)
    whole:=we==nil && written==len(bytes) && (!durable || os.sync(file)==nil)
    os.close(file)
    if whole {return temp,.None}
    os.remove(temp)
    return "",.Io
}

// What came of giving a file a name that no other may have.
@(private)
Rename_Result :: enum u8 {
    Done,
    Taken,
    Unsupported, // the volume has no such rename
    Failed,
}

// Gives from the name to, unless something has it. On a volume that cannot say
// so in one step it is looked at first: a file saved there between the two is
// replaced.
@(private)
rename_new :: proc(w:^Workspace,from,to:string) -> Rename_Result {
    result:Rename_Result
    when ODIN_TEST {result=w.rename_fault[0]}
    if result==.Done {result=file_rename_new(from,to)}
    if result!=.Unsupported {return result}
    if _,e:=os.lstat(to,context.temp_allocator);e!=.Not_Exist {return e==nil?.Taken:.Failed}
    return file_rename(from,to)?.Done:.Failed
}

@(private) TEMP_SUFFIX :: ".kai-tmp"
@(private) OLD_SUFFIX :: ".old"+TEMP_SUFFIX // of the file file_swap took away: it may hold what no commit does

@(private)
temp_path :: proc(path:string,suffix:=TEMP_SUFFIX) -> string {
    id:=random_id([8]u8)
    buffer:[16]u8
    return strings.concatenate({path,".",hex_text(id[:],buffer[:]),suffix},context.temp_allocator)
}

// Puts the file at temp, "" for none, in the place of the one at the path of
// d. That one goes only when the store holds its bytes (disk_recorded), and is
// taken away under a temporary name before it is looked at: what goes is what
// was looked at, whatever a program saves at the path meanwhile. One cut
// midway leaves that name for files_back. Blocked, and temp goes, when what
// is there was saved since the last snapshot; it stays. other: where one of
// two such saves is now, "" when there were not two (file_back).
@(private)
file_swap :: proc(w:^Workspace,d:Diff,temp:string,buffer:[]u8) -> (other:string,error:Error) {
    defer if error!=.None && temp!="" {os.remove(temp)}
    path:=path_join(w.root,d.path)
    when ODIN_TEST {if w.meanwhile[0]!=nil {w.meanwhile[0](w,path,false)}}
    info,e:=os.lstat(path,context.temp_allocator)
    here:=e==nil
    if here && info.type==.Directory {return "",temp==""?.None:.Io}
    if here && info.type!=.Regular {return "",.Blocked}
    old:=temp_path(path,OLD_SUFFIX)
    if here && !file_rename(path,old) {
        if os.exists(path) {return "",.Io}
        here=false
    }
    when ODIN_TEST {if w.meanwhile[0]!=nil {w.meanwhile[0](w,path,true)}}
    if here && !disk_recorded(w,d,buffer,old) {return file_back(w,d,old,buffer),.Blocked}
    if temp!="" && rename_new(w,temp,path)!=.Done {
        _,free:=os.lstat(path,context.temp_allocator)
        if here {other=file_back(w,d,old,buffer)}
        return other,free!=nil?.Io:.Blocked
    }
    if here && os.remove(old)!=nil {return "",.Io}
    return "",.None
}

// Gives the file at old, which file_swap took from the path of d, its name
// again. When another came there meanwhile, it goes if the store holds its
// bytes, else both stay: other is the path it has then, no temporary one. It
// stays at old, for files_back, when nothing is at its name and it does not
// take it.
@(private)
file_back :: proc(w:^Workspace,d:Diff,old:string,buffer:[]u8) -> (other:string) {
    path:=path_join(w.root,d.path)
    if rename_new(w,old,path)==.Done {return ""}
    if _,e:=os.lstat(path,context.temp_allocator);e!=nil {return old}
    if disk_recorded(w,d,buffer,old) {
        os.remove(old)
        return ""
    }
    other=temp_path(d.path,".saved")
    return file_rename(old,path_join(w.root,other))?other:old
}

// Gives back what a file_swap cut midway took from the files of folder: whether
// there was any. others takes the paths file_back gives. stuck: one is still
// under its temporary name and nothing at its own, so the folder lacks a file
// nobody removed.
@(private)
files_back :: proc(w:^Workspace,folder:string,listed:[]base.Folder_Entry,others:^[dynamic]string=nil) -> (any,stuck:bool) {
    buffer:[]u8
    for entry in listed {
        end:=len(entry.name)-len(OLD_SUFFIX)-len(".0123456789abcdef")
        if entry.kind!=.File || end<=0 || !strings.has_suffix(entry.name,OLD_SUFFIX) {continue}
        if buffer==nil {buffer=make([]u8,READ_BYTES,context.temp_allocator)}
        d:=Diff{path=folder==""?entry.name[:end]:strings.concatenate({folder,"/",entry.name[:end]},context.temp_allocator)}
        was,_:=tree_entry(w.repo.s,w.state.tree,d.path)
        d.before.address=was.address
        if w.state.target!={} {
            next,_:=tree_entry(w.repo.s,w.state.target,d.path)
            d.after.address=next.address
        }
        other:=file_back(w,d,path_join(w.root,folder==""?entry.name:strings.concatenate({folder,"/",entry.name},context.temp_allocator)),buffer)
        if other!="" && others!=nil {append(others,other)}
        _,gone:=os.lstat(path_join(w.root,d.path),context.temp_allocator)
        stuck||=gone!=nil
        any=true
    }
    return
}

@(private)
Write_Buffer :: struct {
    scratch:store.Object_Scratch,
    bytes:[READ_BYTES]u8,
}

// Writes the object to path whole, through a temporary file and a rename, so
// one cut midway leaves no part of a file at a path. An empty folder there goes
// first, and one that holds anything is Blocked, as is a file there that d does
// not account for (disk_recorded). A
// sibling workspace's file is cloned when its index says it holds the same
// bytes. A nil index is a fresh export, written in place: never replace
// anything, even on a case-insensitive volume. path's folder is there. durable:
// the file outlives a power cut from the moment it has its name.
@(private)
file_write_object :: proc(w:^Workspace,sibling:^Stat_Index,f:File,path:string,buffer:^Write_Buffer,d:=Diff{},durable:=false,private_file:=false) -> Error {
    synced :: proc(file:^os.File,durable:bool) -> bool {return durable ? os.sync(file)==nil : file_sync(file)}
    address,executable:=f.address,f.kind==.Executable
    temp:=path
    if sibling!=nil {
        temp=temp_path(path)
        if info,e:=os.lstat(path,context.temp_allocator);e==nil && info.type==.Directory && !folder_clear(path) {return .Blocked}
        if !private_file && sibling_clone(w,sibling,f.path,address,executable,temp) {
            clone,e:=os.open(temp,{.Write})
            whole:=e==nil && synced(clone,durable)
            if e==nil {os.close(clone)}
            if whole {
                if _,g:=file_swap(w,d,temp,buffer.bytes[:]);g!=.Io {return g}
            } else {
                os.remove(temp)
            }
        }
    }
    // The empty object is never fetched (see walk_all), so a store may not hold it.
    o:store.Object
    total:u64
    if address!=empty_address() {
        open:store.Error
        o,open=store.object_open(w.repo.s,address,&buffer.scratch)
        if open!=.None {return store_error(open)}
        total=store.object_size(&o)
    }
    defer if address!=empty_address() {store.object_close(&o)}
    if total!=f.size {return .Corrupt}
    permissions:=file_permissions(executable)
    if private_file {permissions&={.Read_User,.Write_User,.Execute_User}}
    file,e:=os.open(temp,{.Write,.Create,.Excl},permissions)
    if e!=nil {return .Io}
    failed:Error
    for at:=u64(0);at<total; {
        n:=min(u64(len(buffer.bytes)),total-at)
        if r:=store.object_read(&o,at,buffer.bytes[:n]);r!=.None {failed=store_error(r);break}
        if written,f:=os.write(file,buffer.bytes[:n]);f!=nil || written!=int(n) {failed=.Io;break}
        at+=n
    }
    if failed==.None && sibling!=nil && !synced(file,durable) {failed=.Io}
    os.close(file)
    if failed==.None && sibling!=nil {
        _,failed=file_swap(w,d,temp,buffer.bytes[:])
        return failed
    }
    if failed!=.None {os.remove(temp)}
    return failed
}

// A private export can seed later exports on volumes with copy-on-write.
// The root is borrowed. The caller keeps the files private until export_seal.
Tree_Export :: struct {
    root:string,
    index:Stat_Index,
}

// A job may keep the source folder, but the workspace can replace its
// index on the next snapshot. Freeze only the metadata needed for clones.
export_source :: proc(root:string,index:^Stat_Index,allocator:=context.allocator) -> (out:Tree_Export) {
    if root=="" || index==nil || len(index.rows)==0 {return}
    out.index.rows=make([dynamic]Stat_Row,allocator)
    out.index.pool=make([dynamic]u8,allocator)
    if _,e:=append(&out.index.rows,..index.rows[:]);e!=nil {export_free(&out);return}
    if _,e:=append(&out.index.pool,..index.pool[:]);e!=nil {export_free(&out);return}
    out.root=root
    return
}

// Called at most once for objects the export could neither clone nor read
// locally, including objects with only some chunks here.
Export_Fetch :: struct {
    procedure:proc(data:rawptr,addresses:[]store.Hash) -> Error,
    data:rawptr,
}

export_free :: proc(out:^Tree_Export) {
    delete(out.index.rows)
    delete(out.index.pool)
    out^={}
}

// Before exposing a private build, keep only settled files eligible for cloning.
export_seal :: proc(out:^Tree_Export) {
    now:=time.now()._nsec
    for &row in out.index.rows {
        stat_settle(&row,now)
    }
}

// Files held outside a revision, for example a document still open in an
// editor. The caller freezes the bytes before handing them to the exporter.
Overlay_File :: struct {
    path:string,
    data:[]u8,
    removed:bool,
}

// A detached workspace is a private directory, not a working commit. Its
// base is the exact revision, even when another workspace rewrites the same
// commit. No operation, branch, device head or workspace ref is written.
// The caller owns the directory (also on error) and may edit it on success.
workspace_detach :: proc(
    s:^store.Store,revision:Revision,root:string,overlay:[]Overlay_File=nil,
    obliterated:[]store.Hash=nil,stop:^bool=nil,previous:^Tree_Export=nil,
    record:^Tree_Export=nil,fetch:=Export_Fetch{},only:[]string=nil,exclude:[]string=nil,
) -> (error:Error) {
    if s==nil || revision=={} || len(overlay)>0 && record!=nil {return .Invalid_Argument}
    if stop!=nil && sync.atomic_load(stop) {return .Unreachable}
    seen:=make(map[string]bool,context.temp_allocator)
    for f in overlay {
        if !export_path(f.path) || f.removed && len(f.data)>0 {return .Invalid_Argument}
        key:=strings.to_lower(f.path,context.temp_allocator)
        if key in seen {return .Invalid_Argument}
        seen[key]=true
    }
    index:=store.read_index(s)
    commit:=commit_get(&index,revision,context.temp_allocator) or_return
    tree_export(s,commit.tree,root,obliterated,stop,previous,record,
                fetch=fetch,only=only,exclude=exclude) or_return
    w:=Workspace{root=root}
    for f in overlay {
        if stop!=nil && sync.atomic_load(stop) {return .Unreachable}
        if !only_holds(only,f.path,exclude) {continue}
        path:=path_join(root,f.path)
        if f.removed {
            if e:=os.remove(path);e!=nil && e!=.Not_Exist {return .Io}
            continue
        }
        folder_make(&w,f.path) or_return
        if os.write_entire_file(path,f.data)!=nil {return .Io}
    }
    return .None
}

@(private)
export_path :: proc(path:string) -> bool {
    return path_valid(path) && !structural(path)
}

// Writes selected files into an empty private directory. Exclusions take
// precedence, including an explicit exclusion of .kaiignore.
// No repository, locks or refs are made. The caller owns the directory even
// on failure and removes it after use.
tree_export :: proc(
    s:^store.Store,tree:store.Hash,root:string,obliterated:[]store.Hash=nil,stop:^bool=nil,
    previous:^Tree_Export=nil,record:^Tree_Export=nil,allocator:=context.allocator,
    fetch:=Export_Fetch{},only:[]string=nil,exclude:[]string=nil,
) -> (error:Error) {
    if record!=nil && (record.root!="" || record==previous) {return .Invalid_Argument}
    defer if error!=.None && record!=nil {export_free(record)}
    if s==nil || root=="" || tree=={} {return .Invalid_Argument}
    for list in ([][]string{only,exclude}) {
        for path in list {if !export_path(path) {return .Invalid_Argument}}
    }
    if stop!=nil && sync.atomic_load(stop) {return .Unreachable}
    info,e:=os.lstat(root,context.temp_allocator)
    if e!=nil || info.type!=.Directory {return .Invalid_Argument}
    entries,read:=os.read_all_directory_by_path(root,context.temp_allocator)
    if read!=nil || len(entries)!=0 {return .Invalid_Argument}
    index:=store.read_index(s)
    files:=make([dynamic]File,context.temp_allocator)
    walk:=Files_Walk{s=&index,out=&files,allocator=context.temp_allocator,only=only,exclude=exclude}
    files_walk(&walk,tree,nil,"",0) or_return
    for f in files {
        if !export_path(f.path) || f.kind==.Conflict {return .Invalid_Argument}
        if hash_listed(obliterated,f.address) {return .Missing}
    }
    w:=Workspace{root=root,repo={s=&index}}
    if previous!=nil {w.options.sibling=previous.root}
    // A tree walks a/x before a-b. The stat index is searched by whole path.
    if record!=nil {
        slice.sort_by(files[:],proc(a,b:File) -> bool {return a.path<b.path})
        record.root=root
        record.index.rows=make([dynamic]Stat_Row,allocator)
        record.index.pool=make([dynamic]u8,allocator)
    }
    folder:=""
    for f in files {
        if stop!=nil && sync.atomic_load(stop) {return .Unreachable}
        if at:=strings.last_index_byte(f.path,'/');at>=0 && f.path[:at]!=folder {
            folder_make(&w,f.path) or_return
            folder=f.path[:at]
        }
        if record!=nil {
            index:=&record.index
            row:=Stat_Row{address=f.address,size=f.size,path_at=u32(len(index.pool)),
                path_len=u16(len(f.path)),flags=STAT_RACY}
            if f.kind==.Executable {row.flags|=STAT_EXECUTABLE}
            if _,pe:=append(&index.pool,f.path);pe!=nil {return .Out_Of_Memory}
            if _,re:=append(&index.rows,row);re!=nil {return .Out_Of_Memory}
        }
    }
    errors,ee:=make([]Error,len(files),context.temp_allocator)
    if ee!=nil {return .Out_Of_Memory}
    if len(files)==0 {return .None}
    // Each worker reuses 1.5 MiB of scratch across both passes.
    threads:=0
    if len(files)>=PARALLEL_MIN {threads=clamp(os.get_processor_core_count()-1,0,7)}
    buffers,be:=make([]Write_Buffer,threads+1,context.temp_allocator)
    if be!=nil {return .Out_Of_Memory}
    job:=Export_Job{&w,files[:],previous,stop,errors,buffers}
    files_parallel(&w,len(files),export_run,&job,threads)
    missing:=make([dynamic]store.Hash,context.temp_allocator)
    for result,i in errors {
        if result==.Missing && fetch.procedure!=nil {
            files[len(missing)]=files[i]
            if _,e:=append(&missing,files[i].address);e!=nil {return .Out_Of_Memory}
        } else {result or_return}
    }
    if len(missing)>0 {
        if stop!=nil && sync.atomic_load(stop) {return .Unreachable}
        fetch.procedure(fetch.data,missing[:]) or_return
        job.previous=nil
        // The fetch callback ran outside Kai. Recheck the destination folders.
        for f in files[:len(missing)] {
            if stop!=nil && sync.atomic_load(stop) {return .Unreachable}
            folder_make(&w,f.path) or_return
        }
        files_parallel(&w,len(missing),export_run,&job,threads)
        for result in errors[:len(missing)] {result or_return}
    }
    if record!=nil {
        for &row in record.index.rows {
            if stop!=nil && sync.atomic_load(stop) {return .Unreachable}
            path:=path_join(root,stat_path(&record.index,row))
            info,e:=os.lstat(path,context.temp_allocator)
            if e!=nil || info.type!=.Regular || u64(info.size)!=row.size {return .Io}
            row.mtime_ns=time.to_unix_nanoseconds(info.modification_time)
            row.inode=file_inode(info)
        }
    }
    return .None
}

@(private)
Export_Job :: struct {
    w:^Workspace,
    files:[]File,
    previous:^Tree_Export,
    stop:^bool,
    errors:[]Error,
    buffers:[]Write_Buffer,
}

@(private)
export_run :: proc(job:^Export_Job,first,last,worker:int) {
    buffer:=&job.buffers[worker]
    for i in first..<last {
        if job.stop!=nil && sync.atomic_load(job.stop) {job.errors[i]=.Unreachable;return}
        f:=job.files[i]
        path,e:=path_join(job.w.root,f.path)
        if e!=nil {job.errors[i]=.Out_Of_Memory;return}
        if job.previous!=nil && sibling_clone(job.w,&job.previous.index,f.path,f.address,
                                             f.kind==.Executable,path) {continue}
        job.errors[i]=file_write_object(job.w,nil,f,path,buffer)
    }
}

// The stat index the sibling workspace last saved, when it is one of this repository.
@(private)
sibling_index :: proc(w:^Workspace,index:^Stat_Index) -> bool {
    if w.options.sibling=="" {return false}
    head,ok:=state_head_of(w.options.sibling)
    if !ok || head.repo!=w.repo.id || head.id==w.repo.workspace || head.target!={} {return false}
    index.rows=make([dynamic]Stat_Row,context.temp_allocator)
    index.pool=make([dynamic]u8,context.temp_allocator)
    return index_read(w.repo.s,w.repo.namespace,head.id,index)
}

// Clones the file at relative of the sibling workspace into temp when the
// sibling's index row says it holds address, settled, and the file still has
// the row's size, time and inode: its bytes are not read.
@(private)
sibling_clone :: proc(w:^Workspace,sibling:^Stat_Index,relative:string,address:store.Hash,executable:bool,temp:string) -> bool {
    row,known:=stat_find(sibling,relative)
    if !known || row.address!=address || row.flags&(STAT_RACY|STAT_ABSENT)!=0 || (row.flags&STAT_EXECUTABLE!=0)!=executable {return false}
    if root,e:=os.lstat(w.options.sibling,context.temp_allocator);e!=nil || root.type!=.Directory {return false}
    if at:=strings.last_index_byte(relative,'/');at>=0 {
        source:=Workspace{root=w.options.sibling}
        if safe,e:=folders_safe(&source,relative[:at]);e!=.None || !safe {return false}
    }
    path:=strings.concatenate({w.options.sibling,"/",relative},context.temp_allocator)
    unchanged :: proc(path:string,row:^Stat_Row,executable:bool) -> bool {
        info,e:=os.lstat(path,context.temp_allocator)
        return e==nil && info.type==.Regular && u64(info.size)==row.size &&
            time.to_unix_nanoseconds(info.modification_time)==row.mtime_ns &&
            file_inode(info)==row.inode && (info.mode&os.Permissions_Execute_All!={})==executable
    }
    if !unchanged(path,row,executable) || !base.file_clone(path,temp,file_permissions(executable)) {return false}
    // A writer can finish between the first stat and the copy-on-write snapshot.
    if unchanged(path,row,executable) {
        // FICLONE copies data only. Keep the original modification time so
        // a clean clone can immediately seed the next workspace.
        when ODIN_OS==.Linux {
            stamp:=time.unix(0,row.mtime_ns)
            _=os.change_times(temp,stamp,stamp)
        }
        return true
    }
    os.remove(temp)
    return false
}

// Settles a checkout that did not end, writing nothing: the files came from
// the target where they hold what it does and from the tree before it
// elsewhere, so what they hold besides is an edit for the snapshot that
// follows, which goes on with the rest. The conflicts it wrote become the
// state's, and what it left half written goes, with its temporary files.
@(private)
recover :: proc(w:^Workspace) -> Error {
    if w.state.target=={} {return .None}
    plan:=checkout_plan(w,w.state.target) or_return
    st:=w.state
    st.target={}
    st.conflicts=slice.clone_to_dynamic(w.state.conflicts[:],context.temp_allocator)
    content:=make([dynamic]u8,context.temp_allocator)
    buffer,made:=make([]u8,READ_BYTES,context.temp_allocator)
    if made!=nil {return .Out_Of_Memory}
    came:=make(map[string]File,context.temp_allocator) // the paths of the target already on disk; no address: none is there
    // Gives back in the folder of path what was taken away, and removes what was being written;
    // above: that of the call before it.
    folder_settle :: proc(w:^Workspace,path:string,above:^string) {
        folder:=path[:max(strings.last_index_byte(path,'/'),0)]
        if folder==above^ {return}
        above^=folder
        if _,_,unsafe:=checkout_safe(w,path);unsafe!=.None {return}
        listed,_:=base.folder_list(folder==""?w.root:path_join(w.root,folder),context.temp_allocator)
        files_back(w,folder,listed)
        for entry in listed {
            if entry.kind==.File && strings.has_suffix(entry.name,TEMP_SUFFIX) && !strings.has_suffix(entry.name,OLD_SUFFIX) {os.remove(path_join(w.root,path_join(folder,entry.name)))}
        }
    }
    above:="\x00"
    for d,k in plan.changes {
        if !plan.left[k] && !plan.absent[k] {folder_settle(w,d.path,&above)}
    }
    // A file absent on purpose may have been coming to disk (workspace_hydrate).
    above="\x00"
    for row in w.index.rows {
        if row.flags&STAT_ABSENT!=0 {folder_settle(w,stat_path(&w.index,row),&above)}
    }
    for d,k in plan.changes {
        if plan.left[k] {
            came[d.path]=d.after
            continue
        }
        if plan.absent[k] {continue}
        found,here,_:=checkout_safe(w,d.path)
        here&&=found!=.Directory
        wanted,conflict:=d.after,Materialized{}
        if d.after.kind==.Conflict {
            conflict={path=d.path,conflict=d.after.address}
            if _,has:=conflict_materialize(&w.repo.merger,d.after.address,d.path,&content) or_return;has {
                put:store.Error
                if conflict.written,put=store.put(w.repo.s,content[:]);put!=.None {return store_error(put)}
            }
            wanted.address=conflict.written
        } else if hash_listed(w.obliterated,d.after.address) {
            wanted={}
        } else if here {
            // A power cut leaves a file whose bytes had not reached the disk empty or short.
            info,e:=os.lstat(path_join(w.root,d.path),context.temp_allocator)
            if d.before.address=={} || e==nil && info.size==0 {
                if file_cut_remove(w,d.path,d.after.address,buffer) or_return {
                    came[d.path]={}
                    continue
                }
            }
        }
        holds:store.Hash
        if here && found==.Regular {holds,_=disk_address(path_join(w.root,d.path),buffer)}
        if here!=(wanted.address!={}) || holds!=wanted.address {continue}
        came[d.path]=d.after.kind==.Conflict?d.after:wanted
        conflict_stage(&st,d.path,conflict) or_return
    }
    files:=make([dynamic]File,context.temp_allocator)
    tree_files(w.repo.s,w.state.tree,&files,context.temp_allocator) or_return
    mixed:=make([dynamic]File,0,len(files)+len(came),context.temp_allocator)
    for f in files {
        if f.path not_in came {append(&mixed,f)}
    }
    for path,f in came {
        if f.address=={} {continue}
        entry:=f
        entry.path=path
        append(&mixed,entry)
    }
    slice.sort_by(mixed[:],proc(a,b:File) -> bool {return a.path<b.path})
    // Names that differ only in case, half renamed, make no tree: the one before stands for all.
    #partial switch tree,e:=tree_build(w.repo.s,mixed[:]);e {
    case .None: st.tree=tree
    case .Invalid_Argument:
    case: return e
    }
    state_save(w,&st) or_return
    state_commit(w,&st) or_return
    w.touch=.Full_Scan
    return .None
}

// Removes the file at relative when it holds only the beginning of the object
// at address, read into buffer half and half: whether it did.
@(private)
file_cut_remove :: proc(w:^Workspace,relative:string,address:store.Hash,buffer:[]u8) -> (removed:bool,error:Error) {
    if found,here,_:=checkout_safe(w,relative);!here || found!=.Regular {return}
    o,open:=store.object_open(w.repo.s,address)
    if open!=.None {return}
    defer store.object_close(&o)
    path:=path_join(w.root,relative)
    old:=temp_path(path,OLD_SUFFIX) // as file_swap takes it
    begins :: proc(path:string,o:^store.Object,buffer:[]u8) -> (cut:bool,error:Error) {
        file,e:=os.open(path)
        if e!=nil {return false,.Io}
        defer os.close(file)
        ours,theirs:=buffer[:len(buffer)/2],buffer[len(buffer)/2:]
        at:=u64(0)
        for {
            n,read:=os.read(file,ours)
            if read==.EOF || (n==0 && read==nil) {return at<store.object_size(o),.None}
            if read!=nil {return false,.Io}
            if at+u64(n)>=store.object_size(o) || store.object_read(o,at,theirs[:n])!=.None || !slice.equal(ours[:n],theirs[:n]) {return false,.None}
            at+=u64(n)
        }
    }
    if !file_rename(path,old) {return false,.Io}
    cut:=begins(old,&o,buffer) or_else false
    if !cut {
        file_back(w,{path=relative},old,buffer)
        return
    }
    return true,os.remove(old)==nil?.None:.Io
}

// Gives st the conflict m a checkout wrote at path, in place of the one it
// held there: none when m holds none.
@(private)
conflict_stage :: proc(st:^Workspace_State,path:string,m:Materialized={}) -> Error {
    for x,i in st.conflicts {
        if x.path!=path {continue}
        ordered_remove(&st.conflicts,i)
        break
    }
    if m.conflict=={} {return .None}
    if _,e:=append(&st.conflicts,m);e!=nil {return .Out_Of_Memory}
    return .None
}

// What a checkout goes through.
@(private)
Checkout_Plan :: struct {
    changes:[dynamic]Diff,      // from the tree on disk to the target
    lists:[2]Ignore,            // of the tree on disk and of the target, each whole
    left:[]bool,                // of each change: a list leaves its path out
    absent:[]bool,              // of each change: a file outside the workspace's only that is not on disk, which stays so
    rows:[dynamic]Index_Update, // what the absent entries leave in the index, over what the files do
}

// The plan of a checkout of w to target, in the temp allocator, with forced:
// changes of paths the trees hold alike, sorted by path (workspace_hydrate).
@(private)
checkout_plan :: proc(w:^Workspace,target:store.Hash,forced:[]Diff=nil) -> (plan:Checkout_Plan,error:Error) {
    plan.changes=make([dynamic]Diff,context.temp_allocator)
    plan.rows=make([dynamic]Index_Update,context.temp_allocator)
    tree_diff(w.repo.s,w.state.tree,target,&plan.changes,context.temp_allocator) or_return
    if len(forced)>0 {
        append(&plan.changes,..forced)
        slice.stable_sort_by(plan.changes[:],proc(a,b:Diff) -> bool {return a.path<b.path})
    }
    for &l,k in plan.lists {
        l={rules=make([dynamic]Ignore_Rule,context.temp_allocator),checkouts=w.options.checkouts,
           private_lists=make([dynamic]Private_Rules,context.temp_allocator)}
        ignore_of_tree(&l,w.repo.s,k==0?w.state.tree:target) or_return
    }
    disk,valid:=private_load(w.root)
    if !valid {return plan,disk.error}
    if _,e:=append(&plan.lists[0].private_lists,disk);e!=nil {return plan,.Out_Of_Memory}
    made:runtime.Allocator_Error
    if plan.left,made=make([]bool,len(plan.changes),context.temp_allocator);made!=nil {return plan,.Out_Of_Memory}
    if plan.absent,made=make([]bool,len(plan.changes),context.temp_allocator);made!=nil {return plan,.Out_Of_Memory}
    for d,k in plan.changes {
        _,_,plan.left[k]=ignored_either(&plan.lists,d.path)
        if plan.left[k] || d.after.address=={} || d.after.kind==.Conflict || only_holds(w.state.only[:],d.path) {continue}
        // One asked for by its path comes to disk whatever the list says.
        if _,asked:=slice.binary_search_by(forced,d.path,proc(f:Diff,path:string) -> slice.Ordering {return slice.cmp(f.path,path)});asked {continue}
        row,known:=stat_find(&w.index,d.path)
        plan.absent[k]=!known || row.flags&STAT_ABSENT!=0
    }
    return
}

// Whether either list leaves path out (ignore_path).
@(private)
ignored_either :: proc(lists:^[2]Ignore,path:string,folder:=false) -> (rule:string,line:int,hit:bool) {
    for &l in lists {
        if rule,line,hit=ignore_path(&l,path,folder);hit {return}
    }
    return
}

// What stands on disk where the plan writes a file and no commit holds, so a
// checkout neither removes nor follows it: a folder with anything but what the
// index knows, litter and empty folders, or a link or special file at the
// path or on its way. It is said with what to do; "" when there is none. Each
// folder is listed once, and a path looked at only where one that is no file is.
@(private)
checkout_blocked :: proc(w:^Workspace,plan:^Checkout_Plan) -> (why:string,error:Error) {
    above,others:="\x00",false
    for d,k in plan.changes {
        if plan.left[k] || plan.absent[k] || d.after.address=={} {continue}
        at:=strings.last_index_byte(d.path,'/')
        if here:=at<0?"":d.path[:at];here!=above {
            above,others=here,false
            for i in 1..=len(here) {
                if i<len(here) && here[i]!='/' {continue}
                info,e:=os.lstat(path_join(w.root,here[:i]),context.temp_allocator)
                if e!=nil {break}
                if info.type==.Directory {continue}
                if info.type!=.Regular {return blocked_other(d.path,here[:i]),.None}
                break
            }
            listed,_:=base.folder_list(here==""?w.root:path_join(w.root,here),context.temp_allocator)
            for entry in listed {others||=entry.kind!=.File}
        }
        if !others {continue}
        info,e:=os.lstat(path_join(w.root,d.path),context.temp_allocator)
        if e!=nil || info.type==.Regular {continue}
        if info.type!=.Directory {return blocked_other(d.path,d.path),.None}
        held,inside:=folder_holds(w,&plan.lists,d.path,strings.count(d.path,"/")+1) or_return
        if !inside {continue}
        rule:=held.line>0?fmt.tprintf("%s line %d: %s",IGNORE_FILE,held.line,held.rule):held.rule
        return fmt.tprintf("the commit puts a file at %s, where a folder holds %s, which this project does not version (%s): move the folder out of the way",d.path,held.path,rule),.None
    }
    return
}

@(private)
blocked_other :: proc(path,other:string) -> string {
    return fmt.tprintf("the commit puts a file at %s, where %s is a link or a special file, which Kai does not version: move %s out of the way",path,other,other)
}

// The first thing under folder that a checkout does not remove, with why.
@(private)
folder_holds :: proc(w:^Workspace,lists:^[2]Ignore,folder:string,depth:int) -> (held:Ignored,inside:bool,error:Error) {
    if depth>DEPTH_MAX {return {},false,.Too_Large}
    listed,e:=base.folder_list(path_join(w.root,folder),context.temp_allocator)
    if e!=nil {return {},false,.Io}
    for entry in listed {
        path:=strings.concatenate({folder,"/",entry.name},context.temp_allocator)
        if entry.kind==.File && litter(entry.name) {continue}
        if rule,line,hit:=ignored_either(lists,path,entry.kind==.Folder);hit {return {path,rule,line},true,.None}
        switch entry.kind {
        case .Folder:
            held,inside=folder_holds(w,lists,path,depth+1) or_return
            if inside {return}
        case .File:
            if !path_valid(path) {return {path,NAME_REFUSED,0},true,.None}
            if row,known:=stat_find(&w.index,path);!known || row.flags&STAT_ABSENT!=0 {return {path,"it was saved after the last snapshot",0},true,.None}
        case .Other: return {path,"a link or a special file",0},true,.None
        }
    }
    return
}

// Removes the folder at path when all it holds is litter and such folders;
// false, and it stays, when it holds anything else.
@(private)
folder_clear :: proc(path:string) -> bool {
    listed,e:=base.folder_list(path,context.temp_allocator)
    if e!=nil {return false}
    for entry in listed {
        if entry.kind!=.Folder && !(entry.kind==.File && litter(entry.name)) || strings.has_suffix(entry.name,OLD_SUFFIX) {return false}
    }
    for entry in listed {
        inner:=path_join(path,entry.name)
        if entry.kind==.Folder?!folder_clear(inner):os.remove(inner)!=nil {return false}
    }
    return os.remove(path)==nil
}

// Whether the files of tree can take the place of those on disk, asked before
// an operation gives the workspace that tree: Blocked, with nothing recorded
// or changed, when something no commit holds is in the way. A workspace whose
// files already wait takes any operation: its files wait on.
@(private)
workspace_fits :: proc(r:^Repo,tree:store.Hash) -> Error {
    w:=container_of(r,Workspace,"repo")
    if repo_working(r)=={} || tree==w.state.tree {return .None}
    working:=commit_get(r.s,repo_working(r),context.temp_allocator) or_return
    if working.tree!=w.state.tree {return .None}
    plan:=checkout_plan(w,tree) or_return
    return checkout_fits(w,&plan)
}

// Blocked when something in the way of the plan stays (checkout_blocked), which obstacle then names.
@(private)
checkout_fits :: proc(w:^Workspace,plan:^Checkout_Plan) -> Error {
    why:=checkout_blocked(w,plan) or_return
    if why=="" {return .None}
    text_set(w,&w.obstacle,why) or_return
    return .Blocked
}

@(private)
text_set :: proc(w:^Workspace,held:^string,text:string) -> Error {
    cloned,e:=strings.clone(text,w.allocator)
    if e!=nil {return .Out_Of_Memory}
    delete(held^,w.allocator)
    held^=cloned
    return .None
}

// Checks out tree. What came to stand in the way once the writing began is
// recorded and merged by a snapshot, which goes on with the rest: Blocked only
// when that one waits too.
@(private)
workspace_write :: proc(w:^Workspace,tree:store.Hash) -> Error {
    e:=checkout(w,tree)
    if e!=.Blocked || w.state.target=={} {return e}
    workspace_snapshot(w) or_return
    return w.waiting==""?.None:.Blocked
}

// Writes the files that differ from the tree on disk to target: the target is
// saved first, so the next snapshot goes on from a cut midway (recover). A path the list of
// either tree leaves out is neither written nor removed, and the index
// forgets it: what one of them ignores is this machine's, whichever way the
// switch goes. Blocked, with nothing written or removed, when a file would
// take the place of a folder that holds such a path (checkout_blocked). The
// conflicts it writes are staged and become the state's only once it is
// saved: one cut midway leaves the state in memory as on disk. Removals go
// first, so what stands where a folder did finds it gone, then the conflicts,
// the folders of the files written, and the files at once.
@(private)
checkout :: proc(w:^Workspace,target:store.Hash,forced:[]Diff=nil,rows:[]Index_Update=nil) -> (error:Error) {
    plan:=checkout_plan(w,target,forced) or_return
    append(&plan.rows,..rows)
    changes:=plan.changes
    checkout_fits(w,&plan) or_return
    staged:=w.state
    staged.target=target
    staged.conflicts=slice.clone_to_dynamic(w.state.conflicts[:],context.temp_allocator)
    state_save(w,&staged) or_return
    w.state.target=target
    content:=make([dynamic]u8,context.temp_allocator)
    buffer,be:=make([]u8,READ_BYTES,context.temp_allocator)
    if be!=nil {return .Out_Of_Memory}
    sibling:Stat_Index
    sibling_index(w,&sibling)
    job:=Checkout_Job{w=w,sibling=&sibling,changes=changes[:],durable=len(forced)>0}
    for p in w.left {delete(p,w.allocator)}
    clear(&w.left)
    // One per change, in the order of the paths; a change that leaves no row keeps its path empty.
    updates,ue:=make([]Index_Update,len(changes),context.temp_allocator)
    writes:=make([dynamic]int,context.temp_allocator)
    conflicts:=make([dynamic]int,context.temp_allocator)
    if ue!=nil {return .Out_Of_Memory}
    job.updates=updates
    relisted:=false // the list is among the changes
    for d,k in changes {
        path:=path_join(w.root,d.path)
        conflict_stage(&staged,d.path) or_return // what this path held is replaced
        address:=d.after.address
        relisted||=d.path==IGNORE_FILE || d.path==PRIVATE_FILE
        // A file removed for good is no file to write: it goes as a removal does.
        if address!={} && d.after.kind!=.Conflict && hash_listed(w.obliterated,address) {
            address={}
            if !plan.left[k] {
                left,f:=strings.clone(d.path,w.allocator)
                if f!=nil {return .Out_Of_Memory}
                if _,g:=append(&w.left,left);g!=nil {
                    delete(left,w.allocator)
                    return .Out_Of_Memory
                }
            }
        }
        if plan.left[k] {
            updates[k]={path=d.path,remove=true}
            continue
        }
        if plan.absent[k] {
            updates[k]={path=d.path,row={address=address,size=d.after.size,flags=STAT_ABSENT|(d.after.kind==.Executable?STAT_EXECUTABLE:0)}}
            continue
        }
        if address!={} {
            if _,e:=append(d.after.kind==.Conflict?&conflicts:&writes,k);e!=nil {return .Out_Of_Memory}
            continue
        }
        checkout_cut(&job) or_return
        checkout_safe(w,d.path) or_return
        other,e:=file_swap(w,d,"",buffer)
        if e==.Blocked {return obstacle_saved(w,d.path,other)}
        if e!=.None {return e}
        updates[k]={path=d.path,remove=true}
        folders_prune(w,d.path)
    }
    for k in conflicts {
        d:=changes[k]
        path:=path_join(w.root,d.path)
        checkout_cut(&job) or_return
        found,here:=checkout_safe(w,d.path) or_return
        if here && found==.Directory && !folder_clear(path) {return obstacle_saved(w,d.path)}
        kind,has:=conflict_materialize(&w.repo.merger,d.after.address,d.path,&content) or_return
        m:=Materialized{path=d.path,conflict=d.after.address}
        temp:=""
        if has {
            folder_make(w,d.path) or_return
            temp=temp_written(path,content[:],kind==.Executable,durable=true) or_return
        }
        other,e:=file_swap(w,d,temp,buffer)
        if e==.Blocked {return obstacle_saved(w,d.path,other)}
        if e!=.None {return e}
        updates[k]={path=d.path,remove=true}
        if has {
            base.folder_sync(path[:strings.last_index_byte(path,'/')])
            put,f:=store.put(w.repo.s,content[:])
            if f!=.None {return store_error(f)}
            m.written=put
        }
        conflict_stage(&staged,d.path,m) or_return
    }
    // Files of one folder follow each other: each folder is checked and made once.
    folder:=""
    for k,n in writes {
        relative:=changes[k].path
        at:=strings.last_index_byte(relative,'/')
        if n>0 && at>=0 && relative[:at]==folder {continue}
        folder_make(w,relative) or_return
        folder=at>=0?relative[:at]:""
    }
    job.writes=writes[:]
    errors,ee:=make([]Error,len(writes),context.temp_allocator)
    if ee!=nil {return .Out_Of_Memory}
    job.errors=errors
    files_parallel(w,len(writes),checkout_run,&job)
    for e,n in errors {
        if e==.Blocked {obstacle_saved(w,changes[writes[n]].path) or_return}
        e or_return
    }
    rows_listed(w,changes[:],writes[:],updates) or_return
    settled:=updates_over(updates,plan.rows[:]) or_return
    updates_settle(settled,time.now()._nsec)
    index_merge(&w.index,settled) or_return
    // Another list may take back in what no row knows: the next snapshot reads the folder whole.
    if relisted {w.touch=.Full_Scan}
    staged.tree,staged.target,staged.op=target,{},w.repo.op
    index_save(w,&w.index) or_return
    // Until the state is saved the target stands, so files a power cut left empty are told (recover).
    if !files_sync(w.root,folders_changed(changes[:]) or_return) {return .Io}
    state_save(w,&staged) or_return
    text_set(w,&w.waiting,"") or_return
    return state_commit(w,&staged)
}

// The folders, from the root and each once, whose names changes of files in
// them may have changed, "" the root, in the temp allocator.
@(private)
folders_changed :: proc(changes:[]Diff) -> (folders:[]string,error:Error) {
    out:=make([dynamic]string,context.temp_allocator)
    seen:=make(map[string]struct{},context.temp_allocator)
    for d in changes {
        folder:=d.path
        for folder!="" {
            folder=folder[:max(strings.last_index_byte(folder,'/'),0)]
            if folder in seen {break}
            seen[folder]={}
            if _,e:=append(&out,folder);e!=nil {return nil,.Out_Of_Memory}
        }
    }
    slice.sort(out[:])
    return out[:],.None
}

// The files of a checkout that it writes at once.
@(private)
Checkout_Job :: struct {
    w:^Workspace,
    sibling:^Stat_Index,
    changes:[]Diff,
    writes:[]int,           // the changes that write a file
    errors:[]Error,         // of each write
    updates:[]Index_Update, // of each change
    count:int,              // atomic: files begun, for cut_after
    failed:bool,            // atomic: a write failed, those not begun are left
    durable:bool,           // no target tells the files of this one after a cut: each reaches the disk before its name
}

@(private)
checkout_run :: proc(job:^Checkout_Job,first,last:int,worker:int) {
    buffer,made:=new(Write_Buffer,context.temp_allocator)
    for n in first..<last {
        if sync.atomic_load(&job.failed) {return}
        job.errors[n]=made!=nil?.Out_Of_Memory:checkout_write(job,job.writes[n],buffer)
        if job.errors[n]!=.None {sync.atomic_store(&job.failed,true)}
    }
}

@(private)
checkout_write :: proc(job:^Checkout_Job,k:int,buffer:^Write_Buffer) -> Error {
    checkout_cut(job) or_return
    w,d:=job.w,job.changes[k]
    path:=path_join(w.root,d.path)
    file:=d.after
    file.path=d.path
    return file_write_object(w,job.sibling,file,path,buffer,d,job.durable)
}

// The rows of the files a checkout wrote, from one listing of each of their
// folders rather than a call per file.
@(private)
rows_listed :: proc(w:^Workspace,changes:[]Diff,writes:[]int,updates:[]Index_Update) -> Error {
    listed:=make(map[string]base.Folder_Entry,allocator=context.temp_allocator)
    folder:=""
    for k,n in writes {
        d:=changes[k]
        at:=strings.last_index_byte(d.path,'/')
        here:=at>=0?d.path[:at]:""
        if n==0 || here!=folder {
            folder=here
            clear(&listed)
            entries,e:=base.folder_list(folder==""?w.root:path_join(w.root,folder),context.temp_allocator)
            if e!=nil {return .Io}
            for entry in entries {
                if _,f:=map_insert(&listed,entry.name,entry);f!=nil {return .Out_Of_Memory}
            }
        }
        entry,found:=listed[d.path[at+1:]]
        if !found {
            // A name the listing spells otherwise, as a volume that folds case does.
            info,e:=os.lstat(path_join(w.root,d.path),context.temp_allocator)
            if e!=nil {return .Io}
            entry=base.Folder_Entry{kind=info.type==.Regular?.File:.Other,size=u64(max(info.size,0)),modified=time.to_unix_nanoseconds(info.modification_time),inode=file_inode(info)}
        }
        if entry.kind!=.File {return .Io}
        row:=Stat_Row{size=entry.size,mtime_ns=entry.modified,inode=entry.inode,address=d.after.address,flags=STAT_RACY}
        if d.after.kind==.Executable {row.flags|=STAT_EXECUTABLE}
        updates[k]={path=d.path,row=row}
    }
    return .None
}

// Io once a checkout began as many files as a test cuts it after.
@(private)
checkout_cut :: proc(job:^Checkout_Job) -> Error {
    when ODIN_TEST {
        cut:=job.w.cut_after[0]
        if cut>0 && sync.atomic_add(&job.count,1)>=cut {return .Io}
    }
    return .None
}

// Whether what is at the path of d may go: nothing or a folder, which is
// no file's to lose, or a file whose bytes the store holds, as the index, a
// side of d or a conflict written there says. What was saved since the last
// snapshot is none of them. It reads the file into buffer when its row does
// not answer. at: where the file is now, "" for that path.
@(private)
disk_recorded :: proc(w:^Workspace,d:Diff,buffer:[]u8,at:="") -> bool {
    path:=at!=""?at:path_join(w.root,d.path)
    info,e:=os.lstat(path,context.temp_allocator)
    if e!=nil || info.type==.Directory {return true}
    if info.type!=.Regular {return false}
    f:=found_of(d.path,info)
    f.executable=executable_of(w,d.path,f.executable)
    if _,same:=stat_cached(&w.index,f.path,f.size,f.mtime_ns,f.inode,f.executable);same {return true}
    address,read:=disk_address(path,buffer)
    if !read {return false}
    // A program may write on into the file it has open.
    if still,se:=os.lstat(path,context.temp_allocator);se!=nil || still.size!=info.size || still.modification_time!=info.modification_time {return false}
    if address==d.before.address || address==d.after.address {return true}
    for m in w.state.conflicts {
        if m.path==d.path && m.written==address {return true}
    }
    row,known:=stat_find(&w.index,d.path)
    return known && row.address==address
}

// The address of the file at path, read through buffer.
@(private)
disk_address :: proc(path:string,buffer:[]u8) -> (address:store.Hash,ok:bool) {
    writer:store.Object_Writer
    if address_writer_init(&writer,runtime.heap_allocator())!=.None {return}
    defer store.object_writer_destroy(&writer)
    info,e:=os.lstat(path,context.temp_allocator)
    if e!=nil {return}
    return file_address(&writer,buffer,path,u64(max(info.size,0)))
}

// Blocked, by a file saved at path after the last snapshot, and before it one
// that is at other now, when not "".
@(private)
obstacle_saved :: proc(w:^Workspace,path:string,other:="") -> Error {
    text_set(w,&w.obstacle,fmt.tprintf("%s was saved again while the commit was written%s: let the program that writes it finish",path,other!=""?fmt.tprintf(", twice (the first is at %s)",other):"")) or_return
    return .Blocked
}

// Makes the folder relative is in, unless it is there. A folder on the way
// that is a link is refused, so nothing a checkout writes lands outside the
// root.
@(private)
folder_make :: proc(w:^Workspace,relative:string) -> Error {
    at:=strings.last_index_byte(relative,'/')
    if at<0 {return .None}
    if folders_safe(w,relative[:at]) or_return {return .None}
    dir:=path_join(w.root,relative[:at])
    if os.make_directory_all(dir)!=nil {return .Io}
    return .None
}

// Whether every folder on the way to and including folder is one: false when
// one is not there or is a file, Unsupported when one is a link.
@(private)
folders_safe :: proc(w:^Workspace,folder:string) -> (whole:bool,error:Error) {
    for i in 1..=len(folder) {
        if i<len(folder) && folder[i]!='/' {continue}
        info,e:=os.lstat(path_join(w.root,folder[:i]),context.temp_allocator)
        if e!=nil {return false,.None}
        if info.type==.Symlink {return false,.Unsupported}
        if info.type!=.Directory {return false,.None}
    }
    return true,.None
}

// What a checkout finds at relative before it removes or replaces it, when
// here: a link there is replaced as a file is, never followed. A folder on
// the way that is a link is refused.
@(private)
checkout_safe :: proc(w:^Workspace,relative:string) -> (found:os.File_Type,here:bool,error:Error) {
    at:=strings.last_index_byte(relative,'/')
    if at>=0 && !(folders_safe(w,relative[:at]) or_return) {return}
    info,e:=os.lstat(path_join(w.root,relative),context.temp_allocator)
    if e!=nil {return}
    return info.type,true,.None
}

// Removes the folders a deleted file leaves empty.
@(private)
folders_prune :: proc(w:^Workspace,relative:string) {
    rest:=relative
    for {
        slash:=strings.last_index_byte(rest,'/')
        if slash<0 {return}
        rest=rest[:slash]
        listed,e:=os.read_all_directory_by_path(path_join(w.root,rest),context.temp_allocator)
        if e!=nil || len(listed)>0 {return}
        os.remove(path_join(w.root,rest))
    }
}

// What a checkout wrote at path: its row, or none for a file it removed or a conflict.
@(private)
Index_Update :: struct {
    path:string,
    row:Stat_Row,
    remove:bool,
}

// The updates a checkout leaves, sorted by path, each path once: of a path
// that both the files and rows update, the row that is no removal, else the
// file's update that is none. An absent row stands over the file it removed.
@(private)
updates_over :: proc(updates:[]Index_Update,rows:[]Index_Update) -> (out:[]Index_Update,error:Error) {
    all,made:=make([dynamic]Index_Update,0,len(updates)+len(rows),context.temp_allocator)
    if made!=nil {return nil,.Out_Of_Memory}
    for u in updates {
        if u.path!="" {append(&all,u)}
    }
    if len(rows)==0 {return all[:],.None}
    from:=len(all)
    append(&all,..rows)
    Ranked :: struct {update:Index_Update,rank:int}
    ranked:=make([]Ranked,len(all),context.temp_allocator)
    for u,k in all {ranked[k]={u,(u.remove?0:2)+(k>=from?1:0)}}
    slice.sort_by(ranked,proc(a,b:Ranked) -> bool {return a.update.path<b.update.path || a.update.path==b.update.path && a.rank>b.rank})
    clear(&all)
    for x in ranked {
        if len(all)>0 && all[len(all)-1].path==x.update.path {continue}
        append(&all,x.update)
    }
    return all[:],.None
}

@(private)
stat_settle :: proc(row:^Stat_Row,now:i64) {
    if now-row.mtime_ns>SETTLED_NANOSECONDS {row.flags&=~STAT_RACY}
}

// Rows of files a checkout wrote more than SETTLED_NANOSECONDS before now are no
// longer racy: a later change cannot repeat their time, so a long checkout
// leaves its files settled and the next snapshot does not read them all again.
@(private)
updates_settle :: proc(updates:[]Index_Update,now:i64) {
    for &u in updates {
        if !u.remove {stat_settle(&u.row,now)}
    }
}

// Puts updates, sorted by path, into the index in one pass. The paths of the
// rows removed leave the pool once they are more than the paths kept.
@(private)
index_merge :: proc(index:^Stat_Index,updates:[]Index_Update) -> Error {
    if len(updates)==0 {return .None}
    merged,made:=make([dynamic]Stat_Row,0,len(index.rows)+len(updates),context.temp_allocator)
    if made!=nil {return .Out_Of_Memory}
    k:=0
    for u in updates {
        for k<len(index.rows) && stat_path(index,index.rows[k])<u.path {
            append(&merged,index.rows[k])
            k+=1
        }
        row:=u.row
        if k<len(index.rows) && stat_path(index,index.rows[k])==u.path {
            row.path_at,row.path_len=index.rows[k].path_at,index.rows[k].path_len
            k+=1
        } else if !u.remove {
            row.path_at,row.path_len=u32(len(index.pool)),u16(len(u.path))
            if _,e:=append(&index.pool,u.path);e!=nil {return .Out_Of_Memory}
        }
        if !u.remove {append(&merged,row)}
    }
    append(&merged,..index.rows[k:])
    if reserve(&index.rows,len(merged))!=nil {return .Out_Of_Memory}
    kept:=0
    for row in merged {kept+=int(row.path_len)}
    if len(index.pool)-kept>kept {
        pool,made:=make([dynamic]u8,0,kept,context.temp_allocator)
        if made!=nil {return .Out_Of_Memory}
        for &row in merged {
            at:=len(pool)
            append(&pool,..index.pool[row.path_at:][:row.path_len])
            row.path_at=u32(at)
        }
        if reserve(&index.pool,len(pool))!=nil {return .Out_Of_Memory}
        clear(&index.pool)
        append(&index.pool,..pool[:])
    }
    clear(&index.rows)
    append(&index.rows,..merged[:])
    return .None
}

// A new empty commit on parents as this workspace's working copy, written;
// closing describes the working commit it leaves and onto is the branch it is
// on after, with take what it takes from others (commit_new).
workspace_new :: proc(w:^Workspace,parents:[]Revision,description:="",closing:Maybe(string)=nil,onto:Maybe(string)=nil,take:=Take{}) -> (revision:Revision,error:Error) {
    report:=workspace_snapshot(w) or_return
    was:=commit_get(w.repo.s,report.revision,context.temp_allocator) or_return
    revision=commit_new(&w.repo,parents,description,closing,onto=onto,take=take) or_return
    c:=commit_get(w.repo.s,revision,context.temp_allocator) or_return
    if w.waiting!="" && c.tree==was.tree {return} // the same files wait on
    workspace_write(w,c.tree) or_return
    return repo_working(&w.repo),.None
}

// Writes the working copy's tree again over the files that differ from it:
// what an undo or another workspace changed in the view.
workspace_update :: proc(w:^Workspace) -> Error {
    if w.state.target!={} {workspace_snapshot(w) or_return}
    working:=repo_working(&w.repo)
    if working=={} {return .Stale}
    c:=commit_get(w.repo.s,working,context.temp_allocator) or_return
    if c.tree==w.state.tree {
        return text_set(w,&w.waiting,"")
    }
    return workspace_write(w,c.tree)
}

Status :: struct {
    recovered:bool,    // a switch was cut midway, and what it had left to write was taken up
    revision:Revision, // the working copy
    conflicts:u32,
    changes:[dynamic]Diff, // what the working copy changed from its parents
    report:Snapshot_Report,
}

// Snapshots and says what the working copy changed; changes in allocator.
workspace_status :: proc(w:^Workspace,allocator:=context.allocator) -> (status:Status,error:Error) {
    status.recovered=w.state.target!={}
    status.report=workspace_snapshot(w) or_return
    status.revision=status.report.revision
    c:=commit_get(w.repo.s,status.revision,context.temp_allocator) or_return
    totals:=tree_totals(w.repo.s,c.tree) or_return
    status.conflicts=totals.conflicts
    base:=parents_tree(&w.repo,c.parents) or_return
    status.changes=make([dynamic]Diff,allocator)
    tree_diff(w.repo.s,base,c.tree,&status.changes,allocator) or_return
    return
}

// Another workspace of the repository of the workspace at from, made at root,
// a folder that is not there or is empty: a new commit on the parent of from's
// working copy. Clone from that workspace by default, or options.sibling
// when set. The source may be open in an editor.
// Missing when from is no workspace, Other_Store when its repository is not in
// s, Invalid_Argument when root holds files.
workspace_add :: proc(w:^Workspace,root:string,s:^store.Store,from:string,identity:Identity,options:=Workspace_Options{},allocator:=context.allocator) -> (error:Error) {
    source:=strings.trim_right(from,"/\\")
    head,found:=state_head_of(source)
    if !found {return .Missing}
    if os.exists(root) {
        entries,e:=os.read_all_directory_by_path(root,context.temp_allocator)
        if !os.is_dir(root) || e!=nil || len(entries)>0 {return .Invalid_Argument}
    }
    opts:=options
    if opts.sibling=="" {opts.sibling=source}
    workspace_init(w,root,opts,allocator) or_return
    defer if error!=.None {workspace_close(w)}
    if e:=repo_open(&w.repo,s,head.repo,random_id(Workspace_Id),identity,options.drivers,allocator);e!=.None {return e==.Missing?.Other_Store:e}
    w.repo.fits=workspace_fits
    working:=view_workspace(&w.repo.view,head.id)
    if working=={} {return .Missing}
    c:=commit_get(s,working,context.temp_allocator) or_return
    parent:=len(c.parents)>0 ? c.parents[0] : working
    revision:=workspace_add_to_view(&w.repo,w.repo.workspace,parent) or_return
    empty:=tree_empty(s) or_return
    w.state.repo,w.state.id,w.state.op,w.state.tree=w.repo.id,w.repo.workspace,w.repo.op,empty
    state_save(w,&w.state) or_return
    made:=commit_get(s,revision,context.temp_allocator) or_return
    checkout(w,made.tree) or_return
    return folder_note(w)
}

// Takes the workspace out of its repository after a snapshot: its working
// commit stays a visible commit when it holds an edit or a description, and
// the branch it was on with it. The files a commit holds leave its folder, then
// what Kai keeps there; a file changed meanwhile stays, as what it does not
// version does. One cut midway goes on when it is called again, or in
// workspace_closed once the state is gone. It closes w. kept: the working
// commit it left, zero when it was empty; saved: the paths of what was saved
// in its files meanwhile, which stays, in the temp allocator.
workspace_forget :: proc(w:^Workspace) -> (kept:Revision,saved:[]string,error:Error) {
    defer workspace_close(w)
    r:=&w.repo
    if !w.closing {
        workspace_snapshot(w) or_return
        if len(r.view.workspaces)<2 {return {},nil,.Invalid_Argument} // the last one stays
        mark:=writer_make(context.temp_allocator)
        write_value(&mark,r.id)
        write_value(&mark,r.workspace)
        write_bytes(&mark,transmute([]u8)view_branch_of(&r.view,r.workspace))
        if mark.failed {return {},nil,.Out_Of_Memory}
        file_replace(path_join(w.root,STATE_FOLDER+"/"+CLOSING),mark.data[:],false,durable=true) or_return
    }
    changes:=make([dynamic]Diff,context.temp_allocator)
    tree_diff(r.s,w.state.tree,tree_empty(r.s) or_return,&changes,context.temp_allocator) or_return
    buffer,made:=make([]u8,READ_BYTES,context.temp_allocator)
    if made!=nil {return {},nil,.Out_Of_Memory}
    stays:=make([dynamic]string,context.temp_allocator)
    above:="\x00"
    for d in changes {
        if _,_,unsafe:=checkout_safe(w,d.path);unsafe!=.None {continue}
        if folder:=d.path[:max(strings.last_index_byte(d.path,'/'),0)];folder!=above {
            above=folder
            listed,_:=base.folder_list(folder==""?w.root:path_join(w.root,folder),context.temp_allocator)
            files_back(w,folder,listed,&stays)
        }
        other,_:=file_swap(w,d,"",buffer)
        if other!="" {append(&stays,other)}
        if _,e:=os.lstat(path_join(w.root,d.path),context.temp_allocator);e==nil {append(&stays,d.path)}
        folders_prune(w,d.path)
    }
    if os.remove(path_join(w.root,STATE_FOLDER+"/workspace"))!=nil {return {},nil,.Io}
    lock_release(&w.lock)
    kept=workspace_closed(r,r.workspace,w.root) or_return
    return kept,stays[:],.None
}

// The end of workspace_forget, which any workspace of the repository may do:
// takes the workspace id out of the view and what Kai keeps out of its folder.
workspace_closed :: proc(r:^Repo,id:Workspace_Id,folder:string) -> (kept:Revision,error:Error) {
    {
        repo_enter(r) or_return
        defer repo_leave(r)
        if working:=view_workspace(&r.view,id);working!={} {
            c:=commit_get(r.s,working,context.temp_allocator) or_return
            kept=working
            tx:=tx_begin(r) or_return
            if name:=view_branch_of(&r.view,id);name!="" {view_branch_put(&tx.view,name,working_left(&tx,working) or_return) or_return}
            for x,i in tx.view.workspaces {
                if x.id==id {
                    ordered_remove(&tx.view.workspaces,i)
                    break
                }
            }
            if len(c.parents)>0 && (commit_empty(r,&c) or_return) {
                kept={}
                for &h in tx.view.heads {
                    if h==working {h=c.parents[0]}
                }
            }
            tx_commit(&tx,.Workspace,"forget workspace") or_return
        }
    }
    state_remove(folder)
    os.remove(folder)
    buffer:[64]u8
    store.ref_remove(r.s,r.namespace,index_ref(id,&buffer))
    store.ref_remove(r.s,MACHINE_NAMESPACE,folder_ref(id,&buffer))
    return kept,.None
}

// The workspace that was on the branch name and whose close was cut after
// its state went, with its folder, for workspace_closed to end.
workspace_closing :: proc(r:^Repo,name:string) -> (id:Workspace_Id,folder:string,ok:bool) {
    refs,_:=store.ref_list(r.s,MACHINE_NAMESPACE,context.temp_allocator)
    for ref in refs {
        parts:=make([dynamic]string,context.temp_allocator)
        if !strings.has_prefix(ref.name,"folder-") || note_get(r.s,ref.name,&parts)!=.None {continue}
        folder=strings.concatenate(parts[:],context.temp_allocator)
        if os.exists(path_join(folder,STATE_FOLDER+"/workspace")) {continue}
        bytes,e:=os.read_entire_file(path_join(folder,STATE_FOLDER+"/"+CLOSING),context.temp_allocator)
        if e!=nil {continue}
        mark:=Reader{data=bytes}
        repo:=read_value(&mark,Repo_Id)
        id=read_value(&mark,Workspace_Id)
        if !mark.short && repo==r.id && string(bytes[mark.at:])==name {return id,folder,true}
    }
    return {},"",false
}

// Removes from the folder root what Kai keeps there, each file by its name, and
// STATE_FOLDER when that leaves it empty: false when the state stays.
state_remove :: proc(root:string) -> bool {
    folder:=path_join(root,STATE_FOLDER)
    listed,_:=base.folder_list(folder,context.temp_allocator)
    for entry in listed {
        if entry.kind==.File && strings.has_suffix(entry.name,TEMP_SUFFIX) {os.remove(path_join(folder,entry.name))}
    }
    for name in STATE_FILES {os.remove(path_join(folder,name))}
    os.remove(folder)
    return !os.exists(path_join(folder,"workspace"))
}

// Adds to out the folders inside w's that are another's, relative to it and
// "" for its own: a workspace of any repository, or a checkout of another
// version control. What is inside one is not looked at, nor is what a link
// leads to or the checkouts of the project's plugins.
others_within :: proc(w:^Workspace,out:^[dynamic]string,folder:="",depth:=0) -> Error {
    if depth>DEPTH_MAX {return .Too_Large}
    if folder!="" && slice.contains(w.options.checkouts,folder) {return .None}
    listed,e:=base.folder_list(folder==""?w.root:path_join(w.root,folder),context.temp_allocator)
    if e!=nil {return .Io}
    theirs:=folder!="" && os.exists(path_join(w.root,path_join(folder,STATE_FOLDER+"/workspace")))
    for entry in listed {
        for v in VERSION_CONTROL {theirs||=glob(v,entry.name)}
    }
    if theirs {
        _,f:=append(out,folder)
        if f!=nil {return .Out_Of_Memory}
        if folder!="" {return .None}
    }
    for entry in listed {
        if entry.kind!=.Folder {continue}
        others_within(w,out,folder==""?entry.name:strings.concatenate({folder,"/",entry.name},context.temp_allocator),depth+1) or_return
    }
    return .None
}

// Puts in the view of tx, that of the operation op, the commits and branches
// other workspaces made, moved or removed since, as they are now.
@(private)
others_keep :: proc(tx:^Tx,op:store.Hash) -> Error {
    r:=tx.r
    since,below:=make(map[store.Hash]struct{},context.temp_allocator),make(map[store.Hash]struct{},context.temp_allocator)
    op_ancestors(r.s,r.op,&since) or_return
    op_ancestors(r.s,op,&below) or_return
    graph_extend(&r.graph,r.s,r.view.heads[:]) or_return
    for address in since {
        if address in below {continue}
        o,kept:=op_get_kept(r.s,address)
        if !kept || o.workspace==r.workspace || o.kind==.Merge || o.kind==.Prune || len(o.parents)==0 {continue}
        under:=op_get_kept(r.s,o.parents[0]) or_continue
        before,after:View
        view_init(&before,context.temp_allocator)
        view_init(&after,context.temp_allocator)
        view_get(r.s,under.view,&before) or_return
        view_get(r.s,o.view,&after) or_return
        for h in after.heads {
            if contains(before.heads[:],h) || !graph_reaches(&r.graph,r.view.heads[:],h) {continue}
            if _,e:=append(&tx.view.heads,h);e!=nil {return .Out_Of_Memory}
        }
        for list in ([2][]Branch{before.branches[:],after.branches[:]}) {
            for &b in list {
                was,is:=view_branch(&before,b.name),view_branch(&after,b.name)
                if was!=nil && is!=nil && was.protected==is.protected && slice.equal(was.terms.adds[:],is.terms.adds[:]) {continue}
                view_branch_drop(&tx.view,b.name)
                if now:=view_branch(&r.view,b.name);now!=nil {branch_add(&tx.view,b.name,now.terms.adds[:],now.terms.removes[:],now.protected) or_return}
            }
        }
    }
    return .None
}

// Gives this workspace the view that op wrote and writes its files, after a
// snapshot keeps what is on disk: what the repository did since op is taken
// back in one operation, which an undo takes back in turn. The other
// workspaces keep their working copies, and the commits and branches they made
// since. Blocked when it would take away the files of another workspace or
// checkout that came into the folder since. Invalid_Argument when op's view
// has no working copy of this workspace.
workspace_reset :: proc(w:^Workspace,op:store.Hash) -> Error {
    workspace_snapshot(w) or_return
    r:=&w.repo
    if op==r.op {return workspace_update(w)}
    o:=op_get(r.s,op,context.temp_allocator) or_return
    past:View
    view_init(&past,context.temp_allocator)
    view_get(r.s,o.view,&past) or_return
    revision:=view_workspace(&past,r.workspace)
    if revision=={} {return .Invalid_Argument}
    c:=commit_get(r.s,revision,context.temp_allocator) or_return
    others:=make([dynamic]string,context.temp_allocator)
    others_within(w,&others) or_return
    for path in others {
        held,_:=tree_entry(r.s,w.state.tree,path) // an error: no commit holds a path like it
        if held=={} || (tree_entry(r.s,c.tree,path) or_return)!={} {continue}
        text_set(w,&w.obstacle,fmt.tprintf("%s is another workspace or checkout, made since then: move it out of the folder",path)) or_return
        return .Blocked
    }
    {
        repo_enter(r) or_return
        defer repo_leave(r)
        tx:=tx_begin(r) or_return
        tx.view=view_clone(&past,context.temp_allocator) or_return
        clear(&tx.view.workspaces)
        for x in r.view.workspaces {
            if x.id!=r.workspace {workspace_point(&tx,x.id,x.revision) or_return}
        }
        others_keep(&tx,op) or_return
        tx.on=view_branch_of(&past,r.workspace)
        view_branches_settle(&tx.view,&r.view,r.workspace) or_return
        workspace_point(&tx,r.workspace,revision) or_return
        tx_commit(&tx,.Restore,"reset to an earlier operation") or_return
    }
    return workspace_write(w,c.tree)
}

// Makes only the list of paths whose files the workspace writes: none, every
// file. What the list leaves out and is on disk stays there until
// workspace_drop_unused; what it takes in and is absent comes with
// workspace_hydrate, once the store holds it.
workspace_only :: proc(w:^Workspace,only:[]string) -> Error {
    list:=slice.clone(only,context.temp_allocator)
    slice.sort(list)
    if len(list)>FILES_MAX {return .Too_Large}
    next,made:=make([dynamic]string,0,len(list),w.allocator)
    if made!=nil {return .Out_Of_Memory}
    kept:=false
    defer if !kept {
        for p in next {delete(p,w.allocator)}
        delete(next)
    }
    for p,k in list {
        if !path_valid(p) {return .Invalid_Argument}
        if k>0 && p==list[k-1] {continue}
        cloned,e:=strings.clone(p,w.allocator)
        if e!=nil {return .Out_Of_Memory}
        append(&next,cloned)
    }
    st:=w.state
    st.only=next
    state_save(w,&st) or_return
    for p in w.state.only {delete(p,w.allocator)}
    delete(w.state.only)
    w.state.only,kept=next,true
    return .None
}

// Writes what is absent and the store holds now: the files at or under paths,
// or when nil those of the workspace's only list that a partial checkout left
// out. The entries stay as they are; written: how many of them came to disk.
workspace_hydrate :: proc(w:^Workspace,paths:[]string) -> (written:int,error:Error) {
    workspace_snapshot(w) or_return
    forced:=make([dynamic]Diff,context.temp_allocator)
    scratch:=scratch_make()
    for row in w.index.rows {
        if row.flags&STAT_ABSENT==0 {continue}
        path:=stat_path(&w.index,row)
        if paths==nil {
            if !only_holds(w.state.only[:],path) {continue}
        } else {
            asked:=false
            for p in paths {asked||=path_under(path,p) || p==""}
            if !asked {continue}
        }
        entry:=File{address=row.address,size=row.size,kind=row.flags&STAT_EXECUTABLE!=0?.Executable:.File}
        if row.address!=empty_address() && !object_whole(w.repo.s,row.address,scratch) {continue}
        append(&forced,Diff{path=strings.clone(path,context.temp_allocator),after=entry})
    }
    if len(forced)==0 {return 0,.None}
    checkout(w,w.state.tree,forced[:]) or_return
    return len(forced),.None
}

// Takes off the disk the files the workspace's only leaves out and that are
// as the working commit has them: their entries stay, absent. dropped: how
// many left the disk.
workspace_drop_unused :: proc(w:^Workspace) -> (dropped:int,error:Error) {
    if len(w.state.only)==0 {return 0,.None}
    workspace_snapshot(w) or_return
    updates:=make([dynamic]Index_Update,context.temp_allocator)
    buffer,made:=make([]u8,READ_BYTES,context.temp_allocator)
    if made!=nil {return 0,.Out_Of_Memory}
    for row in w.index.rows {
        if row.flags&STAT_ABSENT!=0 {continue}
        path:=stat_path(&w.index,row)
        if only_holds(w.state.only[:],path) {continue}
        entry:=tree_entry(w.repo.s,w.state.tree,path) or_return
        if entry.address!=row.address {continue}
        if _,e:=file_swap(w,{path=path},"",buffer);e==.Blocked {continue} else if e!=.None {return dropped,e}
        folders_prune(w,path)
        x:=row
        x.flags=STAT_ABSENT|(row.flags&STAT_EXECUTABLE)
        append(&updates,Index_Update{path=strings.clone(path,context.temp_allocator),row=x})
        dropped+=1
    }
    if len(updates)>0 {
        index_merge(&w.index,updates[:]) or_return
        index_save(w,&w.index) or_return
    }
    return
}
