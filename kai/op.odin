package kai

import "base:runtime"
import "core:slice"
import "core:strings"
import "core:time"
import "core:unicode/utf8"
import "mirai:store"

// The operation log: every change to what a repository shows is an operation
// that points to its parent operations, the view after it and the commits it
// rewrote. One operation is one batch of the store, made visible by one
// commit. Each workspace writes only its own ref (ws-<id hex>) to its newest
// operation in the namespace kai-local-<repo hex>, which no peer is served;
// operations two workspaces wrote apart are merged by the next one that reads
// both. Undo is an operation too: the view it writes takes back what the
// undone one did and keeps what came after it. An undo of an undo is a redo,
// and each stands where the parent of what it took back did: that is how a
// row of undos walks back and a row of redos forward (op_undo_target,
// op_redo_target) with no kind of operation of its own.
//
// A prune is an operation whose parents are the one it follows and every
// operation a workspace's ref named when it was written. The log keeps the
// operations the workspaces' refs name and, through parents, those not older
// than the newest prune's time less OP_RETENTION: what only the others reach
// is what the store's sweep reclaims (store_prune). Undo does not cross a
// prune.
//
// Workspaces take turns (repo_enter): each operation is checked against the
// newest one of all and written before another workspace reads, so two never
// take one branch. Operations written apart come only from a program that
// takes no turn.

// Snapshot and Files record what the files hold, and nobody asked for them: an
// undo goes past them (op_recorded).
Op_Kind :: enum u8 {
    Snapshot,
    New,Describe,Rewrite,Merge,Restore,Branch,Workspace,Undo,Prune,
    Files, // a snapshot merged into a working copy the files did not come from yet
}

OP_RETENTION :: i64(30*24*time.Hour) // ns of operations a prune keeps behind it
REPO_WAIT :: 20*time.Second // a turn lasts milliseconds; past this one that does not end is said (Busy)
LOCAL_PREFIX :: "kai-local-" // + repository id: the refs of its workspaces, which no peer is served

Op_Head :: struct #packed {
    magic:u32,
    kind:Op_Kind,
    parents:u8,
    view:store.Hash,
    undone:store.Hash,  // Undo: the operation it takes back
    workspace:Workspace_Id,
    time:i64,           // ns
    rewrites:u32,
    description:u32,
} // + [parents]store.Hash, [rewrites]Rewrite, description

// A commit one operation replaced by another revision, or abandoned (to zero).
Rewrite :: struct #packed {
    from,to:Revision,
}

Operation :: struct {
    kind:Op_Kind,
    parents:[]store.Hash,
    view:store.Hash,
    undone:store.Hash,
    workspace:Workspace_Id,
    time:i64,
    rewrites:[]Rewrite,
    description:string,
}

op_encode :: proc(op:^Operation,allocator:=context.allocator) -> (bytes:[]u8,error:Error) {
    if len(op.parents)>OP_PARENTS_MAX || len(op.rewrites)>REWRITES_MAX || len(op.description)>DESCRIPTION_MAX {return nil,.Too_Large}
    if op.view=={} || (op.undone!={})!=(op.kind==.Undo) || !utf8.valid_string(op.description) {return nil,.Invalid_Argument}
    w:=writer_make(allocator)
    write_value(&w,Op_Head{magic=KAI_MAGIC,kind=op.kind,parents=u8(len(op.parents)),view=op.view,undone=op.undone,
        workspace=op.workspace,time=op.time,rewrites=u32(len(op.rewrites)),description=u32(len(op.description))})
    for p in op.parents {write_value(&w,p)}
    for rw in op.rewrites {write_value(&w,rw)}
    write_string(&w,op.description)
    if w.failed {return nil,.Out_Of_Memory}
    return w.data[:],.None
}

// The operation of bytes, checked; its slices point into bytes but parents
// and rewrites, which are in allocator.
op_decode :: proc(bytes:[]u8,allocator:=context.allocator) -> (op:Operation,error:Error) {
    r:=Reader{data=bytes}
    head:=read_value(&r,Op_Head)
    if r.short || head.magic!=KAI_MAGIC || head.kind>max(Op_Kind) {return {},.Corrupt}
    if head.view=={} || (head.undone!={})!=(head.kind==.Undo) || head.rewrites>REWRITES_MAX || head.description>DESCRIPTION_MAX {return {},.Corrupt}
    size:=u64(size_of(Op_Head))+u64(head.parents)*size_of(store.Hash)+u64(head.rewrites)*size_of(Rewrite)+u64(head.description)
    if size!=u64(len(bytes)) {return {},.Corrupt}
    op={kind=head.kind,view=head.view,undone=head.undone,workspace=head.workspace,time=head.time}
    e:runtime.Allocator_Error
    if op.parents,e=make([]store.Hash,head.parents,allocator);e!=nil {return {},.Out_Of_Memory}
    if op.rewrites,e=make([]Rewrite,head.rewrites,allocator);e!=nil {
        delete(op.parents,allocator)
        return {},.Out_Of_Memory
    }
    defer if error!=.None {
        delete(op.parents,allocator)
        delete(op.rewrites,allocator)
    }
    for &p,i in op.parents {
        p=read_value(&r,store.Hash)
        if p=={} || slice.contains(op.parents[:i],p) {return op,.Corrupt}
    }
    for &rw in op.rewrites {
        rw=read_value(&r,Rewrite)
        if rw.from=={} || rw.from==rw.to {return op,.Corrupt}
    }
    op.description=string(read_bytes(&r,int(head.description)))
    if r.short || !utf8.valid_string(op.description) {return op,.Corrupt}
    return op,.None
}

op_get :: proc(s:^store.Store,address:store.Hash,allocator:=context.allocator) -> (op:Operation,error:Error) {
    bytes:=object_get(s,address,.Operation,allocator) or_return
    return op_decode(bytes,allocator)
}

// A repository as one workspace sees it: the operation it stands on and its
// view, and the graph of what that view shows.
// A branch main took in as it moved forward: removed, or left where it is
// open in another folder. In the repository's allocator.
Branch_Taken :: struct {
    name,folder:string,
}

Repo :: struct {
    s:^store.Store,
    id:Repo_Id,
    workspace:Workspace_Id, // whose ref this value writes
    identity:Identity,
    merger:Merger,
    op:store.Hash,
    view_address:store.Hash,
    view:View,
    graph:Graph_Index,
    known:map[store.Hash]struct{}, // what other workspaces' refs name now that op descends from
    allocator:runtime.Allocator,
    namespace_bytes:[64]u8,
    namespace:string,
    ref_bytes:[64]u8,
    ref:string,
    turn:Lock,     // of the repository on this machine, while turns>0
    turns:int,     // repo_enter not left yet
    taken:[dynamic]Branch_Taken, // what main took in since someone said it (branches_taken)
    lost_bytes:[BRANCH_NAME_MAX]u8,
    lost:string,   // the branch this workspace was on when a merge of operations written apart gave it to another; "" none
    fits:proc(r:^Repo,tree:store.Hash) -> Error, // asked before an operation gives the workspace another tree to write (workspace_fits); nil: none is refused
    cut_commit:[TEST_ONLY]bool, // cuts the next commit after its objects, before its refs
}

@(private)
repo_names :: proc(r:^Repo) {
    prefix:=LOCAL_PREFIX
    copy(r.namespace_bytes[:],prefix)
    id:=r.id
    r.namespace=string(r.namespace_bytes[:len(prefix)+len(hex_text(id[:],r.namespace_bytes[len(prefix):]))])
    copy(r.ref_bytes[:],"ws-")
    ws:=r.workspace
    r.ref=string(r.ref_bytes[:3+len(hex_text(ws[:],r.ref_bytes[3:]))])
}

@(private)
repo_init :: proc(r:^Repo,s:^store.Store,id:Repo_Id,workspace:Workspace_Id,identity:Identity,drivers:[]Driver,allocator:runtime.Allocator) {
    r^={s=s,id=id,workspace=workspace,identity=identity,merger={s=s,drivers=drivers},allocator=allocator}
    view_init(&r.view,allocator)
    graph_init(&r.graph,allocator)
    r.known=make(map[store.Hash]struct{},allocator)
    r.taken=make([dynamic]Branch_Taken,allocator)
    repo_names(r)
}

// A new repository in s with one workspace, on main, whose commit is empty.
repo_create :: proc(r:^Repo,s:^store.Store,identity:Identity,workspace:Workspace_Id,drivers:[]Driver={},allocator:=context.allocator) -> (error:Error) {
    repo_init(r,s,random_id(Repo_Id),workspace,identity,drivers,allocator)
    defer if error!=.None {repo_close(r)}
    tx:=tx_begin(r) or_return
    empty:=tree_empty(s) or_return
    first:=commit_create(&tx,nil,empty,"") or_return
    if _,e:=append(&tx.view.heads,first);e!=nil {return .Out_Of_Memory}
    if _,e:=append(&tx.view.workspaces,View_Workspace{workspace,first});e!=nil {return .Out_Of_Memory}
    tx.on=BRANCH_DEFAULT
    view_branch_put(&tx.view,tx.on,first) or_return
    return tx_commit(&tx,.Workspace,"create the repository",genesis=true)
}

// Opens the repository id as workspace sees it, merging the operations other
// workspaces wrote apart.
repo_open :: proc(r:^Repo,s:^store.Store,id:Repo_Id,workspace:Workspace_Id,identity:Identity,drivers:[]Driver={},allocator:=context.allocator) -> (error:Error) {
    repo_init(r,s,id,workspace,identity,drivers,allocator)
    defer if error!=.None {repo_close(r)}
    return repo_refresh(r)
}

repo_close :: proc(r:^Repo) {
    lock_release(&r.turn)
    view_destroy(&r.view)
    graph_destroy(&r.graph)
    delete(r.known)
    branches_taken_clear(r)
    delete(r.taken)
    r^={}
}

// The working commit of this value's workspace.
repo_working :: proc(r:^Repo) -> Revision {return view_workspace(&r.view,r.workspace)}

