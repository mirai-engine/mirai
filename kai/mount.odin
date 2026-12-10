package kai

import "core:slice"
import "core:strings"
import "mirai:store"

// A mount: an entry of a tree that stands for another repository of the org
// at one revision of it. The entry names a Mount object, so two trees that
// pin one revision share it, and the record names the repository and the
// revision. A mounted repository has the id its org gives it on every
// machine. Every walk carries the record with the folders of its tree
// (reach.odin), and a list or a diff of the files of a tree lists a mount as
// a file of kind Mount, by its record. A merge takes the pin of the side that
// moved it, of two sides the one that comes after the other in the mounted
// history, and else leaves a conflict on the entry (pins_merge).
//
// In a workspace the mount is the files its revision puts at its path: under
// it as a folder, or at it as one file (MOUNT_FILE). A checkout writes them
// when the store holds that revision, else leaves the path absent (a row
// STAT_ABSENT|STAT_MOUNT): who cannot read the repository never has them,
// and the entry stays as it was. A snapshot reads them apart from the rest,
// with the mounted folder's own list (.kaiignore of the mounted repository),
// and what changed there goes to a working change of the mounted repository
// this workspace keeps under its own id, on the pinned revision: the entry
// then pins that change. No list of the workspace leaves out a mount.

MOUNT_FILE :: u8(1) // the repository holds one file, which stands where the entry is, and not a folder

// What a mount pins.
Mount_Pin :: struct {
    repo:Repo_Id,
    revision:Revision,
}

@(private)
Mount_Record :: struct #packed {
    magic:u32,
    flags:u8, // MOUNT_FILE
    reserved:[3]u8,
    repo:Repo_Id,
    revision:Revision,
}

mount_encode :: proc(pin:Mount_Pin,flags:u8=0) -> (bytes:[size_of(Mount_Record)]u8,error:Error) {
    if pin.repo=={} || pin.revision=={} || flags&~MOUNT_FILE!=0 {return {},.Invalid_Argument}
    return transmute([size_of(Mount_Record)]u8)Mount_Record{magic=KAI_MAGIC,flags=flags,repo=pin.repo,revision=pin.revision},.None
}

// What the bytes of a mount pin, checked: their size, every flag and that
// they name a repository and a revision.
mount_decode :: proc(bytes:[]u8) -> (pin:Mount_Pin,flags:u8,error:Error) {
    if len(bytes)!=size_of(Mount_Record) {return {},0,.Corrupt}
    r:=Reader{data=bytes}
    record:=read_value(&r,Mount_Record)
    if record.magic!=KAI_MAGIC || record.flags&~MOUNT_FILE!=0 || record.reserved!={} || record.repo=={} || record.revision=={} {return {},0,.Corrupt}
    return {record.repo,record.revision},record.flags,.None
}

// Puts the record of a mount: its entry, without a name.
mount_put :: proc(s:^store.Store,pin:Mount_Pin,flags:u8=0) -> (entry:Tree_Entry,error:Error) {
    bytes:=mount_encode(pin,flags) or_return
    entry.kind,entry.files=.Mount,1
    entry.address=object_put(s,.Mount,bytes[:]) or_return
    return
}

mount_get :: proc(s:^store.Store,address:store.Hash) -> (pin:Mount_Pin,flags:u8,error:Error) {
    bytes:=object_get(s,address,.Mount,context.temp_allocator,limit=size_of(Mount_Record)) or_return
    return mount_decode(bytes)
}

// A mount of a tree, by its path.
Mount_At :: struct {
    path:string,
    pin:Mount_Pin,
    flags:u8,
    address:store.Hash, // of its record
}

// Appends the mounts of the tree at root to out, sorted by path, in the temp
// allocator.
tree_mounts :: proc(s:^store.Store,root:store.Hash,out:^[dynamic]Mount_At) -> Error {
    files:=make([dynamic]File,context.temp_allocator)
    tree_files(s,root,&files,context.temp_allocator) or_return
    for f in files {
        if f.kind!=.Mount {continue}
        pin,flags:=mount_get(s,f.address) or_return
        if _,e:=append(out,Mount_At{f.path,pin,flags,f.address});e!=nil {return .Out_Of_Memory}
    }
    return .None
}