// Takes the turn of the repository on this machine and moves to its newest
// operation, so what is checked and written until repo_leave no other
// workspace changes: every operation is written inside one. The system ends
// the turn of a process that ends. An inner one changes nothing.
repo_enter :: proc(r:^Repo) -> Error {
    if r.turns==0 {
        path:=strings.concatenate({r.s.root,"/",r.namespace,".lock"},context.temp_allocator)
        began:=time.tick_now()
        for {
            e:Error
            if r.turn,e=lock_take(path);e==.None {break}
            if e!=.Locked {return e}
            if time.tick_since(began)>REPO_WAIT {return .Busy}
            time.sleep(time.Millisecond)
        }
        r.turns=1
        if e:=repo_newer(r);e!=.None {
            repo_leave(r)
            return e
        }
        return .None
    }
    r.turns+=1
    return .None
}

repo_leave :: proc(r:^Repo) {
    r.turns-=1
    if r.turns==0 {lock_release(&r.turn)}
}

// Moves to the newest operations of every workspace: one, or the merge of
// those written apart, which this value writes.
repo_refresh :: proc(r:^Repo) -> Error {
    repo_enter(r) or_return
    repo_leave(r)
    return .None
}

// The branch this workspace was on, as far as it knew, goes to lost when the
// newest operation has it on none.
@(private)
repo_newer :: proc(r:^Repo) -> Error {
    was:string
    if r.op!={} {
        was=strings.clone(view_branch_of(&r.view,r.workspace),context.temp_allocator)
    } else if own,e:=store.ref_get(r.s,r.namespace,r.ref);e==.None {
        v:View
        view_init(&v,context.temp_allocator)
        if o,kept:=op_get_kept(r.s,own);kept && view_get(r.s,o.view,&v)==.None {was=view_branch_of(&v,r.workspace)}
    }
    repo_newest_load(r) or_return
    if was!="" && repo_working(r)!={} && view_branch_of(&r.view,r.workspace)=="" {
        r.lost=string(r.lost_bytes[:copy(r.lost_bytes[:],was)])
    }
    return .None
}

@(private)
repo_newest_load :: proc(r:^Repo) -> Error {
    refs,e:=store.ref_list(r.s,r.namespace,context.temp_allocator)
    if e!=.None {return store_error(e)}
    candidates:=make([dynamic]store.Hash,context.temp_allocator)
    known:=make([dynamic]store.Hash,context.temp_allocator)
    for ref in refs {
        if len(ref.name)<3 || ref.name[:3]!="ws-" || ref.hash==r.op || slice.contains(candidates[:],ref.hash) {continue}
        if _,f:=append(ref.hash in r.known ? &known : &candidates,ref.hash);f!=nil {return .Out_Of_Memory}
    }
    // Only what the refs name now stays known.
    clear(&r.known)
    for k in known {r.known[k]={}}
    if r.op!={} {
        if _,f:=append(&candidates,r.op);f!=nil {return .Out_Of_Memory}
    }
    if len(candidates)==0 {return .Missing}
    heads:=op_heads(r.s,candidates[:]) or_return
    for c in candidates {
        if !slice.contains(heads[:],c) && c!=r.op {r.known[c]={}}
    }
    if len(heads)==1 {
        if heads[0]==r.op {return .None}
        return repo_load(r,heads[0])
    }
    slice.sort_by(heads[:],hash_less)
    return op_heads_merge(r,heads[:])
}

// The newest operations of the log of the repository id, whatever workspace
// wrote them, and their views, read without a workspace, in the temp allocator.
repo_newest :: proc(s:^store.Store,id:Repo_Id) -> (ops:[]store.Hash,views:[]View,error:Error) {
    names:=Repo{id=id}
    repo_names(&names)
    refs,e:=store.ref_list(s,names.namespace,context.temp_allocator)
    if e!=.None {return nil,nil,store_error(e)}
    named:=make([dynamic]store.Hash,context.temp_allocator)
    for ref in refs {
        if !strings.has_prefix(ref.name,"ws-") {continue}
        if _,f:=append(&named,ref.hash);f!=nil {return nil,nil,.Out_Of_Memory}
    }
    newest:=op_heads(s,named[:]) or_return
    f:runtime.Allocator_Error
    if views,f=make([]View,len(newest),context.temp_allocator);f!=nil {return nil,nil,.Out_Of_Memory}
    for address,i in newest {
        o:=op_get(s,address,context.temp_allocator) or_return
        view_init(&views[i],context.temp_allocator)
        view_get(s,o.view,&views[i]) or_return
    }
    return newest[:],views,.None
}

// What the operations the log keeps from ops (op_retained) put in the place
// of revisions, one after another, in the temp allocator.
ops_rewrites :: proc(s:^store.Store,ops:[]store.Hash,revisions:[]Revision) -> (after:[dynamic]Revision,error:Error) {
    kept:=make([dynamic]store.Hash,context.temp_allocator)
    op_retained(s,ops,&kept) or_return
    to:=make(map[Revision][dynamic]Revision,context.temp_allocator)
    for address in kept {
        o:=op_get_kept(s,address) or_continue
        for x in o.rewrites {
            list:=to[x.from] or_else make([dynamic]Revision,context.temp_allocator)
            append(&list,x.to)
            to[x.from]=list
        }
    }
    after=make([dynamic]Revision,context.temp_allocator)
    append(&after,..revisions)
    seen:=make(map[Revision]struct{},context.temp_allocator)
    for at:=0;at<len(after);at+=1 {
        if after[at] in seen {continue}
        seen[after[at]]={}
        append(&after,..to[after[at]][:])
    }
    return after,.None
}

// The operations among candidates no other one descends from: one walk
// down from all of them at once.
@(private)
op_heads :: proc(s:^store.Store,candidates:[]store.Hash) -> (heads:[dynamic]store.Hash,error:Error) {
    heads=make([dynamic]store.Hash,context.temp_allocator)
    below:=make(map[store.Hash]struct{},context.temp_allocator)
    stack:=make([dynamic]store.Hash,context.temp_allocator)
    if _,e:=append(&stack,..candidates);e!=nil {return heads,.Out_Of_Memory}
    for len(stack)>0 {
        op:=op_get_kept(s,pop(&stack)) or_continue
        for p in op.parents {
            if p in below {continue}
            below[p]={}
            if _,e:=append(&stack,p);e!=nil {return heads,.Out_Of_Memory}
        }
    }
    for c in candidates {
        if c in below {continue}
        if _,e:=append(&heads,c);e!=nil {return heads,.Out_Of_Memory}
    }
    return heads,.None
}

// The ancestors of op, itself included.
@(private)
op_ancestors :: proc(s:^store.Store,op:store.Hash,out:^map[store.Hash]struct{}) -> Error {
    stack:=make([dynamic]store.Hash,context.temp_allocator)
    if _,e:=append(&stack,op);e!=nil {return .Out_Of_Memory}
    out[op]={}
    for len(stack)>0 {
        n:=pop(&stack)
        o:=op_get_kept(s,n) or_continue
        for p in o.parents {
            if p in out {continue}
            out[p]={}
            if _,e:=append(&stack,p);e!=nil {return .Out_Of_Memory}
        }
    }
    return .None
}

// The newest operation that both a and every operation in set descend from,
// walking a's ancestors breadth first.
@(private)
op_base :: proc(s:^store.Store,set:^map[store.Hash]struct{},a:store.Hash) -> (base:store.Hash,error:Error) {
    queue:=make([dynamic]store.Hash,context.temp_allocator)
    seen:=make(map[store.Hash]struct{},context.temp_allocator)
    if _,e:=append(&queue,a);e!=nil {return {},.Out_Of_Memory}
    for at:=0;at<len(queue);at+=1 {
        n:=queue[at]
        if n in set {return n,.None}
        o:=op_get_kept(s,n) or_continue
        for p in o.parents {
            if p in seen {continue}
            seen[p]={}
            if _,e:=append(&queue,p);e!=nil {return {},.Out_Of_Memory}
        }
    }
    return {},.Missing
}

// Writes the merge of operations written apart: each view merged into the
// first against their common operation.
@(private)
op_heads_merge :: proc(r:^Repo,heads:[]store.Hash) -> Error {
    first:=op_get(r.s,heads[0],context.temp_allocator) or_return
    merged:View
    view_init(&merged,context.temp_allocator)
    view_get(r.s,first.view,&merged) or_return
    ancestors:=make(map[store.Hash]struct{},context.temp_allocator)
    op_ancestors(r.s,heads[0],&ancestors) or_return
    for h in heads[1:] {
        base_op:=op_base(r.s,&ancestors,h) or_return
        b:=op_get(r.s,base_op,context.temp_allocator) or_return
        o:=op_get(r.s,h,context.temp_allocator) or_return
        base,theirs,out:View
        view_init(&base,context.temp_allocator)
        view_init(&theirs,context.temp_allocator)
        view_init(&out,context.temp_allocator)
        view_get(r.s,b.view,&base) or_return
        view_get(r.s,o.view,&theirs) or_return
        view_merge(&base,&merged,&theirs,&out) or_return
        merged=out
        op_ancestors(r.s,h,&ancestors) or_return
    }
    view_branches_settle(&merged) or_return
    tx:=Tx{r=r,view=merged}
    tx.rewrites=make([dynamic]Rewrite,context.temp_allocator)
    tx.refs=make([dynamic]store.Ref_Set,context.temp_allocator)
    tx.mapping=make(map[Revision][]Revision,context.temp_allocator)
    return tx_commit(&tx,.Merge,"merge operations written apart",parents=heads)
}

// An operation, or none when a prune dropped it and the store reclaimed it:
// the history below a prune ends there.
@(private)
op_get_kept :: proc(s:^store.Store,address:store.Hash) -> (op:Operation,ok:bool) {
    o,e:=op_get(s,address,context.temp_allocator)
    return o,e==.None
}

// Stands r on op.
@(private)
repo_load :: proc(r:^Repo,op:store.Hash) -> Error {
    o:=op_get(r.s,op,context.temp_allocator) or_return
    v:View
    view_init(&v,r.allocator)
    if e:=view_get(r.s,o.view,&v);e!=.None {
        view_destroy(&v)
        return e
    }
    view_destroy(&r.view)
    r.view=v
    r.op,r.view_address=op,o.view
    return graph_extend(&r.graph,r.s,r.view.heads[:])
}

// A transaction: the view one operation writes, in the temporary allocator,
// what it rewrote and the refs it moves besides its own.
Tx :: struct {
    r:^Repo,
    view:View,
    rewrites:[dynamic]Rewrite,
    mapping:map[Revision][]Revision, // what a rewritten or abandoned commit's children move onto
    refs:[dynamic]store.Ref_Set,
    on:string,                       // the branch this workspace is on after it, in the temp allocator: the one it was on unless set
}

// Takes the turn for an operation on revisions of the view of before, and
// moves those that name the working commit to what stands in its place now:
// Busy when the newest view shows one no more. The caller leaves (repo_leave).
repo_enter_on :: proc(r:^Repo,revisions:..^Revision) -> (error:Error) {
    was:=repo_working(r)
    repo_enter(r) or_return
    defer if error!=.None {repo_leave(r)}
    graph_extend(&r.graph,r.s,r.view.heads[:]) or_return
    for x in revisions {
        if x^==was {x^=repo_working(r)}
        if !graph_reaches(&r.graph,r.view.heads[:],x^) {return .Busy}
    }
    return .None
}

tx_begin :: proc(r:^Repo) -> (tx:Tx,error:Error) {
    tx.r=r
    tx.view=view_clone(&r.view,context.temp_allocator) or_return
    tx.on=strings.clone(view_branch_of(&r.view,r.workspace),context.temp_allocator)
    tx.rewrites=make([dynamic]Rewrite,context.temp_allocator)
    tx.mapping=make(map[Revision][]Revision,context.temp_allocator)
    tx.refs=make([dynamic]store.Ref_Set,context.temp_allocator)
    return tx,.None
}

// Writes the view and the operation and points this workspace's ref at it,
// with the transaction's other refs: one commit of the store.
tx_commit :: proc(tx:^Tx,kind:Op_Kind,description:string,undone:=store.Hash{},parents:[]store.Hash=nil,genesis:=false,at:=i64(0)) -> Error {
    r:=tx.r
    assert(genesis || r.turns>0,"an operation is written in the turn of its workspace")
    tx_rebase_descendants(tx) or_return
    if kind!=.Merge {branches_apart(tx) or_return} // a merge settled its own
    heads_enforce(tx) or_return
    if working:=view_workspace(&tx.view,r.workspace);r.fits!=nil && working!={} {
        #partial switch kind {
        case .New,.Restore,.Undo,.Workspace:
            c:=commit_get(r.s,working,context.temp_allocator) or_return
            r.fits(r,c.tree) or_return
        }
    }
    view_address:=view_put(r.s,&tx.view) or_return
    own:=[1]store.Hash{r.op}
    op:=Operation{kind=kind,view=view_address,undone=undone,workspace=r.workspace,time=at!=0?at:time.now()._nsec,rewrites=tx.rewrites[:],description=description}
    op.parents=parents!=nil ? parents : genesis ? nil : own[:]
    bytes:=op_encode(&op,context.temp_allocator) or_return
    address:=object_put(r.s,.Operation,bytes) or_return
    if _,e:=append(&tx.refs,store.Ref_Set{r.namespace,r.ref,address});e!=nil {return .Out_Of_Memory}
    when ODIN_TEST {
        if r.cut_commit[0] {
            r.cut_commit[0]=false
            return .Io
        }
    }
    if e:=store.refs_set(r.s,tx.refs[:]);e!=.None {return store_error(e)}
    v:=view_clone(&tx.view,r.allocator) or_return
    view_destroy(&r.view)
    r.view=v
    r.op,r.view_address=address,view_address
    return graph_extend(&r.graph,r.s,r.view.heads[:])
}

// A new commit in the transaction: its revision.
commit_create :: proc(tx:^Tx,parents:[]Revision,tree:store.Hash,description:string,id:=Commit_Id{},created:=i64(0)) -> (revision:Revision,error:Error) {
    now:=time.now()._nsec
    c:=Commit{id=id,tree=tree,author=tx.r.identity.key,created=created,written=now,parents=parents,description=description}
    if c.id==({}) {c.id=random_id(Commit_Id)}
    if c.created==0 {c.created=now}
    revision=commit_put(tx.r.s,&c,&tx.r.identity) or_return
    return
}

// Makes identity the author of c, which another key may have signed: that
// one stays among its coauthors, in the temp allocator.
commit_sign_as :: proc(c:^Commit,identity:^Identity) -> Error {
    if c.author==identity.key {return .None}
    if !slice.contains(c.coauthors,c.author) && len(c.coauthors)<COAUTHORS_MAX {
        coauthors,e:=make([]Key,len(c.coauthors)+1,context.temp_allocator)
        if e!=nil {return .Out_Of_Memory}
        copy(coauthors,c.coauthors)
        coauthors[len(c.coauthors)]=c.author
        c.coauthors=coauthors
    }
    c.author=identity.key
    return .None
}

// The tree of parents merged: one parent's tree, or the merge of all of them
// against their merge bases.
parents_tree :: proc(r:^Repo,parents:[]Revision) -> (tree:store.Hash,error:Error) {
    if len(parents)==0 {return tree_empty(r.s)}
    graph_extend(&r.graph,r.s,parents) or_return
    tree=r.graph.trees[r.graph.lookup[parents[0]]]
    bases:=make([dynamic]Revision,context.temp_allocator)
    for p,k in parents[1:] {
        graph_merge_bases(&r.graph,parents[k],p,&bases) or_return
        base:store.Hash
        if len(bases)>0 {base=r.graph.trees[r.graph.lookup[bases[0]]]}
        tree=tree_merge3(&r.merger,base,tree,r.graph.trees[r.graph.lookup[p]]) or_return
    }
    return
}

// Replaces from by to everywhere the view names it, and records it.
tx_rewrite :: proc(tx:^Tx,from,to:Revision) -> Error {
    if _,e:=append(&tx.rewrites,Rewrite{from,to});e!=nil {return .Out_Of_Memory}
    for &h in tx.view.heads {if h==from {h=to}}
    for &w in tx.view.workspaces {if w.revision==from {w.revision=to}}
    for &b in tx.view.branches {
        for &a in b.terms.adds {if a==from {a=to}}
        for &x in b.terms.removes {if x==from {x=to}}
    }
    moved,e:=make([]Revision,1,context.temp_allocator)
    if e!=nil {return .Out_Of_Memory}
    moved[0]=to
    tx.mapping[from]=moved
    return .None
}

// Rewrites every visible commit that descends from a rewritten one onto
// what it was rewritten to, in topological order, its tree rebased.
@(private)
tx_rebase_descendants :: proc(tx:^Tx) -> Error {
    if len(tx.mapping)==0 {return .None}
    r:=tx.r
    g:=&r.graph
    // What the view showed before the transaction.
    graph_extend(g,r.s,r.view.heads[:]) or_return
    visible:=make([]bool,len(g.revisions),context.temp_allocator)
    stack:=make([dynamic]u32,context.temp_allocator)
    for h in r.view.heads {
        index,found:=g.lookup[h]
        if !found {continue}
        visible[index]=true
        if _,e:=append(&stack,index);e!=nil {return .Out_Of_Memory}
    }
    for len(stack)>0 {
        n:=pop(&stack)
        for p in graph_parents(g,n) {
            if visible[p] {continue}
            visible[p]=true
            if _,e:=append(&stack,p);e!=nil {return .Out_Of_Memory}
        }
    }
    count:=len(visible)
    for index in 0..<count {
        if !visible[index] {continue}
        revision:=g.revisions[index]
        if revision in tx.mapping {continue}
        old_parents:=make([dynamic]Revision,context.temp_allocator)
        new_parents:=make([dynamic]Revision,context.temp_allocator)
        moved:=false
        for p in graph_parents(g,u32(index)) {
            pr:=g.revisions[p]
            if _,e:=append(&old_parents,pr);e!=nil {return .Out_Of_Memory}
            if to,found:=tx.mapping[pr];found {
                moved=true
                for t in to {
                    if t!={} && !slice.contains(new_parents[:],t) {
                        if _,e:=append(&new_parents,t);e!=nil {return .Out_Of_Memory}
                    }
                }
                continue
            }
            if !slice.contains(new_parents[:],pr) {
                if _,e:=append(&new_parents,pr);e!=nil {return .Out_Of_Memory}
            }
        }
        if !moved {continue}
        c:=commit_get(r.s,revision,context.temp_allocator) or_return
        from_tree:=parents_tree(r,old_parents[:]) or_return
        onto_tree:=parents_tree(r,new_parents[:]) or_return
        tree:=tree_rebase(&r.merger,c.tree,from_tree,onto_tree) or_return
        c.parents=new_parents[:]
        c.tree=tree
        c.written=time.now()._nsec
        commit_sign_as(&c,&r.identity) or_return
        rewritten:=commit_put(r.s,&c,&r.identity) or_return
        graph_extend(g,r.s,{rewritten}) or_return
        tx_rewrite(tx,revision,rewritten) or_return
    }
    return .None
}

// A view says who is on a branch by the working commit it names. So one left on
// a commit another workspace works on, which is not on it, gets an empty
// commit of its own on top of that one.
@(private)
branches_apart :: proc(tx:^Tx) -> Error {
    r:=tx.r
    for w in tx.view.workspaces {
        on:=w.id==r.workspace?tx.on:view_branch_of(&r.view,w.id)
        for &b in tx.view.branches {
            at,resolved:=terms_resolved(&b.terms)
            if !resolved || at!=w.revision || b.name==on {continue}
            parents:=[1]Revision{at}
            tree:=parents_tree(r,parents[:]) or_return
            rest:=commit_create(tx,parents[:],tree,"") or_return
            view_branch_put(&tx.view,b.name,rest) or_return
            if _,e:=append(&tx.view.heads,rest);e!=nil {return .Out_Of_Memory}
        }
    }
    return .None
}