// Appends to out the files the mount whose record is at address puts at
// path, sorted by path, in the temp allocator: false, with none, when the
// store does not hold the tree of what it pins.
mount_files :: proc(s:^store.Store,address:store.Hash,path:string,out:^[dynamic]File) -> (readable:bool,error:Error) {
    pin,flags:=mount_get(s,address) or_return
    c,ce:=change_get(s,pin.revision,context.temp_allocator)
    if ce==.Missing {return false,.None} else if ce!=.None {return false,ce}
    files:=make([dynamic]File,context.temp_allocator)
    if e:=tree_files(s,c.tree,&files,context.temp_allocator);e==.Missing {return false,.None} else if e!=.None {return false,e}
    for f in files {
        // A mount inside a mount is the mounted repository's: none is written.
        if f.kind==.Mount {continue}
        x:=f
        if flags&MOUNT_FILE!=0 {
            x.path=path
        } else {
            x.path=strings.concatenate({path,"/",f.path},context.temp_allocator)
        }
        if _,e:=append(out,x);e!=nil {return false,.Out_Of_Memory}
        if flags&MOUNT_FILE!=0 {break}
    }
    return true,.None
}

// One side's pin when the other side's comes before it in the history of the
// mounted repository the store holds; present false when they do not, or a
// side is no mount of the same repository and kind.
@(private)
pins_merge :: proc(m:^Merger,t:^Terms(Term)) -> (entry:Tree_Entry,present:bool,error:Error) {
    if len(t.adds)!=2 || t.adds[0].kind!=.Mount || t.adds[1].kind!=.Mount {return}
    a,fa:=mount_get(m.s,t.adds[0].address) or_return
    b,fb:=mount_get(m.s,t.adds[1].address) or_return
    if a.repo!=b.repo || fa!=fb {return}
    g:Graph_Index
    graph_init(&g,context.temp_allocator)
    if graph_extend(&g,m.s,{a.revision,b.revision})!=.None {return}
    switch {
    case graph_is_ancestor(&g,a.revision,b.revision): return term_entry(m.s,t.adds[1])
    case graph_is_ancestor(&g,b.revision,a.revision): return term_entry(m.s,t.adds[0])
    }
    return
}

// The mounted repository repo as this workspace works on it: its own
// workspace of it, under the workspace's id, made on first use with its
// working change on revision, which the store holds. Its allocator is the
// temp one, and the caller closes it.
@(private)
mount_repo :: proc(w:^Workspace,m:^Repo,repo:Repo_Id,revision:Revision) -> (error:Error) {
    r:=&w.repo
    e:=repo_open(m,r.s,repo,r.workspace,r.identity,w.options.drivers,context.temp_allocator)
    if e!=.Missing {return e}
    repo_init(m,r.s,repo,r.workspace,r.identity,w.options.drivers,context.temp_allocator)
    defer if error!=.None {repo_close(m)}
    tx:=tx_begin(m) or_return
    on:=[1]Revision{revision}
    c:=change_get(r.s,revision,context.temp_allocator) or_return
    working:=change_create(&tx,on[:],c.tree,"") or_return
    if _,f:=append(&tx.view.heads,working);f!=nil {return .Out_Of_Memory}
    if _,f:=append(&tx.view.workspaces,View_Workspace{r.workspace,working});f!=nil {return .Out_Of_Memory}
    return tx_commit(&tx,.Workspace,"mount the repository",genesis=true)
}