// Keeps as heads only the visible commits no other head descends from.
@(private)
heads_enforce :: proc(tx:^Tx) -> Error {
    g:=&tx.r.graph
    graph_extend(g,tx.r.s,tx.view.heads[:]) or_return
    for w in tx.view.workspaces {
        if !slice.contains(tx.view.heads[:],w.revision) {
            graph_extend(g,tx.r.s,{w.revision}) or_return
            if _,e:=append(&tx.view.heads,w.revision);e!=nil {return .Out_Of_Memory}
        }
    }
    slice.sort_by(tx.view.heads[:],hash_less)
    kept:=make([dynamic]Revision,context.temp_allocator)
    for h,k in tx.view.heads {
        if h=={} || (k>0 && tx.view.heads[k-1]==h) {continue}
        below:=false
        for other in tx.view.heads {
            if other!=h && other!={} && graph_is_ancestor(g,h,other) {below=true;break}
        }
        if !below {
            if _,e:=append(&kept,h);e!=nil {return .Out_Of_Memory}
        }
    }
    clear(&tx.view.heads)
    if _,e:=append(&tx.view.heads,..kept[:]);e!=nil {return .Out_Of_Memory}
    return .None
}

// What a new working commit takes in: the merge of its parents, or that without
// what one commit did. Its description is of a commit that closes under a new
// working commit, unless its files hold a conflict: then it waits in the
// working copy.
Take :: struct {
    what:string,      // what the operation says it did; "" for no take
    without:Revision, // the commit whose changes its files lose; zero for a merge
}

// tree without what the commit revision did to its parents.
tree_without :: proc(r:^Repo,tree:store.Hash,revision:Revision) -> (result:store.Hash,error:Error) {
    c:=commit_get(r.s,revision,context.temp_allocator) or_return
    return tree_merge3(&r.merger,c.tree,tree,parents_tree(r,c.parents) or_return)
}

// A new empty commit on parents, made this workspace's working copy. closing,
// when given, describes the working commit it leaves, in the same operation:
// a parent that names that commit is the commit as described. closed, when
// given with closing, is the revision of the working commit the operation
// leaves in its place instead of writing one (commit_close wrote it ahead, or
// it is the working commit itself): Stale when it is no revision of it. A
// working commit it leaves empty and undescribed, that nothing else stands on
// or names, goes from the view: its parent is visible in its place. onto: the
// branch the workspace is on after it, made when there is none; "" for none,
// nil for the one it was on, which comes along. The one it leaves stays where
// the workspace stood, with the working commit when that one holds something.
// Invalid_Argument when another workspace is on onto, Busy when it moved to
// where parents do not reach.
commit_new :: proc(r:^Repo,parents:[]Revision,description:="",closing:Maybe(string)=nil,closed:=Revision{},onto:Maybe(string)=nil,take:=Take{}) -> (revision:Revision,error:Error) {
    if len(parents)==0 || len(parents)>PARENTS_MAX {return {},.Invalid_Argument}
    on:[PARENTS_MAX]Revision
    copy(on[:],parents)
    parents:=on[:len(parents)]
    // The turn replaces the view, which onto may be a name of.
    onto:=onto
    if name,given:=onto.?;given {onto=strings.clone(name,context.temp_allocator)}
    before:=repo_working(r)
    repo_enter(r) or_return
    defer repo_leave(r)
    left:=repo_working(r)
    for &p in parents {
        if p==before {p=left}
    }
    tx:=tx_begin(r) or_return
    if text,given:=closing.?;given {
        if left=={} {return {},.Stale}
        closed:=closed
        if closed=={} {
            closed=commit_rewrite(&tx,left,text,{}) or_return
        } else if closed!=left {
            was:=commit_get(r.s,left,context.temp_allocator) or_return
            now:=commit_get(r.s,closed,context.temp_allocator) or_return
            if now.id!=was.id || !slice.equal(now.parents,was.parents) {return {},.Stale}
            tx_rewrite(&tx,left,closed) or_return
        }
        for &p in parents {
            if p==left {p=closed}
        }
        left=closed
    }
    tree:=parents_tree(r,parents) or_return
    if take.without!={} {tree=tree_without(r,tree,take.without) or_return}
    revision=commit_create(&tx,parents,tree,description) or_return
    if take.what!="" && description!="" {
        totals:=tree_totals(r.s,tree) or_return
        if totals.conflicts==0 {revision=commit_create(&tx,{revision},tree,"") or_return}
    }
    was:=view_branch_of(&r.view,r.workspace)
    branch:=onto.? or_else was
    if branch!=was {
        if _,open:=branch_folder(r,branch);open || (branch!="" && !branch_name_valid(branch)) {return {},.Invalid_Argument}
        if b:=view_branch(&r.view,branch);b!=nil {
            stands:=branch_stands(r,b) or_return
            graph_extend(&r.graph,r.s,parents) or_return
            graph_extend(&r.graph,r.s,{stands} if stands!={} else b.terms.adds[:]) or_return
            for a in ([]Revision{stands} if stands!={} else b.terms.adds[:]) {
                if !graph_reaches(&r.graph,parents,a) {return {},.Busy}
            }
        }
        if was!="" {view_branch_put(&tx.view,was,working_left(&tx,left) or_return) or_return}
    }
    workspace_point(&tx,r.workspace,revision) or_return
    if branch!="" {view_branch_put(&tx.view,branch,revision) or_return}
    tx.on=branch
    if _,e:=append(&tx.view.heads,revision);e!=nil {return {},.Out_Of_Memory}
    if left!={} && !slice.contains(parents,left) {working_abandon(&tx,left) or_return}
    what:=take.what!=""?take.what:"new commit"
    if name:=onto.? or_else "";name!="" {what=strings.concatenate({"switch to ",name},context.temp_allocator)}
    if text,given:=closing.?;given && text!="" {
        line:=text
        if cut:=strings.index_byte(line,'\n');cut>=0 {line=line[:cut]}
        what=strings.concatenate({"commit: ",line},context.temp_allocator)
    }
    gone:=branches_taken(&tx) or_return
    tx_commit(&tx,.New,what) or_return
    for x in gone {
        name,ne:=strings.clone(x.name,r.allocator)
        folder,fe:=strings.clone(x.folder,r.allocator)
        if ne!=nil || fe!=nil {break} // it goes unsaid: the operation is written
        append(&r.taken,Branch_Taken{name,folder})
    }
    return
}

// Drops from the view the branches main takes in as tx moves it forward
// (graph_taken): every commit of theirs is main's. Those protected stay and go
// unsaid. Those open in another folder stay, and come with it. None while the commit main moves to holds a
// conflict. In the temp allocator.
@(private)
branches_taken :: proc(tx:^Tx) -> (taken:[]Branch_Taken,error:Error) {
    r:=tx.r
    before,after:=view_branch(&r.view,BRANCH_DEFAULT),view_branch(&tx.view,BRANCH_DEFAULT)
    if before==nil || after==nil {return}
    old:=branch_stands(r,&r.view,before) or_return
    new:=branch_stands(r,&tx.view,after) or_return
    if new=={} {return}
    c:=commit_get(r.s,new,context.temp_allocator) or_return
    totals:=tree_totals(r.s,c.tree) or_return
    if totals.conflicts>0 {return}
    names:=make([dynamic]string,context.temp_allocator)
    tips:=make([dynamic]Revision,context.temp_allocator)
    for &b in tx.view.branches {
        at,resolved:=terms_resolved(&b.terms)
        if !resolved || at=={} || b.name==BRANCH_DEFAULT || b.name==tx.on || b.protected {continue}
        // One a workspace is on holds what that one did not commit too.
        if view_branch_workspace(&tx.view,b.name)!={} {at=working_left(tx,at) or_return}
        append(&names,strings.clone(b.name,context.temp_allocator))
        append(&tips,at)
    }
    into:=graph_taken(&r.graph,r.s,old,new,tips[:]) or_return
    out:=make([dynamic]Branch_Taken,context.temp_allocator)
    for name,i in names {
        if !into[i] {continue}
        folder,open:=branch_folder(r,name)
        if !open {view_branch_drop(&tx.view,name)}
        append(&out,Branch_Taken{name,folder})
    }
    return out[:],.None
}

// Forgets what main took in, once someone said it.
branches_taken_clear :: proc(r:^Repo) {
    for x in r.taken {
        delete(x.name,r.allocator)
        delete(x.folder,r.allocator)
    }
    clear(&r.taken)
}

// Takes the commit left out of the view's heads when it is empty: no file of
// its own, no description, at most one parent, no branch and no workspace
// on it, and no visible commit on top of it.
@(private)
working_abandon :: proc(tx:^Tx,left:Revision) -> Error {
    at,head:=slice.linear_search(tx.view.heads[:],left)
    if !head {return .None}
    for w in tx.view.workspaces {
        if w.revision==left {return .None}
    }
    for &b in tx.view.branches {
        if slice.contains(b.terms.adds[:],left) {return .None}
    }
    c:=commit_get(tx.r.s,left,context.temp_allocator) or_return
    if !(commit_empty(tx.r,&c) or_return) {return .None}
    if len(c.parents)==1 {
        tx.view.heads[at]=c.parents[0]
    } else {
        ordered_remove(&tx.view.heads,at)
    }
    return .None
}

// Whether c holds nothing: no file of its own, no description, at most one
// parent, and no Nexus code its parent does not have.
commit_empty :: proc(r:^Repo,c:^Commit) -> (empty:bool,error:Error) {
    if c.description!="" || len(c.parents)>1 {return false,.None}
    if code:=commit_code(c);code!={} && code!=(parents_code(r.s,c.parents) or_return) {return false,.None}
    base:=parents_tree(r,c.parents) or_return
    return base==c.tree,.None
}