// The revision of the mounted repository whose files are tree, as the
// working change this workspace keeps of it over pin: the pinned change
// itself while it is that working change, else a working change on it.
@(private)
mount_working :: proc(w:^Workspace,pin:Mount_Pin,tree:store.Hash) -> (revision:Revision,error:Error) {
    m:Repo
    mount_repo(w,&m,pin.repo,pin.revision) or_return
    defer repo_close(&m)
    working:=repo_working(&m)
    on:=working==pin.revision
    if !on && working!={} {
        c:=change_get(m.s,working,context.temp_allocator) or_return
        on=len(c.parents)==1 && c.parents[0]==pin.revision
    }
    switch {
    case working=={}: workspace_add_to_view(&m,m.workspace,pin.revision) or_return
    case !on: change_new(&m,{pin.revision}) or_return
    }
    return change_snapshot(&m,tree)
}

// Closes the working change of each mounted repository that a mount of the
// working copy pins, as it is: what a commit or a publish of the working
// copy does first, so each pin names a change that stays as it is. The
// mounted repository's next edit goes to a new working change on it.
workspace_mounts_close :: proc(w:^Workspace) -> Error {
    for row in w.index.rows {
        if row.flags&STAT_MOUNT==0 || row.flags&STAT_ABSENT!=0 {continue}
        pin,_:=mount_get(w.repo.s,row.address) or_return
        m:Repo
        if e:=repo_open(&m,w.repo.s,pin.repo,w.repo.workspace,w.repo.identity,w.options.drivers,context.temp_allocator);e==.Missing {
            continue
        } else if e!=.None {
            return e
        }
        defer repo_close(&m)
        if repo_working(&m)!=pin.revision {continue}
        change_new(&m,{pin.revision}) or_return
    }
    return .None
}

// The mounts of the working copy, as the index holds them, sorted by path,
// in the temp allocator. absent: its files are not on disk.
workspace_mounts :: proc(w:^Workspace,out:^[dynamic]Mount_At,absent:^[dynamic]bool=nil) -> Error {
    for row in w.index.rows {
        if row.flags&STAT_MOUNT==0 {continue}
        pin,flags:=mount_get(w.repo.s,row.address) or_return
        path:=strings.clone(stat_path(&w.index,row),context.temp_allocator)
        if _,e:=append(out,Mount_At{path,pin,flags,row.address});e!=nil {return .Out_Of_Memory}
        if absent!=nil {append(absent,row.flags&STAT_ABSENT!=0)}
    }
    return .None
}

// Puts at path a mount of pin, or takes the entry there out with pin zero,
// in the working copy, after a snapshot keeps what is on disk: the files of
// the working copy at and under path leave it, and the checkout writes what
// the mount puts there (mount_files), or nothing while the store does not
// hold the revision. A file of the working copy that the mount puts there
// alike is left as it is.
workspace_mount_set :: proc(w:^Workspace,path:string,pin:Mount_Pin,flags:u8=0) -> (revision:Revision,error:Error) {
    if !path_valid(path) || path==IGNORE_FILE {return {},.Invalid_Argument}
    workspace_snapshot(w) or_return
    files:=make([dynamic]File,context.temp_allocator)
    tree_files(w.repo.s,w.state.tree,&files,context.temp_allocator) or_return
    for k:=0;k<len(files); {
        if path_under(files[k].path,path) {
            ordered_remove(&files,k)
            continue
        }
        // A mount takes no path under another, nor one above.
        if path_under(path,files[k].path) && files[k].kind==.Mount {return {},.Invalid_Argument}
        k+=1
    }
    if pin!={} {
        entry:=mount_put(w.repo.s,pin,flags) or_return
        at,_:=slice.binary_search_by(files[:],path,proc(f:File,p:string) -> slice.Ordering {return slice.cmp(f.path,p)})
        if _,e:=inject_at(&files,at,File{path=path,kind=.Mount,address=entry.address});e!=nil {return {},.Out_Of_Memory}
    }
    root:=tree_build(w.repo.s,files[:]) or_return
    revision=change_snapshot(&w.repo,root) or_return
    checkout(w,root) or_return
    return
}