// Where a branch stays when the workspace on it leaves the working commit
// left: there when it holds something or is the first, else at its parent.
@(private)
working_left :: proc(tx:^Tx,left:Revision) -> (at:Revision,error:Error) {
    c:=commit_get(tx.r.s,left,context.temp_allocator) or_return
    if len(c.parents)==0 || !(commit_empty(tx.r,&c) or_return) {return left,.None}
    return c.parents[0],.None
}

@(private)
workspace_point :: proc(tx:^Tx,id:Workspace_Id,revision:Revision) -> Error {
    for &w in tx.view.workspaces {
        if w.id==id {
            w.revision=revision
            return .None
        }
    }
    if _,e:=append(&tx.view.workspaces,View_Workspace{id,revision});e!=nil {return .Out_Of_Memory}
    return .None
}

// Rewrites revision with another description or tree (zero keeps it): the
// new revision. Its descendants move onto it.
@(private)
commit_rewrite :: proc(tx:^Tx,revision:Revision,description:Maybe(string),tree:store.Hash) -> (rewritten:Revision,error:Error) {
    rewritten=commit_written(tx.r,revision,description,tree) or_return
    tx_rewrite(tx,revision,rewritten) or_return
    return
}

// revision with another description or tree (zero keeps it), written to the
// store and named by no view.
@(private)
commit_written :: proc(r:^Repo,revision:Revision,description:Maybe(string),tree:store.Hash) -> (written:Revision,error:Error) {
    c:=commit_get(r.s,revision,context.temp_allocator) or_return
    if d,given:=description.?;given {c.description=d}
    if tree!={} {c.tree=tree}
    c.written=time.now()._nsec
    commit_sign_as(&c,&r.identity) or_return
    return commit_put(r.s,&c,&r.identity)
}

// The working commit as closing describes it, written to the store and kept
// there, while the view and the operation log stay as they are: what a
// publish sends before commit_new, given it as closed, makes it the operation.
commit_close :: proc(r:^Repo,closing:string) -> (closed:Revision,error:Error) {
    working:=repo_working(r)
    if working=={} {return {},.Stale}
    closed=commit_written(r,working,closing,{}) or_return
    return closed,store_error(store.commit(r.s))
}

commit_describe :: proc(r:^Repo,revision:Revision,description:string) -> (rewritten:Revision,error:Error) {
    revision:=revision
    repo_enter_on(r,&revision) or_return
    defer repo_leave(r)
    tx:=tx_begin(r) or_return
    rewritten=commit_rewrite(&tx,revision,description,{}) or_return
    tx_commit(&tx,.Describe,"describe commit") or_return
    return
}

// Gives revision the tree of another commit; with paths, only the files at
// and under them, which it holds after as the other commit does. A path that
// is none of the project, or that names no file of either commit, is an
// Invalid_Argument that says why in refused, in the temp allocator.
commit_restore :: proc(r:^Repo,revision:Revision,from:Revision,paths:[]string=nil,refused:^string=nil) -> (rewritten:Revision,error:Error) {
    revision:=revision
    repo_enter_on(r,&revision) or_return
    defer repo_leave(r)
    source:=commit_get(r.s,from,context.temp_allocator) or_return
    tree:=source.tree
    if len(paths)>0 {
        c:=commit_get(r.s,revision,context.temp_allocator) or_return
        files:=make([dynamic]File,context.temp_allocator)
        taken:=make([dynamic]File,context.temp_allocator)
        tree_files(r.s,c.tree,&files,context.temp_allocator) or_return
        tree_files(r.s,source.tree,&taken,context.temp_allocator) or_return
        picked :: proc(path:string,paths:[]string) -> bool {
            for p in paths {
                if path_under(path,p) {return true}
            }
            return false
        }
        for p in paths {
            if !path_valid(p) {return {},refuse(refused,p,PATH_REFUSED)}
            single:=[1]string{p}
            named:=false
            for list in ([2][]File{files[:],taken[:]}) {
                for f in list {named||=picked(f.path,single[:])}
            }
            if !named {return {},refuse(refused,p,": neither commit holds a file at or under it: name a path its diff lists")}
        }
        #reverse for f,k in files {
            if picked(f.path,paths) {unordered_remove(&files,k)}
        }
        kept:=make(map[File_Id]struct{},context.temp_allocator)
        for f in files {kept[f.id]={}}
        for &f in taken {
            if !picked(f.path,paths) {continue}
            // One the commit moved out of what is restored is another file from now on.
            if f.id in kept {f.id={}}
            if _,e:=append(&files,f);e!=nil {return {},.Out_Of_Memory}
        }
        slice.sort_by(files[:],proc(a,b:File) -> bool {return a.path<b.path})
        tree=tree_build(r.s,files[:]) or_return
    }
    tx:=tx_begin(r) or_return
    rewritten=commit_rewrite(&tx,revision,nil,tree) or_return
    tx_commit(&tx,.Restore,"restore commit") or_return
    return
}

// Merges into the files of revision what the commit from did to its parents,
// and names who made it among the coauthors: the same revision when it holds
// that already. What does not merge is a conflict in its files, and Code_Apart
// in its Nexus code. what: the operation, which one undo takes back whole.
commit_take :: proc(r:^Repo,revision,from:Revision,what:string) -> (rewritten:Revision,error:Error) {
    revision:=revision
    repo_enter_on(r,&revision) or_return
    defer repo_leave(r)
    c:=commit_get(r.s,revision,context.temp_allocator) or_return
    taken:=commit_get(r.s,from,context.temp_allocator) or_return
    before:=parents_tree(r,taken.parents) or_return
    tree:=tree_merge3(&r.merger,before,c.tree,taken.tree) or_return
    same,attached:=tree==c.tree,c.attachments
    c.tree,c.written=tree,time.now()._nsec
    commit_sign_as(&c,&r.identity) or_return
    commit_sign_as(&taken,&r.identity) or_return // its author goes among its coauthors, which join
    commit_join(&c,&taken,parents_code(r.s,taken.parents) or_return) or_return
    if same && slice.equal(c.attachments,attached) {return revision,.None}
    tx:=tx_begin(r) or_return
    rewritten=commit_put(r.s,&c,&r.identity) or_return
    tx_rewrite(&tx,revision,rewritten) or_return
    tx_commit(&tx,.Restore,what) or_return
    return
}

// Whether path is p or a file under the folder p.
path_under :: proc(path,p:string) -> bool {
    return path==p || (len(path)>len(p) && path[len(p)]=='/' && strings.has_prefix(path,p))
}

// What refuses a path that path_valid does.
@(private)
NAME_REFUSED :: "a name that does not work on every system"
@(private)
PATH_REFUSED :: ": not a path of the project: relative, with forward slashes, no empty, . or .. part"

@(private)
refuse :: proc(refused:^string,parts:..string) -> Error {
    if refused!=nil {refused^=strings.concatenate(parts,context.temp_allocator)}
    return .Invalid_Argument
}

// The tree of the first half of a split of c: its parents' tree with what c
// did to the picked paths.
@(private)
split_tree :: proc(r:^Repo,c:^Commit,paths:[]string,refused:^string) -> (tree:store.Hash,error:Error) {
    base:=parents_tree(r,c.parents) or_return
    diffs:=make([dynamic]Diff,context.temp_allocator)
    tree_diff(r.s,base,c.tree,&diffs,context.temp_allocator) or_return
    picked:=make([]bool,len(diffs),context.temp_allocator)
    for p in paths {
        hit:=false
        for d,k in diffs {
            if path_under(d.path,p) {picked[k],hit=true,true}
        }
        if !hit {return {},refuse(refused,p,": the commit did not add, change or remove it: pick what its diff lists")}
    }
    if !slice.contains(picked,false) {return {},refuse(refused,"every file the commit touched is picked: leave at least one to the second commit")}

    files:=make([dynamic]File,context.temp_allocator)
    tree_files(r.s,base,&files,context.temp_allocator) or_return
    slice.sort_by(files[:],proc(a,b:File) -> bool {return a.path<b.path})
    for d,k in diffs {
        if !picked[k] {continue}
        at,found:=slice.binary_search_by(files[:],d.path,proc(f:File,path:string) -> slice.Ordering {return slice.cmp(f.path,path)})
        after:=d.after
        after.path=d.path
        switch {
        case d.after.address=={}: if found {ordered_remove(&files,at)}
        case found: files[at]=after
        case:
            if _,e:=inject_at(&files,at,after);e!=nil {return {},.Out_Of_Memory}
        }
    }
    clash:[2]string
    tree,error=tree_build(r.s,files[:],clash=&clash)
    if error==.Invalid_Argument && clash[0]!="" {
        return {},refuse(refused,clash[0]," and ",clash[1],": the first commit would hold a file and a folder of one name, or two names that differ only in case: pick both or neither")
    }
    return
}

// Splits revision in two by paths, each a file it added, changed or removed,
// or a folder whose files under it go too. The first keeps its id, created
// time, parents and description (description, when given, replaces it) and
// takes from it only the picked files over its parents' tree; the second, a
// new commit on the first with no description, keeps its whole tree, and what
// pointed at revision (children, heads, branches, workspaces) moves onto it.
// Both keep its coauthors and attachments, with its author among the
// coauthors when another key signs them. A working copy split this way keeps its files.
// The second takes the commit's private files and the first its parents',
// since no private path is picked. An Invalid_Argument says why in refused,
// in the temp allocator.
commit_split :: proc(r:^Repo,revision:Revision,paths:[]string,description:Maybe(string)=nil,refused:^string=nil) -> (first,second:Revision,error:Error) {
    if len(paths)==0 {return {},{},refuse(refused,"no path picked: name the files or folders the first commit takes")}
    for p in paths {
        if !path_valid(p) {return {},{},refuse(refused,p,PATH_REFUSED)}
    }
    revision:=revision
    repo_enter_on(r,&revision) or_return
    defer repo_leave(r)
    c:=commit_get(r.s,revision,context.temp_allocator) or_return
    tree:=split_tree(r,&c,paths,refused) or_return

    now:=time.now()._nsec
    tx:=tx_begin(r) or_return
    head:=c
    commit_sign_as(&head,&r.identity) or_return
    head.tree,head.written=tree,now
    if d,given:=description.?;given {head.description=d}
    first=commit_put(r.s,&head,&r.identity) or_return
    parents:=[1]Revision{first}
    rest:=Commit{id=random_id(Commit_Id),tree=c.tree,author=r.identity.key,created=now,written=now,parents=parents[:],coauthors=head.coauthors,attachments=c.attachments}
    second=commit_put(r.s,&rest,&r.identity) or_return
    if _,e:=append(&tx.rewrites,Rewrite{revision,first});e!=nil {return {},{},.Out_Of_Memory}
    tx_rewrite(&tx,revision,second) or_return
    tx_commit(&tx,.Rewrite,"split commit") or_return
    return
}