// Makes repo, which the store does not hold, a repository whose working
// change holds tree and comes from nothing, and mounts that change at path
// (workspace_mount_set): what takes a part of a project into a repository of
// its own. Invalid_Argument when the store holds repo already.
workspace_mount_new :: proc(w:^Workspace,path:string,repo:Repo_Id,tree:store.Hash,flags:u8=0) -> (revision:Revision,error:Error) {
    r:=&w.repo
    m:Repo
    if e:=repo_open(&m,r.s,repo,r.workspace,r.identity,w.options.drivers,context.temp_allocator);e!=.Missing {
        if e==.None {repo_close(&m)}
        return {},e==.None?.Invalid_Argument:e
    }
    repo_init(&m,r.s,repo,r.workspace,r.identity,w.options.drivers,context.temp_allocator)
    defer repo_close(&m)
    tx:=tx_begin(&m) or_return
    working:=change_create(&tx,nil,tree,"") or_return
    if _,f:=append(&tx.view.heads,working);f!=nil {return {},.Out_Of_Memory}
    if _,f:=append(&tx.view.workspaces,View_Workspace{r.workspace,working});f!=nil {return {},.Out_Of_Memory}
    tx_commit(&tx,.Workspace,"make the repository",genesis=true) or_return
    return workspace_mount_set(w,path,{repo,working},flags)
}

// Puts the files the mount at path puts there back in the working copy as
// its own, in place of the mount; the files on disk stay as they are.
// Missing when no mount stands at path or its files are not here.
workspace_mount_inline :: proc(w:^Workspace,path:string) -> (revision:Revision,error:Error) {
    workspace_snapshot(w) or_return
    s:=w.repo.s
    files:=make([dynamic]File,context.temp_allocator)
    tree_files(s,w.state.tree,&files,context.temp_allocator) or_return
    at,found:=slice.binary_search_by(files[:],path,proc(f:File,p:string) -> slice.Ordering {return slice.cmp(f.path,p)})
    if !found || files[at].kind!=.Mount {return {},.Missing}
    inline:=make([dynamic]File,context.temp_allocator)
    if readable:=mount_files(s,files[at].address,path,&inline) or_return;!readable {return {},.Missing}
    ordered_remove(&files,at)
    for f in inline {
        k,_:=slice.binary_search_by(files[:],f.path,proc(f:File,p:string) -> slice.Ordering {return slice.cmp(f.path,p)})
        if _,e:=inject_at(&files,k,f);e!=nil {return {},.Out_Of_Memory}
    }
    root:=tree_build(s,files[:]) or_return
    revision=change_snapshot(&w.repo,root) or_return
    checkout(w,root) or_return
    return
}

// What a checkout writes of the mounts it goes between: each change of a
// mount entry becomes the changes of the files the mounted revisions put
// there, from those on disk (none while it is absent) to those the target
// pins (none while the store does not hold it, and the path is absent then),
// merged with what the tree changes at the same paths. No list of either
// tree leaves them out. The row each mount leaves in the index goes to rows.
@(private)
mount_expand :: proc(w:^Workspace,plan:^Checkout_Plan) -> Error {
    has:=false
    for d in plan.changes {has||=d.before.kind==.Mount || d.after.kind==.Mount}
    if !has {return .None}
    Expanded :: struct {diff:Diff,mounted:bool}
    out:=make([dynamic]Expanded,0,len(plan.changes),context.temp_allocator)
    before:=make([dynamic]File,context.temp_allocator)
    after:=make([dynamic]File,context.temp_allocator)
    for d in plan.changes {
        if d.before.kind!=.Mount && d.after.kind!=.Mount {
            append(&out,Expanded{d,false})
            continue
        }
        clear(&before)
        clear(&after)
        row,known:=stat_find(&w.index,d.path)
        switch {
        case d.before.kind==.Mount:
            if !known || row.flags&STAT_ABSENT==0 {mount_files(w.repo.s,d.before.address,d.path,&before) or_return}
        case d.before.address!={}:
            append(&before,File{path=d.path,kind=d.before.kind,address=d.before.address,size=d.before.size})
        }
        update:=Index_Update{path=d.path,remove=true}
        switch {
        case d.after.kind==.Mount:
            // A mount the workspace's only leaves out stays absent, as one it cannot read.
            readable:=false
            if only_holds(w.state.only[:],d.path) {readable=mount_files(w.repo.s,d.after.address,d.path,&after) or_return}
            update={path=d.path,row={address=d.after.address,flags=STAT_MOUNT|STAT_RACY|(readable?0:STAT_ABSENT)}}
        case d.after.address!={}:
            append(&after,File{path=d.path,kind=d.after.kind,address=d.after.address,size=d.after.size})
        }
        if _,e:=append(&plan.rows,update);e!=nil {return .Out_Of_Memory}
        i,j:=0,0
        for i<len(before) || j<len(after) {
            x:=Diff{}
            switch {
            case j>=len(after) || (i<len(before) && before[i].path<after[j].path):
                x={path=before[i].path,before=before[i]}
                i+=1
            case i>=len(before) || after[j].path<before[i].path:
                x={path=after[j].path,after=after[j]}
                j+=1
            case:
                x={path=before[i].path,before=before[i],after=after[j]}
                i+=1
                j+=1
            }
            x.before.path,x.after.path="",""
            if x.before.address==x.after.address && x.before.kind==x.after.kind {continue}
            append(&out,Expanded{x,true})
        }
    }
    slice.stable_sort_by(out[:],proc(a,b:Expanded) -> bool {return a.diff.path<b.diff.path})
    // A path a mount and the tree both change is one change: what was there
    // and what goes there.
    clear(&plan.changes)
    mounted:=make([dynamic]bool,0,len(out),context.temp_allocator)
    for x in out {
        n:=len(plan.changes)
        if n>0 && plan.changes[n-1].path==x.diff.path {
            last:=&plan.changes[n-1]
            if x.diff.before.address!={} {last.before=x.diff.before}
            if x.diff.after.address!={} {last.after=x.diff.after}
            mounted[n-1]||=x.mounted
            continue
        }
        append(&plan.changes,x.diff)
        append(&mounted,x.mounted)
    }
    for k:=0;k<len(plan.changes); {
        d:=plan.changes[k]
        if d.before.address==d.after.address && d.before.kind==d.after.kind {
            ordered_remove(&plan.changes,k)
            ordered_remove(&mounted,k)
            continue
        }
        k+=1
    }
    plan.mounted=mounted[:]
    return .None
}

// Writes what is absent at or under paths (all of it when nil) and the
// store holds now: the files of a mount whose revision came since, and the
// files of the workspace's only list that a partial checkout left out. The entries stay as they are: written:
// how many of them came to disk.
workspace_hydrate :: proc(w:^Workspace,paths:[]string) -> (written:int,error:Error) {
    workspace_snapshot(w) or_return
    forced:=make([dynamic]Diff,context.temp_allocator)
    scratch:=scratch_make()
    for row in w.index.rows {
        if row.flags&STAT_ABSENT==0 {continue}
        path:=stat_path(&w.index,row)
        if !only_holds(w.state.only[:],path) {continue}
        if paths!=nil {
            asked:=false
            for p in paths {asked||=path_under(path,p) || p==""}
            if !asked {continue}
        }
        entry:=File{address=row.address,size=row.size,kind=row.flags&STAT_EXECUTABLE!=0?.Executable:.File}
        if row.flags&STAT_MOUNT!=0 {
            entry.kind,entry.size=.Mount,0
            files:=make([dynamic]File,context.temp_allocator)
            if !(mount_files(w.repo.s,row.address,path,&files) or_return) {continue}
            append(&forced,Diff{path=strings.clone(path,context.temp_allocator),before=entry,after=entry})
            continue
        }
        if row.address!=empty_address() && !object_whole(w.repo.s,row.address,scratch) {continue}
        append(&forced,Diff{path=strings.clone(path,context.temp_allocator),after=entry})
    }
    if len(forced)==0 {return 0,.None}
    checkout(w,w.state.tree,forced[:]) or_return
    return len(forced),.None
}