// Takes revision, a commit on one other, out of the view: its children and what
// names it move onto its parent. against: the closed commit that would hold a
// conflict without it, which refuses it as Invalid_Argument; the working copy
// of a workspace takes one, for a person to settle.
commit_drop :: proc(r:^Repo,revision:Revision,what:string) -> (against:Revision,error:Error) {
    revision:=revision
    repo_enter_on(r,&revision) or_return
    defer repo_leave(r)
    c:=commit_get(r.s,revision,context.temp_allocator) or_return
    if len(c.parents)!=1 {return {},.Invalid_Argument}
    tx:=tx_begin(r) or_return
    tx_rewrite(&tx,revision,c.parents[0]) or_return
    against=tx_conflicted(&tx) or_return
    if against!={} {return against,.Invalid_Argument}
    return {},tx_commit(&tx,.Restore,what)
}

// Gives last, the only parent of the working copy, the working copy's files,
// and description when given; the working copy starts anew on it. against, as
// of commit_drop: a commit of another branch on last.
commit_amend :: proc(r:^Repo,last:Revision,description:Maybe(string)) -> (amended,against:Revision,error:Error) {
    repo_enter(r) or_return
    defer repo_leave(r)
    working:=repo_working(r)
    if working=={} {return {},{},.Stale}
    mine:=commit_get(r.s,working,context.temp_allocator) or_return
    if len(mine.parents)!=1 || mine.parents[0]!=last {return {},{},.Busy}
    c:=commit_get(r.s,last,context.temp_allocator) or_return
    if text,given:=description.?;given {c.description=text}
    c.tree,c.written=mine.tree,time.now()._nsec
    commit_join(&c,&mine,commit_code(&c)) or_return // mine stands on c: its code is the later
    commit_sign_as(&c,&r.identity) or_return
    tx:=tx_begin(r) or_return
    amended=commit_put(r.s,&c,&r.identity) or_return
    tx_rewrite(&tx,last,amended) or_return
    tx_rewrite(&tx,working,commit_create(&tx,{amended},c.tree,"") or_return) or_return
    against=tx_conflicted(&tx) or_return
    if against!={} {return {},against,.Invalid_Argument}
    return amended,{},tx_commit(&tx,.Rewrite,"amend commit")
}

// A closed commit that a rewrite in the transaction gave a conflict, zero when
// none did. The working commits of the workspaces are not closed.
@(private)
tx_conflicted :: proc(tx:^Tx) -> (revision:Revision,error:Error) {
    s:=tx.r.s
    tx_rebase_descendants(tx) or_return
    next: for from,to in tx.mapping {
        for w in tx.view.workspaces {if w.revision==to[0] {continue next}}
        was:=commit_get(s,from,context.temp_allocator) or_return
        now:=commit_get(s,to[0],context.temp_allocator) or_return
        before:=tree_totals(s,was.tree) or_return
        after:=tree_totals(s,now.tree) or_return
        if after.conflicts>before.conflicts {return from,.None}
    }
    return
}

// Records tree as this workspace's working copy: what a snapshot writes. The
// same revision when the tree did not change. A Snapshot is what the files
// hold; merged, a Files, is what they are to hold (workspace_snapshot). what,
// when given, is the command that wrote them, whose own operation it is.
commit_snapshot :: proc(r:^Repo,tree:store.Hash,merged:=false,what:="") -> (revision:Revision,error:Error) {
    repo_enter(r) or_return
    defer repo_leave(r)
    working:=repo_working(r)
    if working=={} {return {},.Stale}
    c:=commit_get(r.s,working,context.temp_allocator) or_return
    if c.tree==tree {return working,.None}
    tx:=tx_begin(r) or_return
    revision=commit_rewrite(&tx,working,nil,tree) or_return
    switch {
    case what!="": tx_commit(&tx,.Rewrite,what) or_return
    case merged: tx_commit(&tx,.Files,"merge the files on disk") or_return
    case: tx_commit(&tx,.Snapshot,"snapshot working copy") or_return
    }
    return
}

// Drops branches that came down to nothing.
@(private)
branches_prune :: proc(v:^View) {
    for k:=0;k<len(v.branches); {
        b:=&v.branches[k]
        if value,resolved:=terms_resolved(&b.terms);resolved && value=={} {
            delete(b.name,v.branches.allocator)
            terms_destroy(&b.terms)
            ordered_remove(&v.branches,k)
            continue
        }
        if value,resolved:=terms_resolved(&b.terms);resolved && len(b.terms.adds)>1 {
            clear(&b.terms.adds)
            clear(&b.terms.removes)
            append(&b.terms.adds,value)
        }
        k+=1
    }
}

// The commit the branch b stands at: the one it names or, while a workspace is
// on it, the parent of that one's working commit. Zero before its first
// commit and while it is in conflict.
branch_stands :: proc {branch_stands_now,branch_stands_in}

@(private)
branch_stands_now :: proc(r:^Repo,b:^Branch) -> (revision:Revision,error:Error) {return branch_stands_in(r,&r.view,b)}

@(private)
branch_stands_in :: proc(r:^Repo,v:^View,b:^Branch) -> (revision:Revision,error:Error) {
    at,resolved:=terms_resolved(&b.terms)
    if !resolved {return {},.None}
    for w in v.workspaces {
        if w.revision!=at {continue}
        c:=commit_get(r.s,at,context.temp_allocator) or_return
        return len(c.parents)>0?c.parents[0]:{},.None
    }
    return at,.None
}

// The folder of the workspace that is on the branch name, in the temp
// allocator: open false when none is, or its folder is gone and holds the
// branch no more.
branch_folder :: proc(r:^Repo,name:string) -> (folder:string,open:bool) {
    if name=="" {return}
    id:=view_branch_workspace(&r.view,name)
    if id=={} {return}
    folder,open=workspace_folder(r.s,r.id,id)
    return open?folder:"",open
}

// Makes the branch name where r's workspace stands and goes onto it, with the
// working commit and what it holds; the branch it was on stays at the parent.
// Invalid_Argument when there is one of that name or no commit yet.
branch_new :: proc(r:^Repo,name:string) -> Error {
    repo_enter(r) or_return
    defer repo_leave(r)
    working:=repo_working(r)
    if working=={} {return .Stale}
    if view_branch(&r.view,name)!=nil || !branch_name_valid(name) {return .Invalid_Argument}
    c:=commit_get(r.s,working,context.temp_allocator) or_return
    if len(c.parents)==0 {return .Invalid_Argument}
    tx:=tx_begin(r) or_return
    if was:=view_branch_of(&r.view,r.workspace);was!="" {view_branch_put(&tx.view,was,c.parents[0]) or_return}
    view_branch_put(&tx.view,name,working) or_return
    tx.on=name
    return tx_commit(&tx,.Branch,strings.concatenate({"new branch ",name},context.temp_allocator))
}

// Removes the branch name, whose commits stay visible: Invalid_Argument when
// there is none, it is main or a workspace is on it.
branch_remove :: proc(r:^Repo,name:string) -> Error {
    repo_enter(r) or_return
    defer repo_leave(r)
    if name==BRANCH_DEFAULT || name==view_branch_of(&r.view,r.workspace) || view_branch(&r.view,name)==nil {return .Invalid_Argument}
    if _,open:=branch_folder(r,name);open {return .Invalid_Argument}
    tx:=tx_begin(r) or_return
    view_branch_drop(&tx.view,name)
    return tx_commit(&tx,.Branch,strings.concatenate({"remove branch ",name},context.temp_allocator))
}

// Keeps the branch name as main takes in its commits, or no longer: only
// branch_remove takes a protected one away. Invalid_Argument when there is
// none.
branch_protect :: proc(r:^Repo,name:string,on:bool) -> Error {
    repo_enter(r) or_return
    defer repo_leave(r)
    if view_branch(&r.view,name)==nil {return .Invalid_Argument}
    if view_branch_protected(&r.view,name)==on {return .None}
    tx:=tx_begin(r) or_return
    view_branch(&tx.view,name).protected=on
    return tx_commit(&tx,.Branch,strings.concatenate({on?"protect branch ":"unprotect branch ",name},context.temp_allocator))
}

// Adds a workspace whose working copy is a new empty commit on parent.
workspace_add_to_view :: proc(r:^Repo,id:Workspace_Id,parent:Revision) -> (revision:Revision,error:Error) {
    repo_enter(r) or_return
    defer repo_leave(r)
    if view_workspace(&r.view,id)!={} {return {},.Invalid_Argument}
    tx:=tx_begin(r) or_return
    parents:=[1]Revision{parent}
    tree:=parents_tree(r,parents[:]) or_return
    revision=commit_create(&tx,parents[:],tree,"") or_return
    workspace_point(&tx,id,revision) or_return
    tx_commit(&tx,.Workspace,"add workspace") or_return
    return
}

// Takes back what op did, keeping what came after it: the view of the
// undone operation's parent merged with the current one against op's.
// Depended when another workspace stands on a commit op made.
// Pruned when op is a prune or came before one the repository stands after;
// Merged when op only merged operations workspaces wrote apart: the engine
// made it and it holds no edit of its own, so what to take back is one of the
// operations under it (op_undo_target). Taking back an undo is a redo, and
// the operation it writes is described as one.
op_undo :: proc(r:^Repo,op:store.Hash) -> Error {
    repo_enter(r) or_return
    defer repo_leave(r)
    undone:=op_get(r.s,op,context.temp_allocator) or_return
    if len(undone.parents)==0 {return .Invalid_Argument}
    if undone.kind==.Prune || (op_pruned(r.s,r.op,op) or_return) {return .Pruned}
    if undone.kind==.Merge {return .Merged}
    tx:=tx_begin(r) or_return
    view_take_back(&tx,&undone) or_return
    word,what:="undo: ",undone.description
    if undone.kind==.Undo {
        word="redo: "
        if again,e:=op_get(r.s,undone.undone,context.temp_allocator);e==.None {what=again.description}
    }
    return tx_commit(&tx,.Undo,strings.concatenate({word,what},context.temp_allocator),undone=op)
}

// Takes what undone did out of tx: the view of its first parent merged with
// that of tx against undone's. What the files gained since stays an edit of the
// working copy it leaves (edits_since). The branches other workspaces are on,
// moved or removed since, stay as they are. Depended when another rewrote what
// this workspace stands on since, so that it would stay there.
@(private)
view_take_back :: proc(tx:^Tx,undone:^Operation) -> Error {
    r,view:=tx.r,&tx.view
    parent:=op_get(r.s,undone.parents[0],context.temp_allocator) or_return
    base,theirs:View
    view_init(&base,context.temp_allocator)
    view_init(&theirs,context.temp_allocator)
    view_get(r.s,undone.view,&base) or_return
    view_get(r.s,parent.view,&theirs) or_return
    if op_depended(r,view,&base,&theirs) or_return {return .Depended}
    after,before,now:=view_workspace(&base,r.workspace),view_workspace(&theirs,r.workspace),view_workspace(view,r.workspace)
    moves:=after!=before || view_branch_of(&base,r.workspace)!=view_branch_of(&theirs,r.workspace)
    edited:=moves && now!=after && now!=before
    was,mine:Commit
    if edited {
        was,mine=commit_get(r.s,after,context.temp_allocator) or_return,commit_get(r.s,now,context.temp_allocator) or_return
        if was.id!=mine.id || was.description!=mine.description || !slice.equal(was.parents,mine.parents) {return .Depended}
        for &h in view.heads {if h==now {h=after}}
        for &w in view.workspaces {if w.revision==now {w.revision=after}}
        for &b in view.branches {
            for &a in b.terms.adds {if a==now {a=after}}
        }
    }
    ours:=view_clone(view,context.temp_allocator) or_return
    view_merge(&base,&ours,&theirs,view) or_return
    tx.on=view_branch_of(&theirs,r.workspace)
    view_branches_settle(view,&ours,r.workspace) or_return
    if !edited {return .None}
    return edits_since(tx,&was,&mine)
}

// Writes what the working copy gained from was to mine, two revisions of one
// commit, into the working copy of tx, with who made it. A file was holds in
// conflict goes with the operation that left it so: how it was settled is
// nothing without it.
@(private)
edits_since :: proc(tx:^Tx,was,mine:^Commit) -> Error {
    r:=tx.r
    edited:=mine.tree
    if totals:=tree_totals(r.s,was.tree) or_return;totals.conflicts>0 {
        files,held:=make([dynamic]File,context.temp_allocator),make([dynamic]File,context.temp_allocator)
        tree_files(r.s,was.tree,&held,context.temp_allocator) or_return
        tree_files(r.s,mine.tree,&files,context.temp_allocator) or_return
        for h in held {
            if h.kind!=.Conflict {continue}
            #reverse for x,i in files {if x.path==h.path {ordered_remove(&files,i)}}
            if _,e:=append(&files,h);e!=nil {return .Out_Of_Memory}
        }
        slice.sort_by(files[:],proc(a,b:File) -> bool {return a.path<b.path})
        edited=tree_build(r.s,files[:]) or_return
    }
    at:=view_workspace(&tx.view,r.workspace)
    c:=commit_get(r.s,at,context.temp_allocator) or_return
    tree:=tree_merge3(&r.merger,was.tree,edited,c.tree) or_return
    same,attached:=tree==c.tree,c.attachments
    c.tree,c.written=tree,time.now()._nsec
    commit_join(&c,mine,commit_code(was)) or_return
    if same && slice.equal(c.attachments,attached) {return .None}
    commit_sign_as(&c,&r.identity) or_return
    return tx_rewrite(tx,at,commit_put(r.s,&c,&r.identity) or_return)
}

// The code a Nexus change attaches to c; zero: none.
@(private)
commit_code :: proc(c:^Commit) -> store.Hash {
    for a in c.attachments {
        if a.type==ATTACHED_NEXUS_CODE {return a.object}
    }
    return {}
}

// The code the first of parents that has any attaches; zero: none does.
@(private)
parents_code :: proc(s:^store.Store,parents:[]Revision) -> (code:store.Hash,error:Error) {
    for p in parents {
        c:=commit_get(s,p,context.temp_allocator) or_return
        if code=commit_code(&c);code!={} {return}
    }
    return
}

// Gives c the coauthors and attachments of from, whose work it takes, in the
// temp allocator. A commit has one code of Nexus: the one of the two that is
// not base, what both come from, and Code_Apart when neither is.
@(private)
commit_join :: proc(c,from:^Commit,base:store.Hash) -> Error {
    code,theirs:=commit_code(c),commit_code(from)
    switch {
    case theirs=={} || theirs==code:
    case code=={} || code==base: code=theirs
    case theirs!=base: return .Code_Apart
    }
    keys,ke:=slice.clone_to_dynamic(c.coauthors,context.temp_allocator)
    list,le:=slice.clone_to_dynamic(c.attachments,context.temp_allocator)
    if ke!=nil || le!=nil {return .Out_Of_Memory}
    for k in from.coauthors {
        if k==c.author || slice.contains(keys[:],k) || len(keys)==COAUTHORS_MAX {continue}
        if _,e:=append(&keys,k);e!=nil {return .Out_Of_Memory}
    }
    #reverse for a,i in list {if a.type==ATTACHED_NEXUS_CODE {ordered_remove(&list,i)}}
    if code!={} {attachment_add(&list,{ATTACHED_NEXUS_CODE,code}) or_return}
    for a in from.attachments {
        if a.type==ATTACHED_WIP || a.type==ATTACHED_NEXUS_CODE {continue} // what takes it is work that goes on, not a copy of it
        if _,e:=attachment_add(&list,a);e==.Out_Of_Memory {return e}
    }
    c.coauthors,c.attachments=keys[:],list[:]
    return .None
}

// Whether o only records what the files held.
@(private)
op_recorded :: proc(o:^Operation) -> bool {return o.kind==.Snapshot || o.kind==.Files}

// Whether a workspace other than r's went, in view, onto a commit that is in
// after and not in before: one the operation between them moved goes back with it.
@(private)
op_depended :: proc(r:^Repo,view,after,before:^View) -> (depended:bool,error:Error) {
    others:=make([dynamic]Revision,context.temp_allocator)
    for ws in view.workspaces {
        if ws.id==r.workspace || ws.revision==view_workspace(after,ws.id) {continue}
        if _,e:=append(&others,ws.revision);e!=nil {return false,.Out_Of_Memory}
    }
    if len(others)==0 {return false,.None}
    g:=&r.graph
    for v in ([3]^View{view,after,before}) {graph_extend(g,r.s,v.heads[:]) or_return}
    made,e:=slice.clone_to_dynamic(after.heads[:],context.temp_allocator)
    if e!=nil {return false,.Out_Of_Memory}
    seen:=make(map[Revision]struct{},context.temp_allocator)
    for len(made)>0 {
        n:=pop(&made)
        if n in seen || graph_reaches(g,before.heads[:],n) {continue}
        seen[n]={}
        for other in others {
            if graph_is_ancestor(g,n,other) {return true,.None}
        }
        for p in graph_parents(g,g.lookup[n]) {
            if _,f:=append(&made,g.revisions[p]);f!=nil {return false,.Out_Of_Memory}
        }
    }
    return false,.None
}

// The newest operation r's workspace wrote at or under op, past those of the
// others and the merges of operation heads. Each one descends from the one
// before it, so of those found first on each way down it is the one no other
// descends from. Pruned when only a prune, or what one reclaimed, is found,
// Invalid_Argument when the workspace wrote none.
@(private)
op_own :: proc(r:^Repo,op:store.Hash) -> (own:store.Hash,error:Error) {
    found:=make([dynamic]store.Hash,context.temp_allocator)
    seen:=make(map[store.Hash]struct{},context.temp_allocator)
    stack:=make([dynamic]store.Hash,context.temp_allocator)
    if _,e:=append(&stack,op);e!=nil {return {},.Out_Of_Memory}
    pruned:=false
    for len(stack)>0 {
        at:=pop(&stack)
        if at in seen {continue}
        seen[at]={}
        o,kept:=op_get_kept(r.s,at)
        switch {
        case !kept || o.kind==.Prune: pruned=true
        case o.kind!=.Merge && o.workspace==r.workspace:
            if _,e:=append(&found,at);e!=nil {return {},.Out_Of_Memory}
        case:
            if _,e:=append(&stack,..o.parents);e!=nil {return {},.Out_Of_Memory}
        }
    }
    if len(found)==0 {return {},pruned?.Pruned:.Invalid_Argument}
    if len(found)>1 {found=op_heads(r.s,found[:]) or_return}
    return found[0],.None
}

// What an undo or a redo stands on once it is done: the first parent of the
// operation it took back. Pruned when a prune reclaimed that one.
@(private)
op_under :: proc(r:^Repo,o:^Operation) -> (under:store.Hash,taken:Operation,error:Error) {
    kept:bool
    if taken,kept=op_get_kept(r.s,o.undone);!kept {return {},{},.Pruned}
    if len(taken.parents)==0 {return {},{},.Invalid_Argument}
    return taken.parents[0],taken,.None
}

// The operation an undo in r's workspace takes back: the newest one it wrote
// that is not an undo, read past what only recorded the files and past each
// undo and redo above it to where that one left the repository. So a row of undos walks back one operation each instead
// of taking the last undo back. An undo takes back neither the operation the
// workspace began with (Invalid_Argument) nor a prune (Pruned).
op_undo_target :: proc(r:^Repo) -> (op:store.Hash,error:Error) {
    op,_,error=op_undo_from(r,r.op)
    return
}

// op_undo_target for a repository that stood on from, and what that
// operation's first parent is: where its undo leaves the repository. With
// recorded, the operations that only recorded the files count too.
@(private)
op_undo_from :: proc(r:^Repo,from:store.Hash,recorded:=false) -> (op,under:store.Hash,error:Error) {
    op=from
    for {
        op=op_own(r,op) or_return
        o:=op_get(r.s,op,context.temp_allocator) or_return
        if o.kind==.Undo {
            op,_=op_under(r,&o) or_return
            continue
        }
        if !recorded && op_recorded(&o) {
            op=o.parents[0]
            continue
        }
        if len(o.parents)==0 {return {},{},.Invalid_Argument}
        if o.kind==.Workspace {
            // Before it the workspace was not there: it is where the workspace began.
            parent,kept:=op_get_kept(r.s,o.parents[0])
            if !kept {return {},{},.Pruned}
            before:View
            view_init(&before,context.temp_allocator)
            view_get(r.s,parent.view,&before) or_return
            if view_workspace(&before,r.workspace)=={} {return {},{},.Invalid_Argument}
        }
        return op,o.parents[0],.None
    }
}

// Takes back every operation of r's workspace since to in one undo, each as an
// undo of its own would, and what the files gained: the workspace is where to
// left it, and one redo does them all again. steps: how many it took back.
// Invalid_Argument when the repository does not descend from to or the
// workspace did nothing since, Pruned when a prune stands before it.
op_undo_to :: proc(r:^Repo,to:store.Hash) -> (steps:int,error:Error) {
    repo_enter(r) or_return
    defer repo_leave(r)
    tx:=tx_begin(r) or_return
    oldest:store.Hash
    taken:Operation
    since,below:=make(map[store.Hash]struct{},context.temp_allocator),make(map[store.Hash]struct{},context.temp_allocator)
    op_ancestors(r.s,r.op,&since) or_return
    if to not_in since {return 0,.Invalid_Argument}
    op_ancestors(r.s,to,&below) or_return
    for at:=r.op;!(at in below); {
        target,under,e:=op_undo_from(r,at,recorded=true)
        if e==.Invalid_Argument || target in below {break}
        if e!=.None {return 0,e}
        taken=op_get(r.s,target,context.temp_allocator) or_return
        view_take_back(&tx,&taken) or_return
        oldest,at=target,under
        steps+=1
    }
    if steps==0 {return 0,.Invalid_Argument}
    return steps,tx_commit(&tx,.Undo,strings.concatenate({"undo: ",taken.description},context.temp_allocator),undone=oldest)
}

// The undo a redo in r's workspace takes back: the newest operation when it
// is an undo, or, past what recorded the files and the redos above it, the undo each of them left
// standing. Missing when the repository stands on no undo: there is nothing
// to redo.
op_redo_target :: proc(r:^Repo) -> (op:store.Hash,error:Error) {
    op=r.op
    for {
        op=op_own(r,op) or_return
        o:=op_get(r.s,op,context.temp_allocator) or_return
        if op_recorded(&o) {
            op=o.parents[0]
            continue
        }
        if o.kind!=.Undo {return {},.Missing}
        under,taken:=op_under(r,&o) or_return
        if taken.kind!=.Undo {return op,.None}
        op=under
    }
}

// An operation as a log of them lists it.
Op_Row :: struct {
    address:store.Hash,
    op:Operation,
    undone:bool, // an undo took it back and no redo brought it again: a redo does
}

// The operations r stands on, newest first, at most limit (every one the log
// keeps with limit<=0), appended to out in allocator.
op_log :: proc(r:^Repo,limit:int,out:^[dynamic]Op_Row,allocator:=context.allocator) -> Error {
    undone:=make(map[store.Hash]struct{},context.temp_allocator)
    at:=r.op
    for {
        own,e:=op_own(r,at)
        if e!=.None {break}
        o,kept:=op_get_kept(r.s,own)
        if kept && op_recorded(&o) {
            at=o.parents[0]
            continue
        }
        if !kept || o.kind!=.Undo {break}
        under,taken,ue:=op_under(r,&o)
        if ue!=.None {break}
        if taken.kind==.Undo {
            at=under
        } else {
            // An undo down to an operation took back every one from where it stood to that one.
            undone[o.undone]={}
            row:=make([dynamic]store.Hash,context.temp_allocator)
            from:=o.parents[0]
            for {
                target,below,te:=op_undo_from(r,from,recorded=op_recorded(&taken))
                if te!=.None {break}
                append(&row,target)
                if target==o.undone {
                    for x in row {undone[x]={}}
                    break
                }
                from=below
            }
            at=o.parents[0]
        }
    }
    front:=make([dynamic]Op_Row,context.temp_allocator)
    seen:=make(map[store.Hash]struct{},context.temp_allocator)
    first:=op_get(r.s,r.op,allocator) or_return
    if _,e:=append(&front,Op_Row{address=r.op,op=first});e!=nil {return .Out_Of_Memory}
    seen[r.op]={}
    for len(front)>0 && (limit<=0 || len(out)<limit) {
        newest:=0
        for row,i in front {
            if row.op.time>front[newest].op.time {newest=i}
        }
        row:=front[newest]
        unordered_remove(&front,newest)
        row.undone=row.address in undone
        if _,e:=append(out,row);e!=nil {return .Out_Of_Memory}
        for p in row.op.parents {
            if p in seen {continue}
            seen[p]={}
            parent,e:=op_get(r.s,p,allocator)
            if e==.Missing {continue}
            if e!=.None {return e}
            if _,ae:=append(&front,Op_Row{address=p,op=parent});ae!=nil {return .Out_Of_Memory}
        }
    }
    return .None
}

// Writes a prune of the repository's operation log at now (ns), after the
// operations of every workspace: none when the newest operation is a prune.
repo_prune :: proc(r:^Repo,now:i64) -> Error {
    repo_enter(r) or_return
    defer repo_leave(r)
    if newest,e:=op_get(r.s,r.op,context.temp_allocator);e==.None && newest.kind==.Prune {return .None}
    refs,e:=store.ref_list(r.s,r.namespace,context.temp_allocator)
    if e!=.None {return store_error(e)}
    parents:=make([dynamic]store.Hash,context.temp_allocator)
    append(&parents,r.op)
    // The ref of a workspace the view no longer lists (workspace_forget) goes:
    // the prune descends from its operation.
    forgotten:=make([dynamic]string,context.temp_allocator)
    for ref in refs {
        if len(ref.name)<3 || ref.name[:3]!="ws-" {continue}
        id:Workspace_Id
        if ref.name!=r.ref && hex_parse(ref.name[3:],id[:]) && view_workspace(&r.view,id)=={} {
            append(&forgotten,ref.name)
            continue
        }
        if slice.contains(parents[:],ref.hash) {continue}
        if len(parents)>=OP_PARENTS_MAX {return .Too_Large}
        append(&parents,ref.hash)
    }
    tx:=tx_begin(r) or_return
    tx_commit(&tx,.Prune,"prune operations older than 30 days",parents=parents[:],at=now) or_return
    for name in forgotten {
        if e:=store.ref_remove(r.s,r.namespace,name);e!=.None && e!=.Missing {return store_error(e)}
    }
    return .None
}

// The operations the log keeps from heads, the operations of the refs of its
// workspaces (see the head of this file).
op_retained :: proc(s:^store.Store,heads:[]store.Hash,out:^[dynamic]store.Hash) -> Error {
    ops:=make(map[store.Hash]Operation,context.temp_allocator)
    stack:=make([dynamic]store.Hash,context.temp_allocator)
    horizon:=min(i64)
    for pass in 0..<2 {
        if _,f:=append(&stack,..heads);f!=nil {return .Out_Of_Memory}
        kept:=make(map[store.Hash]struct{},context.temp_allocator)
        for len(stack)>0 {
            address:=pop(&stack)
            if address in kept {continue}
            o,read:=ops[address]
            if !read {
                e:Error
                if o,e=op_get(s,address,context.temp_allocator);e==.Missing && !slice.contains(heads,address) {continue}
                if e!=.None {return e}
                ops[address]=o
            }
            if pass==1 && o.time<horizon && !slice.contains(heads,address) {continue}
            kept[address]={}
            if o.kind==.Prune {horizon=max(horizon,o.time-OP_RETENTION)}
            if pass==1 {
                if _,f:=append(out,address);f!=nil {return .Out_Of_Memory}
            }
            if _,f:=append(&stack,..o.parents);f!=nil {return .Out_Of_Memory}
        }
    }
    return .None
}

// Whether op is behind a prune from: one from descends from that op descends from.
@(private)
op_pruned :: proc(s:^store.Store,from,op:store.Hash) -> (pruned:bool,error:Error) {
    Item :: struct {op:store.Hash,past:bool}
    stack:=make([dynamic]Item,context.temp_allocator)
    seen:=make(map[Item]struct{},context.temp_allocator)
    if _,f:=append(&stack,Item{from,false});f!=nil {return false,.Out_Of_Memory}
    for len(stack)>0 {
        it:=pop(&stack)
        if it in seen {continue}
        seen[it]={}
        if it.op==op && it.past {return true,.None}
        if it.op==op {continue}
        o:=op_get_kept(s,it.op) or_continue
        past:=it.past || o.kind==.Prune
        for p in o.parents {
            if _,f:=append(&stack,Item{p,past});f!=nil {return false,.Out_Of_Memory}
        }
    }
    return false,.None
}
